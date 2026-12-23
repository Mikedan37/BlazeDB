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

/// What `BlazeDBClient.recoverDatabase(at:password:to:)` found.
public struct DatabaseRecoveryReport: Sendable {
    /// The new database.
    public let destination: URL
    /// Records in the new database.
    public let recoveredRecords: Int
    /// Pages that hold data but could not be read as part of a record.
    public let unreadablePages: [Int]
    /// Records found in more than one version. The one with the newest `updatedAt` was kept.
    public let recordsWithOlderVersions: [UUID]
    /// Index definitions carried over from the damaged catalog. Create any others again.
    public let restoredIndexes: [String]
    /// True when the write-ahead log was damaged, so writes that were only there are missing.
    public let skippedWriteAheadLog: Bool
}

extension BlazeDBClient {
    /// Copies every readable record of a database that will not open into a new database.
    ///
    /// Use this when opening throws `BlazeDBError.corruptedData` for the `.meta` file and there is
    /// no backup. The source files are only read. Open the new database with the same password.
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
    /// - Throws: `BlazeDBError.corruptedData` when no page can be read, which also happens with a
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
            try PageStore.withExclusiveAccess(to: source) {
                try fm.copyItem(at: source, to: destination)
                for ext in ["wal", "salt"] where fm.fileExists(atPath: file(source, ext).path) {
                    try fm.copyItem(at: file(source, ext), to: file(destination, ext))
                }
            }
            return try rebuildCatalog(
                of: destination,
                metaURL: file(destination, "meta"),
                password: password,
                salt: (try? Data(contentsOf: file(destination, "salt"))) ?? KeyManager.legacyPasswordSalt,
                damagedCatalog: decodeWithoutVerifying(file(source, "meta"))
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
        damagedCatalog: StorageLayout?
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

        var skippedWAL = false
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

            let scan = try PageScan(store)
            // Pages that all fail to decrypt mean the wrong key, not an empty database.
            guard !scan.chains.isEmpty || scan.unreadable.isEmpty else { continue }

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
            if skippedWAL {
                let walURL = dataURL.deletingPathExtension().appendingPathExtension("wal")
                BlazeAuthoritativeFileOps.removeItemIfExists(at: walURL, context: "recoverDatabase(damaged wal copy)")
            }
            return DatabaseRecoveryReport(
                destination: dataURL,
                recoveredRecords: scan.chains.count,
                unreadablePages: scan.unreadable,
                recordsWithOlderVersions: scan.duplicated.sorted { $0.uuidString < $1.uuidString },
                restoredIndexes: indexDefinitions.keys.sorted(),
                skippedWriteAheadLog: skippedWAL
            )
        }
        throw BlazeDBError.corruptedData(
            location: dataURL.path,
            reason: "no page could be read; the password may be wrong or the .salt file missing"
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
                      let id = Self.recordID(record),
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

        private static func recordID(_ record: BlazeDataRecord) -> UUID? {
            switch record.storage["id"] {
            case .uuid(let id): return id
            case .string(let text): return UUID(uuidString: text)
            default: return nil
            }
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
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { handle.compatClose() }
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw BlazeDBError.concurrentProcessAccessNotSupported(operation: "recover database", path: fileURL)
        }
        try body()
    }
}
