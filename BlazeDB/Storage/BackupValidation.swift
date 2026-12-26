//
//  BackupValidation.swift
//  BlazeDB
//
//  What restore(from:) and verifyBackup(at:) check before a backup may replace a database.
//

import Foundation

extension DynamicCollection {
    /// Reads every record with all of its pages, and compares the catalog with them.
    ///
    /// A record that cannot be read, or a page that two records claim, throws. What follows from the records is put
    /// right instead: the free pages, the next page and the secondary indexes. A backup made by an older version can
    /// have stale entries there, and its records are still good.
    ///
    /// It keeps one record in memory at a time. Call it before MVCC is switched on.
    internal func validateRestoredContents() throws {
        var staleIndexes: [[String]] = []
        let repaired = try queue.sync(flags: .barrier) { () throws -> Bool in
            try requireOpen()
            var damaged = 0
            var owners: [Int: UUID] = [:]
            var expectedEntries: [String: Int] = [:]
            var stale = Set<String>()
            let definitions = secondaryIndexDefinitions.reduce(into: [String: [String]]()) {
                $0[$1.key] = Self.fieldsInKeyOrder(of: $1.key, defined: $1.value)
            }
            for (id, listed) in indexMap {
                let report = RecordReadReport(reading: [id], with: _fetchNoSync)
                recordCache.remove(id: id)
                try report.throwIfInaccessible()
                guard let record = report.records.first, let main = listed.first else {
                    // Also when its pages are empty. 2.8.2 can leave that behind when it is killed during a delete, but a
                    // copy whose content never arrived looks the same.
                    damaged += 1
                    continue
                }
                let pages = Set(listed).union(try store.pageChain(rootPageID: main))
                if pages.contains(where: { owners[$0] != nil }) { damaged += 1 }
                for page in pages { owners[page] = id }

                for (name, fields) in definitions where !fields.isEmpty {
                    let key = Self.secondaryIndexKey(of: record.storage, fields: fields)
                    if secondaryIndexes[name]?[key]?.contains(id) == true {
                        expectedEntries[name, default: 0] += 1
                    } else if fields.allSatisfy({ record.storage[$0] != nil }) {
                        stale.insert(name)
                    }
                }
            }
            guard damaged == 0 else {
                throw BlazeDBError.corruptedData(
                    location: "records",
                    reason: "\(damaged) of \(indexMap.count) records cannot be read or share a page with another record. recoverDatabase(at:password:to:) can save the others"
                )
            }
            for name in definitions.keys {
                let entries = secondaryIndexes[name]?.values.reduce(0) { $0 + $1.count } ?? 0
                if entries != expectedEntries[name, default: 0] { stale.insert(name) }
            }
            staleIndexes = stale.compactMap { definitions[$0] }.filter { !$0.isEmpty }
            for name in stale { secondaryIndexes[name] = [:] }

            var seen = Set<Int>()
            let free = cachedDeletedPages.filter { owners[$0] == nil && seen.insert($0).inserted }
            let next = max(nextPageIndex, (owners.keys.max() ?? -1) + 1)
            guard free.count != cachedDeletedPages.count || next != nextPageIndex || !stale.isEmpty else { return false }
            BlazeLogger.warn("The catalog did not match the records. Correcting \(cachedDeletedPages.count - free.count) free pages and \(stale.count) indexes.")
            cachedDeletedPages = free
            nextPageIndex = next
            return true
        }
        for fields in staleIndexes { try createIndex(on: fields) }
        guard repaired else { return }
        try queue.sync(flags: .barrier) { try saveLayout() }
    }

    /// A saved catalog lists the fields of an index in alphabetical order (#663). Its name has them in the order of its
    /// keys, joined with a plus, which a field name can hold too. Nil if the fields cannot be joined to this name.
    private static func fieldsInKeyOrder(of name: String, defined fields: [String]) -> [String]? {
        if fields.count == 1 { return name == fields[0] ? fields : nil }
        for (position, field) in fields.enumerated() where name.hasPrefix(field + "+") {
            var others = fields
            others.remove(at: position)
            if let rest = fieldsInKeyOrder(of: String(name.dropFirst(field.count + 1)), defined: others) { return [field] + rest }
        }
        return nil
    }

    /// The key under which `insert` and `createIndex(on:)` list a record.
    private static func secondaryIndexKey(of document: [String: BlazeDocumentField], fields: [String]) -> CompoundIndexKey {
        CompoundIndexKey(CompoundIndexKey.fromFields(document, fields: fields).components.map { component in
            switch component {
            case .string(let v): return AnyBlazeCodable(v)
            case .int(let v): return AnyBlazeCodable(v)
            case .double(let v): return AnyBlazeCodable(v)
            case .bool(let v): return AnyBlazeCodable(v)
            case .date(let v): return AnyBlazeCodable(v)
            case .uuid(let v): return AnyBlazeCodable(v)
            case .data(let v): return AnyBlazeCodable(v)
            case .vector(let v): return AnyBlazeCodable(v)
            case .null, .array, .dictionary: return AnyBlazeCodable("")
            }
        })
    }
}
