//
//  CatalogRecovery.swift
//  BlazeDB
//
//  Brings the catalog up to date from the WAL after a crash.
//
//  A write is acknowledged once its pages are committed to the WAL. The catalog, which says where
//  each record is, is saved less often because its size grows with the database. The WAL is only
//  cleared after the catalog was saved, so it holds every page written since. Replaying those
//  commits in order over the saved catalog gives the state of the last acknowledged write. The
//  result is the same when the catalog already lists some of them.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

extension PageStore {
    /// `layout` with every change from `recoveredCommits` applied.
    /// Secondary index entries are dropped; the collection fills them again from the records.
    func bringUpToDate(_ layout: StorageLayout) throws -> StorageLayout {
        var mainPage = layout.indexMap.compactMapValues(\.first)
        var owner = Dictionary(mainPage.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        var images: [Int: Data] = [:]
        var changed: Set<UUID> = []
        var emptied: Set<Int> = []

        for commit in recoveredCommits {
            // A page written twice in one commit counts once, at its last position.
            var pages: [Int] = []
            for (page, image) in commit {
                if images.updateValue(image, forKey: page) != nil { pages.removeAll { $0 == page } }
                pages.append(page)
            }
            for page in pages {
                guard let image = images[page] else { continue }
                let isEmpty = image.allSatisfy { $0 == 0 }
                if isEmpty { emptied.insert(page) } else { emptied.remove(page) }

                let id = isEmpty ? nil : try recordID(inMainPage: image, images: images)
                if let previous = owner[page], previous != id {
                    owner[page] = nil
                    if mainPage[previous] == page { mainPage[previous] = nil }
                }
                if let id {
                    if let old = mainPage[id], old != page { owner[old] = nil }
                    mainPage[id] = page
                    owner[page] = id
                    changed.insert(id)
                }
            }
        }

        var result = layout
        result.indexMap = try mainPage.reduce(into: [:]) { map, entry in
            // The images are in the main file by now, so chains are read from there.
            map[entry.key] = changed.contains(entry.key)
                ? try pageChain(rootPageID: entry.value)
                : layout.indexMap[entry.key]
        }
        let used = Set(result.indexMap.values.joined())
        var free = layout.deletedPages.filter { !used.contains($0) }
        free += emptied.subtracting(used).subtracting(free).sorted()
        result.deletedPages = free
        result.nextPageIndex = max(layout.nextPageIndex, try nextAvailablePageIndex())
        for (name, entries) in layout.secondaryIndexes where result.secondaryIndexDefinitions[name] == nil {
            result.secondaryIndexDefinitions[name] = fields(ofIndex: name, entries: entries, indexMap: result.indexMap)
        }
        // Present but empty: open fills them, and inserts only maintain indexes that are present.
        result.secondaryIndexes = result.secondaryIndexDefinitions.mapValues { _ in [:] }
        BlazeLogger.info("Recovered \(recoveredCommits.count) commits: \(layout.indexMap.count) records in the saved catalog, \(result.indexMap.count) now")
        return result
    }

    /// The name of an index has its fields, joined with a plus. A single field can have a plus in its name too: then
    /// a record with a key of one part has a field with that name. The number of parts alone does not tell, because
    /// an index on two fields can have such keys for records without one of them.
    func fields<IDs: Sequence>(ofIndex name: String, entries: [CompoundIndexKey: IDs], indexMap: [UUID: [Int]]) -> [String] where IDs.Element == UUID {
        let isOneField = name.contains("+") && entries.contains { key, ids in
            key.components.count == 1 && ids.contains { id in
                guard let page = indexMap[id]?.first, let data = try? readPageWithOverflow(index: page) else { return false }
                return (try? BlazeBinaryDecoder.decode(data))?.storage[name] != nil
            }
        }
        return isOneField ? [name] : name.components(separatedBy: "+")
    }

    /// The id of the record whose main page this is, or nil for an overflow page.
    private func recordID(inMainPage image: Data, images: [Int: Data]) throws -> UUID? {
        guard image.prefix(4) == Data("BZDB".utf8) else { return nil }
        guard let main = Self.open(image, headerSize: 9, lengthOffset: 5, key: key) else {
            throw BlazeDBError.corruptedData(location: "wal", reason: "a committed page cannot be decrypted")
        }
        var payload = main
        if let ref = OverflowReferenceV2.decodeIfPresent(from: main, maxDataPerPage: pageSize - 50) {
            payload = Data(main.prefix(pageSize - 50 - OverflowReferenceV2.encodedSize))
            var next = Int(ref.firstOverflowPageIndex)
            var hops = 0
            // One commit writes the whole chain, so every page of it is in `images`.
            while next > 0, hops < Int(ref.chainPageCount), let page = images[next],
                  let header = try? OverflowPageHeader.decode(from: page),
                  let data = Self.open(page, headerSize: 16, lengthOffset: 12, key: key) {
                payload.append(data)
                next = Int(header.nextPageIndex)
                hops += 1
            }
        }
        guard let record = try? BlazeBinaryDecoder.decode(payload) else { return nil }
        switch record.storage["id"] {
        case .uuid(let id): return id
        case .string(let text): return UUID(uuidString: text)
        default: return nil
        }
    }

    /// Decrypts a page laid out as header, 12-byte nonce, 16-byte tag, ciphertext.
    private static func open(_ page: Data, headerSize: Int, lengthOffset: Int, key: SymmetricKey) -> Data? {
        let bytes = [UInt8](page)
        let start = headerSize + 28
        guard bytes.count >= start else { return nil }
        let length = bytes[lengthOffset..<(lengthOffset + 4)].reduce(0) { $0 << 8 | Int($1) }
        guard length <= bytes.count - start,
              let nonce = try? AES.GCM.Nonce(data: Data(bytes[headerSize..<(headerSize + 12)])),
              let box = try? AES.GCM.SealedBox(
                nonce: nonce,
                ciphertext: Data(bytes[start..<(start + length)]),
                tag: Data(bytes[(headerSize + 12)..<start])
              ) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }
}
