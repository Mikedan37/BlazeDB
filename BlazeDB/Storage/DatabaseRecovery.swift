//
//  DatabaseRecovery.swift
//  BlazeDB
//
//  What open does when the catalog (.meta) cannot be used, and the explicit way back:
//  open refuses and changes nothing; recovery writes a new database and only reads the old one.
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

extension StorageLayout {
    /// The error an open reports when the catalog could not be loaded.
    /// A damaged catalog is `corruptedData`. One that cannot be read right now is
    /// `permissionDenied`: on iOS that is a locked device, and opening again later works.
    static func openFailure(for error: Error, metaURL: URL) -> Error {
        let nsError = error as NSError
        if nsError.domain == "StorageLayout" {
            // 1: signature mismatch, usually a wrong password. 9001: forensics fail-fast.
            guard nsError.code != 1, nsError.code != 9001 else { return error }
            return BlazeDBError.corruptedData(
                location: metaURL.path,
                reason: "the catalog cannot be decoded (\(nsError.localizedDescription)); no file was changed"
            )
        }
        if error is DecodingError {
            return BlazeDBError.corruptedData(
                location: metaURL.path,
                reason: "the catalog cannot be decoded; no file was changed"
            )
        }
        if nsError.domain == NSCocoaErrorDomain, nsError.code == CocoaError.Code.fileReadNoPermission.rawValue {
            return BlazeDBError.permissionDenied(operation: "read the database catalog", path: metaURL.path)
        }
        return error
    }

    static func missingCatalogError(metaURL: URL) -> BlazeDBError {
        .corruptedData(
            location: metaURL.path,
            reason: "the catalog is missing but the database has data; no file was changed"
        )
    }
}

extension BlazeDBError {
    /// Confirmed writes can be missing, and opening the database would hide that. It says "no data" and not "no file" was
    /// changed, because open removes the leftovers of a transaction that was finished or never began before it looks.
    /// - Parameter isComplete: The other files need no log, for example because an older copy of them was put here.
    static func incompleteLog(at url: URL, _ found: String, isComplete: Bool = false) -> BlazeDBError {
        let log = url.lastPathComponent
        return .corruptedData(
            location: url.path,
            reason: "\(found), so writes that were confirmed can be missing; no data was changed. This happens when the files "
                + "are copied without \(log) while the database is open or was not closed, and after some power losses. "
                + (isComplete ? "If you put an older copy of the database here, it is complete: move \(log) away. Otherwise, put"
                    : "Put")
                + " back the \(log) from the same moment as these files (one from an earlier copy can open, with wrong data), "
                + "use a backup, or copy what is left into a new database with BlazeDBClient.recoverDatabase(at:password:to:)"
        )
    }
}

extension StorageLayout {
    /// A catalog without a signature. 2.8.2 could leave one behind when killed soon after a restore or
    /// an async vacuum.
    static func unsignedLayout(at metaURL: URL) -> StorageLayout? {
        guard let data = try? Data(contentsOf: metaURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["indexMap"] != nil, object["layout"] == nil, object["signature"] == nil else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(StorageLayout.self, from: data)
    }

    /// Accepts an unsigned catalog only when every entry leads to a page that decrypts with the
    /// database key and holds that record. Settings that pages cannot confirm are dropped.
    func checked(against store: PageStore, metaURL: URL) throws -> StorageLayout {
        func refuse(_ reason: String) -> BlazeDBError {
            .corruptedData(location: metaURL.path, reason: "the catalog is not signed and \(reason)")
        }
        /// nil for a damaged page. A file that cannot be read right now says nothing about its pages.
        func unlessDamaged(_ read: @autoclosure () throws -> Data?) throws -> Data? {
            do {
                return try read()
            } catch let error where error is PageStore.IOError || error.isPermissionDenied {
                throw error
            } catch {
                return nil
            }
        }
        var chains: [UUID: [Int]] = [:]
        for (id, pages) in indexMap {
            // Older versions could save a large record's pages sorted, so any of them may be the main one.
            // validateOverflowChain does not say why a read failed, so read the page and its chain first.
            // readPageWithOverflow finds plaintext and compressed pages only in the cache, which readPage fills.
            let main = try pages.first { page in
                guard try unlessDamaged(store.readPage(index: page)) != nil,
                      let data = try unlessDamaged(store.readPageWithOverflow(index: page)),
                      case .valid = store.validateOverflowChain(rootPageID: page) else { return false }
                return (try? BlazeBinaryDecoder.decode(data))?.uuid == id
            }
            // 2.8 emptied the pages of a deleted record at once but saved the catalog later, so a crash
            // in between left the entry behind.
            if main == nil, !pages.isEmpty, try pages.allSatisfy({ try store.isEmptyPage($0) }) { continue }
            guard let main else { throw refuse("does not match the data") }
            chains[id] = try store.pageChain(rootPageID: main)
        }
        if chains.isEmpty {
            // No record has shown that the key is right, so nothing may be left that it could not read.
            for page in 0..<(try store.fileSize() / store.pageSize) where !(try store.isEmptyPage(page)) {
                throw refuse("lists no records, but the data file is not empty")
            }
        }
        var layout = self
        layout.indexMap = chains
        layout.metaData = metaData.filter { ["schemaVersion", "formatVersion"].contains($0.key) }
        layout.secondaryIndexes = [:]
        let used = Set(chains.values.joined())
        layout.deletedPages = deletedPages.filter { !used.contains($0) }
        layout.nextPageIndex = max(nextPageIndex, (used.max() ?? -1) + 1)
        BlazeLogger.warn("Accepted an unsigned catalog after checking its \(indexMap.count) records; signing it now")
        return layout
    }
}

private extension BlazeDataRecord {
    var uuid: UUID? {
        switch storage["id"] {
        case .uuid(let id): return id
        case .string(let text): return UUID(uuidString: text)
        default: return nil
        }
    }
}

/// What `BlazeDBClient.recoverDatabase(at:password:to:)` found.
public struct DatabaseRecoveryReport: Sendable {
    /// The new database.
    public let destination: URL
    /// Records in the new database.
    public let recoveredRecords: Int
    /// Records the damaged catalog still listed that were not found. Known only when that part of
    /// the catalog still decodes, so an empty list is not proof that nothing is missing.
    public let missingRecords: [UUID]
    /// Pages that hold data but could not be read as part of a record.
    public let unreadablePages: [Int]
    /// Records found in more than one version. The one with the newest `updatedAt` was kept.
    public let recordsWithOlderVersions: [UUID]
    /// Index definitions carried over from the damaged catalog. Create any others again.
    public let restoredIndexes: [String]
    /// True when the write-ahead log was missing, cut off, damaged or could not be read, or was left out because it
    /// belongs to other files. Writes that were only in the right one are missing. The catalog says which log it needs, so
    /// this is false when the catalog and the log are both missing.
    public let skippedWriteAheadLog: Bool
}

extension BlazeDBClient {
    /// Copies every readable record of a database that will not open into a new database.
    ///
    /// Use this when opening throws `BlazeDBError.corruptedData` for the `.meta` file, or for a `.wal` file that is missing,
    /// cut off or belongs to other files, and there is no backup. The source files are only read. Open the new database with the same password.
    ///
    /// The catalog is what says which records are current, and recovery works without it. The
    /// result can therefore include records that were deleted while MVCC was on, or by BlazeDB
    /// versions that could leave a deleted page behind. Search indexes, triggers and other
    /// settings stored in the catalog are not carried over.
    ///
    /// - Parameters:
    ///   - source: The `.blazedb` file that will not open.
    ///   - password: The password of the source database.
    ///   - destination: A `.blazedb` path where no database exists yet.
    /// - Throws: `BlazeDBError.corruptedData` when no record can be read, which also happens with a
    ///   wrong password or a lost `.salt` file. Nothing is left at the destination then.
    @discardableResult
    public static func recoverDatabase(
        at source: URL,
        password: String,
        to destination: URL
    ) throws -> DatabaseRecoveryReport {
        let fm = FileManager.default
        func file(_ base: URL, _ ext: String) -> URL { base.deletingPathExtension().appendingPathExtension(ext) }

        guard fm.fileExists(atPath: source.path) else {
            throw BlazeDBError.invalidInput(reason: "No database file at path: \(source.path)")
        }
        let created = [destination] + ["wal", "salt", "meta"].map { file(destination, $0) }
        guard !created.contains(where: { fm.fileExists(atPath: $0.path) }) else {
            throw BlazeDBError.invalidInput(reason: "Recovery needs a path where no database exists: \(destination.path)")
        }

        do {
            // The catalog is written last, so an interrupted recovery leaves a copy that will not open.
            let swapLock = try FileSwapLock(for: source, operation: "recover database")
            defer { swapLock.release() }
            var leavesOutLog = false
            try PageStore.withExclusiveAccess(to: source) {
                try BlazeAuthoritativeFileOps.copyFile(at: source, to: destination)
                // Open refuses a log of other files, and sends people here. Its records would replace good ones.
                leavesOutLog = WriteAheadLog.isForeign(at: file(source, "wal"), to: file(source, "meta"))
                for ext in leavesOutLog ? ["salt"] : ["wal", "salt"] where fm.fileExists(atPath: file(source, ext).path) {
                    try BlazeAuthoritativeFileOps.copyFile(at: file(source, ext), to: file(destination, ext))
                }
            }
            swapLock.release()
            return try rebuildCatalog(
                of: destination,
                metaURL: file(destination, "meta"),
                password: password,
                salt: (try? Data(contentsOf: file(destination, "salt"))) ?? KeyManager.legacyPasswordSalt,
                damagedCatalog: decodeWithoutVerifying(file(source, "meta")),
                logIsMissing: leavesOutLog || CatalogLog.read(from: file(source, "meta")).map {
                    (try? WriteAheadLog.requireFile(at: file(source, "wal"), for: $0)) == nil
                } ?? false
            )
        } catch {
            for url in created {
                BlazeAuthoritativeFileOps.removeItemIfExists(at: url, context: "recoverDatabase(failed)")
            }
            throw error
        }
    }

    private static func rebuildCatalog(
        of dataURL: URL,
        metaURL: URL,
        password: String,
        salt: Data,
        damagedCatalog: StorageLayout?,
        logIsMissing: Bool
    ) throws -> DatabaseRecoveryReport {
        // The old catalog is not trusted for anything that decides which records exist.
        let indexDefinitions = damagedCatalog?.secondaryIndexDefinitions ?? [:]
        let schemaVersion = damagedCatalog?.metaData["schemaVersion"]?.intValue ?? 1

        var keys = [try KeyManager.getKey(from: password, salt: salt)]
        for iterations in KeyManager.crossContextPBKDF2IterationCandidates {
            let derived = try KeyManager.deriveKeyPBKDF2(
                password: Data(password.utf8), salt: salt, iterations: iterations, keyLength: 32
            )
            keys.append(SymmetricKey(data: derived))
        }

        var skippedWAL = false, logIsCutOff = false
        for key in keys {
            let store: PageStore
            do {
                store = try PageStore(fileURL: dataURL, key: key, enableWAL: !skippedWAL)
            } catch where !skippedWAL {
                BlazeLogger.warn("Recovery continues without the write-ahead log: \(error)")
                skippedWAL = true
                store = try PageStore(fileURL: dataURL, key: key, enableWAL: false)
            }
            defer { store.close() }
            // Only the first store sees it, also with a wrong key: it empties the log.
            logIsCutOff = logIsCutOff || store.walWasIncomplete

            let scan = try PageScan(store)
            // No record at all means a wrong key or lost data, not an empty database.
            guard !scan.chains.isEmpty else { continue }

            var layout = StorageLayout(
                indexMap: scan.chains,
                nextPageIndex: scan.pageCount,
                secondaryIndexes: [:],
                searchIndex: nil,
                searchIndexedFields: []
            )
            layout.deletedPages = scan.empty
            // Open fills an index that has a definition and no entries.
            layout.secondaryIndexDefinitions = indexDefinitions
            // Without a schema version the next open would migrate, and so rewrite, every record.
            layout.metaData["schemaVersion"] = .int(schemaVersion)
            try layout.saveSecure(to: metaURL, signingKey: key)
            // It is empty or damaged. Its start belongs to the old catalog, and 2.8.2 refuses a log with one.
            let walURL = dataURL.deletingPathExtension().appendingPathExtension("wal")
            BlazeAuthoritativeFileOps.removeItemIfExists(at: walURL, context: "recoverDatabase(wal copy)")
            return DatabaseRecoveryReport(
                destination: dataURL,
                recoveredRecords: scan.chains.count,
                missingRecords: (damagedCatalog?.indexMap.keys.filter { scan.chains[$0] == nil } ?? [])
                    .sorted { $0.uuidString < $1.uuidString },
                unreadablePages: scan.unreadable,
                recordsWithOlderVersions: scan.duplicated.sorted { $0.uuidString < $1.uuidString },
                restoredIndexes: indexDefinitions.keys.sorted(),
                skippedWriteAheadLog: skippedWAL || logIsCutOff || logIsMissing
            )
        }
        throw BlazeDBError.corruptedData(
            location: dataURL.path,
            reason: "no record could be read; the password may be wrong, the .salt file missing or the data gone"
        )
    }

    /// Every record in the data file, found without the catalog.
    private struct PageScan {
        var chains: [UUID: [Int]] = [:]
        var duplicated: Set<UUID> = []
        var empty: [Int] = []
        var unreadable: [Int] = []
        let pageCount: Int

        init(_ store: PageStore) throws {
            let size = store.pageSize
            pageCount = (try store.fileSize() + size - 1) / size
            var newest: [UUID: Date] = [:]
            var overflow: Set<Int> = []
            var claimed: Set<Int> = []

            for page in 0..<pageCount {
                let raw = try store.atomicRead(offset: off_t(page) * off_t(size), count: size)
                if raw.allSatisfy({ $0 == 0 }) {
                    empty.append(page)
                    continue
                }
                if (try? OverflowPageHeader.decode(from: raw)) != nil {
                    overflow.insert(page)
                    continue
                }
                guard case .valid = store.validateOverflowChain(rootPageID: page),
                      let data = (try? store.readPageWithOverflow(index: page)) ?? nil,
                      let record = try? BlazeBinaryDecoder.decode(data),
                      let id = record.uuid,
                      let chain = try? store.pageChain(rootPageID: page) else {
                    unreadable.append(page)
                    continue
                }
                claimed.formUnion(chain)
                let date = record.storage["updatedAt"]?.dateValue ?? record.storage["createdAt"]?.dateValue ?? .distantPast
                if let known = newest[id] {
                    duplicated.insert(id)
                    guard date > known else { continue }
                }
                newest[id] = date
                chains[id] = chain
            }
            // Overflow pages no readable record uses belong to a damaged one.
            unreadable = (unreadable + overflow.subtracting(claimed)).sorted()
        }
    }

    /// The damaged catalog, when it still decodes. Its signature is not checked.
    private static func decodeWithoutVerifying(_ metaURL: URL) -> StorageLayout? {
        guard let data = try? Data(contentsOf: metaURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(StorageLayout.SecureLayout.self, from: data))?.layout
            ?? (try? decoder.decode(StorageLayout.self, from: data))
    }
}

extension PageStore {
    /// Runs `body` while holding the database's file lock, without changing any file.
    static func withExclusiveAccess(to fileURL: URL, _ body: () throws -> Void) throws {
        try withExclusiveAccess(using: FileHandle(forReadingFrom: fileURL), fileURL, operation: "recover database", body)
    }

    /// The same, for a file that may be missing.
    static func withExclusiveAccess(toExisting fileURL: URL, operation: String, _ body: () throws -> Void) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return try body() }
        try withExclusiveAccess(using: FileHandle(forUpdating: fileURL), fileURL, operation: operation, body)
    }

    private static func withExclusiveAccess(using handle: FileHandle, _ fileURL: URL, operation: String, _ body: () throws -> Void) throws {
        defer { handle.compatClose() }
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw BlazeDBError.concurrentProcessAccessNotSupported(operation: operation, path: fileURL)
        }
        try body()
    }
}

/// Held while a database's files are opened, restored or replaced.
///
/// The lock of an open database belongs to its data file, so it is gone the moment that file is
/// replaced by another one. The `.salt` file is written once and stays, so this locks that one, only
/// for that moment. A database from before there was one shares the lock of its folder.
final class FileSwapLock {
    nonisolated(unsafe) static var timeout: TimeInterval = 5
    private var descriptor: Int32

    convenience init(for fileURL: URL, operation: String) throws {
        let saltURL = fileURL.deletingPathExtension().appendingPathExtension("salt")
        let hasSalt = FileManager.default.fileExists(atPath: saltURL.path)
        try self.init(locking: hasSalt ? saltURL : fileURL.deletingLastPathComponent(), for: fileURL, operation: operation)
    }

    init(locking target: URL, for fileURL: URL, operation: String) throws {
        descriptor = open(target.path, O_RDONLY | O_CLOEXEC)
        // No folder: opening the database reports that. File systems without flock work as before.
        guard descriptor >= 0 else { return }
        let deadline = Date().addingTimeInterval(Self.timeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else {
                BlazeLogger.warn("Cannot lock \(target.path): \(String(cString: strerror(errno)))")
                return
            }
            guard Date() < deadline else {
                release()
                throw BlazeDBError.concurrentProcessAccessNotSupported(operation: operation, path: fileURL)
            }
            usleep(2_000)
        }
    }

    func release() {
        guard descriptor >= 0 else { return }
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}
