//  BlazeDBClient.swift
//  BlazeDB
//  Created by Michael Danylchuk on 6/15/25.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// MARK: - BlazeDocumentField serialization

extension BlazeDocumentField {
    func serializedString() -> String {
        switch self {
        case .string(let v): return v
        case .int(let v): return String(v)
        case .double(let v): return String(v)
        case .bool(let v): return v ? "true" : "false"
        case .date(let v): return ISO8601DateFormatter().string(from: v)
        case .uuid(let v): return v.uuidString
        case .data(let v): return "<Data: \(v.count) bytes>"
        case .array(let arr): return "[\(arr.map { $0.serializedString() }.joined(separator: ", "))]"
        case .dictionary(let dict): return "{\(dict.map { "\($0): \($1.serializedString())" }.joined(separator: ", "))}"
        case .vector(let vec): return "<Vector: \(vec.count) dimensions>"
        case .null: return "null"
        }
    }
}

extension Date {
    var iso8601: String { ISO8601DateFormatter().string(from: self) }
}

// MARK: - Integrity reporting

public struct IntegrityIssue {
    public enum Severity { case warning, error }
    public let severity: Severity
    public let message: String
}

public struct ValidationReport {
    public let ok: Bool
    public let issues: [IntegrityIssue]
}

// MARK: - Errors

public enum BlazeDBError: Error, LocalizedError, CustomStringConvertible {
    case recordExists(id: UUID? = nil, suggestion: String? = nil)
    case recordNotFound(id: UUID? = nil, collection: String? = nil, suggestion: String? = nil)
    case transactionFailed(String, underlyingError: Error? = nil)
    case migrationFailed(String, underlyingError: Error? = nil)
    case invalidQuery(reason: String, suggestion: String? = nil)
    case indexNotFound(field: String, availableIndexes: [String] = [])
    case invalidField(name: String, expectedType: String, actualType: String)
    case diskFull(availableSpace: Int64? = nil)
    case permissionDenied(operation: String, path: String? = nil)
    case databaseLocked(operation: String, timeout: TimeInterval? = nil, path: URL? = nil)
    /// Documented single-owner contract: a second open of the same DB file must fail with this
    /// error (lock conflict), not proceed as another writer. See WHY_SINGLE_WRITER.md.
    case concurrentProcessAccessNotSupported(operation: String, path: URL? = nil)
    case corruptedData(location: String, reason: String)
    case passwordTooWeak(PasswordStrengthValidator.PolicyFailure)
    case passwordMismatch
    case invalidData(reason: String)
    case invalidInput(reason: String)
    
    // MARK: - LocalizedError Implementation
    
    public var errorDescription: String? {
        switch self {
        case .recordExists(let id, let suggestion):
            var msg = "Record already exists"
            if let id = id { msg += " with ID: \(id)" }
            msg += ". Use update() to modify existing record or upsert() to insert-or-update."
            if let suggestion = suggestion { msg += " \(suggestion)" }
            return msg
            
        case .recordNotFound(let id, let collection, let suggestion):
            var msg = "Record not found"
            if let id = id { msg += " with ID: \(id)" }
            if let collection = collection { msg += " in collection '\(collection)'" }
            msg += ". The record may have been deleted or never existed."
            if let suggestion = suggestion { msg += " \(suggestion)" }
            else { msg += " Verify the ID is correct." }
            return msg
            
        case .transactionFailed(let reason, let underlying):
            var msg = "Transaction failed: \(reason)"
            if let underlying = underlying {
                msg += ". Underlying error: \(underlying.localizedDescription)"
            }
            return msg
            
        case .migrationFailed(let reason, let underlying):
            var msg = "Database migration failed: \(reason)"
            if let underlying = underlying {
                msg += ". Underlying error: \(underlying.localizedDescription)"
            }
            msg += " Database may be in inconsistent state. Restore from backup if available."
            return msg
            
        case .invalidQuery(let reason, let suggestion):
            var msg = "Invalid query: \(reason)"
            if let suggestion = suggestion {
                msg += ". Suggestion: \(suggestion)"
            }
            return msg
            
        case .indexNotFound(let field, let available):
            var msg = "No index found for field '\(field)'."
            if !available.isEmpty {
                msg += " Available indexes: \(available.joined(separator: ", "))."
            }
            msg += " Create an index with: db.createIndex(on: \"\(field)\") for better performance."
            return msg
            
        case .invalidField(let name, let expected, let actual):
            return "Field '\(name)' has invalid type: expected \(expected) but got \(actual). Check your data model."
            
        case .diskFull(let available):
            var msg = "Disk is full or nearly full."
            if let available = available {
                msg += " Only \(available / 1024 / 1024) MB available."
            }
            msg += " Free up disk space and try again."
            return msg
            
        case .permissionDenied(let operation, let path):
            var msg = "Permission denied for operation: \(operation)"
            if let path = path { msg += " at path: \(path)" }
            msg += ". Check file permissions and app sandbox entitlements."
            return msg
            
        case .databaseLocked(let operation, let timeout, let path):
            var msg = "Database is locked for operation: \(operation)"
            if let path = path {
                msg += " at path: \(path.path)"
            }
            msg += ". Another process is currently using this database."
            msg += " To resolve: Close the other process or wait for it to finish, then try again."
            if let timeout = timeout {
                msg += " (timeout: \(timeout)s)"
            }
            return msg

        case .concurrentProcessAccessNotSupported(let operation, let path):
            var msg = "Concurrent process access is not supported (single-process only)."
            msg += " Operation: \(operation)."
            if let path = path {
                msg += " Path: \(path.path)."
            }
            msg += " The database is held by another process or handle. Close other instances and try again."
            return msg

        case .corruptedData(let location, let reason):
            return "Data corruption detected at \(location): \(reason). Database integrity may be compromised. Restore from backup if available."
            
        case .passwordTooWeak(let failure):
            return failure.userMessage

        case .passwordMismatch:
            return "Password does not match the verified session for this database. Use the correct password or call clearSessionKeys() to force re-authentication."
            
        case .invalidData(let reason):
            return "Invalid data: \(reason). Check input data format and types."
            
        case .invalidInput(let reason):
            return "Invalid input: \(reason). Check your input parameters."
        }
    }
    
    // MARK: - CustomStringConvertible
    
    public var description: String {
        return errorDescription ?? "BlazeDBError"
    }
}

public enum BlazeCorruptionError: Error {
    case corrupt
}

// MARK: - BlazeDBClient

/// Encrypted database client for BlazeDB.
///
/// **Most apps only need the <doc:DailyAPI>:** hold one client on `SeekerDatabase.shared`, then `put`, `get`, namespace `query`, and `delete`.
/// This symbol page groups methods by task; the auto-generated list at the bottom is the full advanced reference.
public final class BlazeDBClient: @unchecked Sendable {
    /// `vacuum()` and rollback replace the collection while other threads use the client.
    internal var collection: DynamicCollection {
        get {
            collectionLock.lock()
            defer { collectionLock.unlock() }
            return currentCollection
        }
        set {
            collectionLock.lock()
            defer { collectionLock.unlock() }
            currentCollection = newValue
        }
    }
    /// `vacuum()` holds this while it runs, so that new readers wait for the new collection.
    internal let collectionLock = NSRecursiveLock()
    private var currentCollection: DynamicCollection

    /// Runs a read, again if `vacuum()` replaced the collection after the read had picked it up.
    internal func readCollection<T>(_ read: (DynamicCollection) throws -> T) throws -> T {
        while true {
            let used = collection
            do {
                return try read(used)
            } catch {
                guard collection !== used else { throw error }
            }
        }
    }
    public let name: String
    
    // MARK: - Process session key storage (see DATABASE_SESSION_KEY_LIFECYCLE.md)

    /// Clears all verified database sessions and KDF caches for this process.
    /// Use on logout, explicit security reset, or in test teardown.
    public static func clearSessionKeys() {
        DatabaseSessionStore.removeAllSessions()
        KeyManager.clearKeyCache()
    }

    /// Clears the verified session for one database path and its KDF cache entry only.
    public static func clearSessionKeys(for path: String) {
        if let kdfCacheKey = DatabaseSessionStore.removeSession(for: path) {
            KeyManager.clearKeyCache(for: kdfCacheKey)
        }
    }

    /// Clears all verified database sessions and KDF caches for this process.
    public static func clearCachedKey() {
        clearSessionKeys()
    }

    /// Clears the verified session for one database path and its KDF cache entry only.
    public static func clearCachedKey(for path: String) {
        clearSessionKeys(for: path)
    }

    private static func resolveEncryptionKey(
        dbPath: String,
        password: String,
        kdfSalt: Data
    ) throws -> (key: SymmetricKey, pendingSessionInstall: Bool) {
        if let session = DatabaseSessionStore.session(for: dbPath),
           session.salt == kdfSalt {
            guard DatabaseSessionStore.verifyPassword(password, session: session) else {
                throw BlazeDBError.passwordMismatch
            }
            BlazeLogger.debug("Using verified process-session encryption key (warm reopen)")
            return (session.derivedKey, false)
        }

        let derivedKey: SymmetricKey
        do {
            derivedKey = try OpenProfileCollector.measure("open.pbkdf2") {
                try KeyManager.getKey(from: password, salt: kdfSalt)
            }
            BlazeLogger.debug("✅ Encryption key derived from password (cold open)")
        } catch KeyManagerError.passwordTooWeak(let failure) {
            BlazeLogger.error(failure.logMessage)
            throw BlazeDBError.passwordTooWeak(failure)
        } catch {
            let errorMsg = "❌ Failed to derive encryption key: \(error.localizedDescription)"
            BlazeLogger.error(errorMsg)
            throw BlazeDBError.transactionFailed(errorMsg)
        }

        return (derivedKey, true)
    }

    /// If a signed layout exists but the given key does not verify it, probe the
    /// known cross-context PBKDF2 iteration counts and return the key that does.
    /// The verified key becomes the client key for both signing and page
    /// encryption, so a database written in one KDF context opens in the other.
    /// Falls back to the given key when no meta exists, the meta is not a
    /// decodable secure layout, or no candidate verifies (`requireReadableCatalog`
    /// then reports the failure). Also returns the layout that verified, if any.
    private static func reconcileKeyWithStoredLayout(
        candidateKey: SymmetricKey,
        metaURL: URL,
        password: String,
        kdfSalt: Data
    ) -> (key: SymmetricKey, layout: StorageLayout?) {
        guard FileManager.default.fileExists(atPath: metaURL.path),
              let data = try? Data(contentsOf: metaURL) else {
            return (candidateKey, nil)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let secureLayout = try? decoder.decode(StorageLayout.SecureLayout.self, from: data) else {
            return (candidateKey, nil)
        }
        if secureLayout.verify(using: candidateKey) {
            return (candidateKey, secureLayout.layoutWithSignedLog)
        }
        for iterations in KeyManager.crossContextPBKDF2IterationCandidates {
            guard let derived = try? KeyManager.deriveKeyPBKDF2(
                password: Data(password.utf8),
                salt: kdfSalt,
                iterations: iterations,
                keyLength: 32
            ) else { continue }
            let crossContextKey = SymmetricKey(data: derived)
            if secureLayout.verify(using: crossContextKey) {
                BlazeLogger.warn("Layout was signed under a different KDF context; adopting key derived with \(iterations) PBKDF2 iterations")
                return (crossContextKey, secureLayout.layoutWithSignedLog)
            }
        }
        return (candidateKey, nil)
    }

    /// With the data file and the catalog both gone, someone deleted the database and left its WAL.
    /// This is a new database: the old log must not be replayed into it, and is kept under another name.
    private static func setAsideLeftoverWAL(of fileURL: URL) throws {
        let walURL = fileURL.deletingPathExtension().appendingPathExtension("wal")
        guard WriteAheadLog.recordBytes(at: walURL) > 0 else { return }
        let asideURL = walURL.appendingPathExtension("orphaned-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: walURL, to: asideURL)
        BlazeLogger.warn("Found a WAL without its database; kept it as \(asideURL.lastPathComponent)")
    }

    /// Refuse to open an existing database whose catalog is missing or cannot be loaded,
    /// or whose data file is gone.
    /// Runs before anything writes to the data file or the WAL.
    /// - Parameter readSince: which file the catalog was when `verifiedLayout` was read.
    /// - Returns: What the catalog says about its log. `PageStore` asks once it has the lock: until then another process
    ///   can be closing the database, which saves the catalog and empties the log.
    @discardableResult
    internal static func requireReadableCatalog(
        fileURL: URL,
        metaURL: URL,
        verifiedLayout: StorageLayout? = nil,
        readSince: FileVersion? = nil,
        key: SymmetricKey,
        password: String?,
        kdfSalt: Data
    ) throws -> () throws -> CatalogLog? {
        let version = readSince ?? FileVersion(metaURL)
        func log(in layout: StorageLayout?) -> () throws -> CatalogLog? {
            return {
                if FileVersion(metaURL) == version { return layout?.log }
                guard StorageLayout.unsignedLayout(at: metaURL) == nil else { return nil }
                return try StorageLayout.loadSecure(from: metaURL, signingKey: key, password: password, salt: kdfSalt).log
            }
        }
        guard FileManager.default.fileExists(atPath: metaURL.path) else {
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                try setAsideLeftoverWAL(of: fileURL)
            }
            guard !existingDatabaseArtifactsPresent(for: fileURL) else {
                throw StorageLayout.missingCatalogError(metaURL: metaURL)
            }
            return log(in: nil)
        }
        do {
            let layout = try verifiedLayout
                ?? StorageLayout.loadSecure(from: metaURL, signingKey: key, password: password, salt: kdfSalt)
            let hasPages = ((try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber)?.intValue ?? 0 > 0
                || WriteAheadLog.recordBytes(at: fileURL.deletingPathExtension().appendingPathExtension("wal")) > 0
            guard layout.indexMap.isEmpty || hasPages else {
                throw BlazeDBError.corruptedData(
                    location: fileURL.path,
                    reason: "the data file is missing or empty but the catalog lists \(layout.indexMap.count) records; no file was changed"
                )
            }
            return log(in: layout)
        } catch let error as BlazeDBError {
            throw error
        } catch {
            // DynamicCollection compares an unsigned catalog with the pages, which needs the store.
            guard StorageLayout.unsignedLayout(at: metaURL) == nil else { return log(in: nil) }
            let failure = StorageLayout.openFailure(for: error, metaURL: metaURL)
            if failure is BlazeDBError { throw failure }
            throw BlazeDBError.transactionFailed(
                "❌ Failed to initialize storage: \(failure.localizedDescription)",
                underlyingError: failure
            )
        }
    }

    /// Every save of a catalog replaces the file, so this changes with it.
    internal struct FileVersion: Equatable {
        private let number: UInt64?, size: Int64?, changed: Date?

        init(_ url: URL) {
            let all = try? FileManager.default.attributesOfItem(atPath: url.path)
            number = (all?[.systemFileNumber] as? NSNumber)?.uint64Value
            size = (all?[.size] as? NSNumber)?.int64Value
            changed = all?[.modificationDate] as? Date
        }
    }

    private static func commitSessionIfNeeded(
        dbPath: String,
        key: SymmetricKey,
        password: String,
        kdfSalt: Data,
        pendingSessionInstall: Bool
    ) {
        guard pendingSessionInstall else { return }
        let kdfCacheKey = KeyManager.passwordSaltCacheKey(password: password, salt: kdfSalt)
        DatabaseSessionStore.installSession(
            path: dbPath,
            derivedKey: key,
            password: password,
            salt: kdfSalt,
            kdfCacheKey: kdfCacheKey
        )
        BlazeLogger.debug("✅ Verified database session installed for process lifetime")
    }

    /// Serializes client mutations and transaction begin/commit/rollback/close.
    /// This is in-process write serialization on top of PageStore's exclusive file ownership —
    /// not a substitute for the cross-process flock.
    internal let writeLock = NSRecursiveLock()
    private let transactionLogLock = NSLock()  // 🔒 Dedicated lock for WAL writes

    private static func stablePathDigestHex(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return Data(digest).map { String(format: "%02x", $0) }.joined()
    }

    private static func kdfSaltURL(for fileURL: URL) -> URL {
        fileURL.deletingPathExtension().appendingPathExtension("salt")
    }

    private static func existingDatabaseArtifactsPresent(for fileURL: URL) -> Bool {
        let sidecarBase = fileURL.deletingPathExtension()
        let candidates = [
            fileURL,
            sidecarBase.appendingPathExtension("meta")
        ]
        if WriteAheadLog.recordBytes(at: sidecarBase.appendingPathExtension("wal")) > 0 { return true }

        return candidates.contains { url in
            guard FileManager.default.fileExists(atPath: url.path),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber else {
                return false
            }
            return size.uint64Value > 0
        }
    }

    private static func interruptedTransactions(fileURL: URL) -> [(backup: URL, meta: URL, state: URL)] {
        let startupBase = fileURL.deletingPathExtension().lastPathComponent
        let startupPrefixes: [String] = {
            let stable = "\(startupBase)-\(Self.stablePathDigestHex(fileURL.path))"
            var legacyHasher = Hasher()
            legacyHasher.combine(fileURL.path)
            let legacy = "\(startupBase)-\(String(abs(legacyHasher.finalize()), radix: 16))"
            return stable == legacy ? [stable] : [stable, legacy]
        }()
        let folder = fileURL.deletingLastPathComponent()
        return startupPrefixes.map { prefix in
            (backup: folder.appendingPathComponent("txn_in_progress-\(prefix).blazedb"),
             meta: folder.appendingPathComponent("txn_in_progress-\(prefix).meta"),
             state: folder.appendingPathComponent("txn_in_progress-\(prefix).state"))
        }
    }

    private static func interruptedOperationFiles(fileURL: URL) -> [URL] {
        interruptedTransactions(fileURL: fileURL).flatMap { [$0.backup, $0.state] } + [vacuumIntentURL(for: fileURL)]
    }

    /// Puts back what an interrupted transaction, restore or vacuum left. The caller holds the swap lock.
    static func recoverInterruptedOperations(fileURL: URL, metaURL: URL) throws {
        // These files also exist while another client is in a transaction or in vacuum().
        // Only without a live owner do they mean that something was interrupted.
        let leftovers = interruptedOperationFiles(fileURL: fileURL)
        if leftovers.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            try PageStore.withExclusiveAccess(toExisting: fileURL, operation: "open database") {
                try OpenProfileCollector.measure("open.txn_recovery") {
                    for transaction in interruptedTransactions(fileURL: fileURL) {
                        try Self.restoreDurableTransactionBackupIfPresent(
                            fileURL: fileURL,
                            metaURL: metaURL,
                            backupURL: transaction.backup,
                            metaBackupURL: transaction.meta,
                            stateURL: transaction.state
                        )
                    }
                }

                // Restore VACUUM backups before PageStore opens files (avoids stale handles).
                try OpenProfileCollector.measure("open.vacuum_pre_recovery") {
                    try Self.recoverFromVacuumCrashIfNeeded(fileURL: fileURL, metaURL: metaURL)
                }
            }
        }
    }

    internal static func loadOrCreateKDFSalt(for fileURL: URL) throws -> Data {
        let saltURL = kdfSaltURL(for: fileURL)
        let fm = FileManager.default
        // Of two first opens at once, the second must use the salt of the first.
        let swapLock = fm.fileExists(atPath: saltURL.path)
            ? nil : try FileSwapLock(locking: fileURL.deletingLastPathComponent(), for: fileURL, operation: "open database")
        defer { swapLock?.release() }

        let saltFileExists = fm.fileExists(atPath: saltURL.path)
        if saltFileExists {
            let existing = try Data(contentsOf: saltURL)
            if !existing.isEmpty {
                return existing
            }
        }

        // After a crash in vacuum() or a restore, the database can consist of its backup only.
        let hasExistingArtifacts = existingDatabaseArtifactsPresent(for: fileURL)
            || interruptedOperationFiles(fileURL: fileURL).contains { fm.fileExists(atPath: $0.path) }
        if !saltFileExists && hasExistingArtifacts {
            return KeyManager.legacyPasswordSalt
        }

        guard !hasExistingArtifacts else {
            throw BlazeDBError.corruptedData(
                location: saltURL.path,
                reason: "Missing or empty KDF salt sidecar for an existing encrypted database. Restore the original .salt file from backup."
            )
        }

        let salt = try SecureRandom.bytesStrict(count: 16)
        try SecureFileAttributes.writeOwnerOnly(salt, to: saltURL)
        return salt
    }

    // MARK: - Transaction Snapshot (V1.5: replaces file-copy transactions)
    // On beginTransaction, snapshot indexMap, secondaryIndexes, and baseline records.
    // On rollback, restore those structures under the collection barrier so readers cannot
    // observe a half-rolled-back index/layout. Pages the txn wrote are zeroed and the
    // free-list is restored, so freed baseline pages cannot be handed out again.
    // Commit discards the snapshot only after persist + WAL checkpoint succeed.
    var transactionIndexMapSnapshot: [UUID: [Int]]?
    var transactionRecordSnapshot: [UUID: BlazeDataRecord]?
    var transactionSecondaryIndexesSnapshot: [String: [CompoundIndexKey: Set<UUID>]]?
    var transactionRangeIndexFieldsSnapshot: [String] = []
    var transactionFreePagesSnapshot: [Int] = []
    var transactionNextPageIndexSnapshot: Int = 0
    var transactionSettingsSnapshot: DynamicCollection.CatalogSettings?
    /// How many `performSafeWrite` calls are running inside each other. Guarded by `writeLock`.
    var safeWriteDepth = 0
    /// Open while a transaction or an outermost `performSafeWrite` runs.
    let uncommittedRows = UncommittedRows()
    /// A failed write took records back after a trigger had begun the open transaction. Rolling that back restores
    /// them, and no live query knows. Guarded by `writeLock`.
    var rollbackRestoresTakenBackRecords = false
    /// Changes before `pendingChanges`, which no transaction rollback drops. They wait only for the outermost
    /// `performSafeWrite` to end. Guarded by `writeLock`.
    var settledChanges: [DatabaseChange] = []
    /// Changes of the open transaction or, without one, of the running write, in write order. A rollback drops
    /// them. Guarded by `writeLock`.
    var pendingChanges: [DatabaseChange] = []
    /// How often `savepoint()` ran since the last `endAllSavepoints()`. The next savepoint's files get the next number.
    /// Guarded by `writeLock`.
    var savepointCount: Int = 0
    
    // BLOCKER #2 FIX: Vacuum state management (internal for extensions)
    internal var isVacuuming: Bool = false
    internal let vacuumLock = NSLock()
    #if DEBUG
    /// Runs while vacuum() has moved the old files away and the new ones are not there yet.
    var vacuumSwapHookForTests: (() -> Void)?
    #endif

    // For reloads
    internal let fileURL: URL
    
    /// Thread-safe close state management
    private var _isClosedValue: Bool = false
    private let closedStateLock = NSLock()
    private var _transactionRecoveryRequired = false

    /// See `requireReopen()`.
    internal var transactionRecoveryRequired: Bool {
        closedStateLock.lock()
        defer { closedStateLock.unlock() }
        return _transactionRecoveryRequired
    }

    /// Refuses every operation until a new client opens the database. Call it when the next open can put the durable
    /// backup of a transaction back: that would undo whatever is written from now on.
    internal func requireReopen() {
        closedStateLock.lock()
        _transactionRecoveryRequired = true
        closedStateLock.unlock()
        collection.requireReopen()
        QueryCache.shared.clearAll()
        #if !BLAZEDB_LINUX_CORE
        collection.invalidateQueryCacheSync()
        #endif
    }
    
    /// Internal flag tracking close state (thread-safe)
    internal var _isClosed: Bool {
        get {
            closedStateLock.lock()
            defer { closedStateLock.unlock() }
            return _isClosedValue
        }
        set {
            closedStateLock.lock()
            defer { closedStateLock.unlock() }
            _isClosedValue = newValue
        }
    }
    
    internal let metaURL: URL
    internal let project: String
    internal var password: String?  // Cleared on close to reduce plaintext lifetime
    internal let kdfSalt: Data
    internal let encryptionKey: SymmetricKey

    @inline(__always)
    internal var shouldEnforceRLS: Bool {
        rls.isEnabled() && rls.hasPolicies()
    }

    private func enforceRLS(_ operation: PolicyOperation, record: BlazeDataRecord) throws {
        guard shouldEnforceRLS else { return }
        guard rls.isAllowed(operation: operation, record: record) else {
            throw BlazeDBError.permissionDenied(
                operation: "RLS denied \(operation.rawValue.uppercased())",
                path: fileURL.path
            )
        }
    }

    // MARK: - Init
    
    /// Initializes a new BlazeDB client instance.
    ///
    /// Creates or opens a database at the specified file URL with encryption enabled.
    /// The database uses AES-256 encryption with a key derived from the provided password.
    ///
    /// - Parameters:
    ///   - name: A human-readable name for this database instance
    ///   - fileURL: The file system location where the database will be stored
    ///   - password: Password used to derive the encryption key (using PBKDF2)
    ///   - project: Optional project namespace (defaults to "Default")
    /// - Throws: BlazeDBError if initialization, migration, or recovery fails
    ///
    /// - Important: The same password must be used for subsequent opens of the same database.
    ///
    /// ## Example
    /// ```swift
    /// let dbURL = FileManager.default.temporaryDirectory
    ///     .appendingPathComponent("myapp.blazedb")
    /// let db = try BlazeDBClient(name: "MyApp", fileURL: dbURL, password: "secure123")
    /// ```
    public init(name: String, fileURL: URL, password: String, project: String = "Default") throws {
        // CRITICAL: Validate database name to prevent path traversal attacks
        // Database names should not contain path traversal characters or null bytes
        guard !name.contains("../") && !name.contains("..\\") && !name.contains("\0") else {
            throw BlazeDBError.invalidInput(reason: "Invalid database name: contains path traversal characters or null bytes")
        }
        guard !name.isEmpty && name.count <= 255 else {
            throw BlazeDBError.invalidInput(reason: "Invalid database name: must be non-empty and <= 255 characters")
        }
        
        // CRITICAL: Validate project name to prevent path traversal attacks
        guard !project.contains("../") && !project.contains("..\\") && !project.contains("\0") else {
            throw BlazeDBError.invalidInput(reason: "Invalid project name: contains path traversal characters or null bytes")
        }
        guard !project.isEmpty && project.count <= 255 else {
            throw BlazeDBError.invalidInput(reason: "Invalid project name: must be non-empty and <= 255 characters")
        }
        
        BlazeLogger.info("🔷 Initializing BlazeDB: '\(name)' at \(fileURL.path)")
        
        self.name = name
        self.fileURL = fileURL
        let metaURL = fileURL.deletingPathExtension().appendingPathExtension("meta")
        self.metaURL = metaURL
        let resolvedProject = UserDefaults.standard.string(forKey: "activeProject") ?? project
        self.project = resolvedProject
        self.password = password
        let kdfSalt = try OpenProfileCollector.measure("open.load_kdf_salt") {
            try Self.loadOrCreateKDFSalt(for: fileURL)
        }
        self.kdfSalt = kdfSalt

        // 🔑 Resolve encryption key: cold open runs PBKDF2; warm reopen reuses process session.
        let dbPath = fileURL.path
        let keyResolution = try Self.resolveEncryptionKey(
            dbPath: dbPath,
            password: password,
            kdfSalt: kdfSalt
        )
        // Nobody may replace the files between here and the lock that PageStore takes.
        let swapLock = try FileSwapLock(for: fileURL, operation: "open database")
        defer { swapLock.release() }

        // Crash-safe recovery must happen before PageStore opens the files.
        try Self.recoverInterruptedOperations(fileURL: fileURL, metaURL: metaURL)

        // The PBKDF2 iteration count is context-dependent (production vs XCTest),
        // so an existing layout may be signed with a key this context cannot
        // re-derive from password+salt alone. Adopt the key that verifies it.
        let catalogVersion = FileVersion(metaURL)
        let reconciled = Self.reconcileKeyWithStoredLayout(
            candidateKey: keyResolution.key,
            metaURL: metaURL,
            password: password,
            kdfSalt: kdfSalt
        )
        let key = reconciled.key
        // PageStore replays the WAL as soon as it opens, so refuse before that point.
        let catalogLog = try Self.requireReadableCatalog(
            fileURL: fileURL,
            metaURL: metaURL,
            verifiedLayout: reconciled.layout,
            readSince: catalogVersion,
            key: key,
            password: password,
            kdfSalt: kdfSalt
        )
        let pendingSessionInstall = keyResolution.pendingSessionInstall
        self.encryptionKey = key

        // CRASH SAFETY: Recover from incomplete VACUUM AFTER initializing collection
        // Note: recoverFromVacuumCrashIfNeeded is an instance method, called after collection is created
        // Recovery will be attempted after collection initialization below
        
        // Init store + collection
        do {
            // Verify files don't exist before initialization
            let mainExists = FileManager.default.fileExists(atPath: fileURL.path)
            let metaExists = FileManager.default.fileExists(atPath: metaURL.path)
            BlazeLogger.debug("BlazeDBClient.init: Before PageStore init: main=\(mainExists), meta=\(metaExists)")
            
            // Note: We don't remove existing meta files here - they should be loaded by DynamicCollection
            // Test cleanup helpers handle aggressive cleanup in test scenarios
            
            BlazeLogger.debug("Creating PageStore...")
            let store = try OpenProfileCollector.measure("open.page_store_init") {
                try PageStore(fileURL: fileURL, key: key, catalogOwnsWAL: true, catalogLog: catalogLog)
            }
            swapLock.release()
            BlazeLogger.debug("PageStore created")
            
            // Check again after PageStore init
            let metaExistsAfter = FileManager.default.fileExists(atPath: metaURL.path)
            BlazeLogger.debug("After PageStore init: meta=\(metaExistsAfter)")
            
            BlazeLogger.debug("Creating DynamicCollection...")
            let collection = try OpenProfileCollector.measure("open.dynamic_collection_init") {
                try DynamicCollection(store: store,
                                      metaURL: metaURL,
                                      project: resolvedProject,
                                      encryptionKey: key,
                                      password: password,
                                      kdfSalt: kdfSalt)
            }
            self.currentCollection = collection
            BlazeLogger.debug("✅ DynamicCollection created")
            
            // Validate format version after collection is initialized
            try OpenProfileCollector.measure("open.format_version") {
                if FileManager.default.fileExists(atPath: metaURL.path) {
                    try validateFormatVersion()
                } else {
                    try storeFormatVersion()
                }
            }
        } catch {
            let errorMsg = "❌ Failed to initialize storage: \(error.localizedDescription)"
            BlazeLogger.error(errorMsg)
            if let nsError = error as NSError? {
                BlazeLogger.error("❌ Error domain: \(nsError.domain), code: \(nsError.code)")
                if !nsError.userInfo.isEmpty {
                    BlazeLogger.error("❌ Error userInfo: \(nsError.userInfo)")
                }
            }
            if let blazeError = error as? BlazeDBError {
                throw blazeError
            }
            throw BlazeDBError.transactionFailed(errorMsg, underlyingError: error)
        }

        // Migration and recovery
        do {
            try OpenProfileCollector.measure("open.migration") {
                try performMigrationIfNeeded()
            }
            BlazeLogger.debug("✅ Migration check complete")
        } catch {
            let errorMsg = "❌ Migration failed: \(error.localizedDescription)"
            BlazeLogger.error(errorMsg)
            // Pass the underlying error for better debugging
            throw BlazeDBError.migrationFailed(errorMsg, underlyingError: error)
        }
        
        do {
            try OpenProfileCollector.measure("open.post_init_recovery") {
                // CRASH SAFETY: Recover from incomplete VACUUM first
                try recoverFromVacuumCrashIfNeeded()
                
                // Update metrics: recovery started
                metrics.setRecoveryState(.inProgress)
                
                try removeLegacyNDJSONTransactionLogFilesIfPresent()
                BlazeLogger.debug("✅ Legacy NDJSON transaction log cleanup complete (binary WAL replay is in PageStore init)")
                
                // Update metrics: recovery completed
                metrics.setRecoveryState(.completed)
                
                // Log lifecycle event (structured)
                BlazeLogger.info("📊 [LIFECYCLE] recovery_completed")
            }
        } catch {
            let errorMsg = "❌ Recovery failed: \(error.localizedDescription)"
            BlazeLogger.error(errorMsg)
            
            // Update metrics: recovery failed
            metrics.setRecoveryState(.failed)
            
            // Log lifecycle event (structured)
            BlazeLogger.error("📊 [LIFECYCLE] recovery_failed reason=\(error.localizedDescription)")

            throw BlazeDBError.transactionFailed(errorMsg, underlyingError: error)
        }

        Self.commitSessionIfNeeded(
            dbPath: dbPath,
            key: key,
            password: password,
            kdfSalt: kdfSalt,
            pendingSessionInstall: pendingSessionInstall
        )

        BlazeLogger.info("✅ BlazeDB '\(name)' initialized successfully")
        
        #if !BLAZEDB_LINUX_CORE
        // Reload triggers from storage
        reloadTriggers()
        #endif
        
        // SECURITY AUDIT: Auto-enable CRC32 for unencrypted databases
        if password.isEmpty {
            BlazeBinaryEncoder.crc32Mode = .enabled
            BlazeLogger.info("🔒 Auto-enabled CRC32 for unencrypted database (corruption detection)")
        }
    }

    public convenience init(name: String, fileURL: URL, password: String) throws {
        try self.init(name: name, fileURL: fileURL, password: password, project: "Default")
    }
    
    /// Failable initializer for simpler usage without try-catch.
    ///
    /// Creates a BlazeDB instance, returning `nil` if initialization fails.
    /// Errors are logged automatically - check console/logs for details.
    ///
    /// - Parameters:
    ///   - name: A human-readable name for this database instance
    ///   - fileURL: The file system location where the database will be stored
    ///   - password: Password used to derive the encryption key (must be 8+ characters)
    ///   - project: Optional project namespace (defaults to "Default")
    ///
    /// - Returns: A BlazeDBClient instance, or `nil` if initialization failed
    ///
    /// ## Example - Simple Usage (No try-catch)
    /// ```swift
    /// guard let db = BlazeDBClient(name: "MyApp", at: url, password: "secure-pass-123") else {
    ///     print("Failed to initialize database - check logs")
    ///     return
    /// }
    /// // Use db...
    /// ```
    ///
    /// ## Example - With Error Details
    /// ```swift
    /// do {
    ///     let db = try BlazeDBClient(name: "MyApp", fileURL: url, password: "secure-pass-123")
    ///     // Use db...
    /// } catch {
    ///     print("Database init failed: \(error)")
    /// }
    /// ```
    public convenience init?(name: String, at fileURL: URL, password: String, project: String = "Default") {
        do {
            try self.init(name: name, fileURL: fileURL, password: password, project: project)
        } catch {
            BlazeLogger.error("❌ Failed to initialize BlazeDB '\(name)': \(error)")
            return nil
        }
    }
    
    /// Automatically flushes unsaved changes when the database is deallocated
    deinit {
        // CRITICAL: Clean up auto vacuum timer to prevent memory leak
        // When BlazeDBClient is deallocated, the timer must be invalidated and removed from static dictionary
        // Otherwise, the timer will remain in memory indefinitely
        cleanupAutoVacuumTimer()

        // Ensure deterministic resource release (file locks/handles) on deallocation.
        if !_isClosed {
            try? close()
        }
#if !canImport(ObjectiveC)
        // Linux fallback associated-object storage uses explicit cleanup.
        AssociatedObjects.removeAllAssociatedObjects(for: self)
#endif
    }

    // MARK: - Transaction log

    private var transactionArtifactPrefix: String {
        let digest = Self.stablePathDigestHex(fileURL.path)
        let base = fileURL.deletingPathExtension().lastPathComponent
        return "\(base)-\(digest)"
    }

    private var legacyTransactionLogURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("txn_log.json")
    }

    internal var transactionLogURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("txn_log-\(transactionArtifactPrefix).json")
    }

    internal var transactionBackupURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("txn_in_progress-\(transactionArtifactPrefix).blazedb")
    }

    private var transactionMetaBackupURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("txn_in_progress-\(transactionArtifactPrefix).meta")
    }

    private var transactionStateURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("txn_in_progress-\(transactionArtifactPrefix).state")
    }

    private struct DurableTransactionState: Codable {
        let phase: String
        let startedAtISO8601: String
        /// Sizes of the two backup files. Missing in files written by 2.8.2 and older.
        var backupSize: Int?
        var metaSize: Int?
    }

    private static func fileSize(_ url: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue
    }

    /// From now on, the next open puts the backup back, unless `clearDurableTransactionArtifacts()` ran.
    internal func writeDurableTransactionState(phase: String) throws {
        let data = try JSONEncoder().encode(DurableTransactionState(
            phase: phase,
            startedAtISO8601: ISO8601DateFormatter().string(from: Date()),
            backupSize: Self.fileSize(transactionBackupURL),
            metaSize: Self.fileSize(transactionMetaBackupURL)
        ))
        do {
            try BlazeAuthoritativeFileOps.replace(transactionStateURL, with: data)
        } catch {
            // The caller gives up, so the backup must not be restored over what is written from now on.
            if phase == Self.openPhase, FileManager.default.fileExists(atPath: transactionStateURL.path) {
                do { try clearDurableTransactionArtifacts() } catch { requireReopen() }
            }
            throw error
        }
    }

    internal func createDurableTransactionBackups() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: transactionBackupURL.path) {
            try fm.removeItem(at: transactionBackupURL)
        }
        if fm.fileExists(atPath: transactionMetaBackupURL.path) {
            try fm.removeItem(at: transactionMetaBackupURL)
        }
        try BlazeAuthoritativeFileOps.copyFile(at: fileURL, to: transactionBackupURL)
        if fm.fileExists(atPath: metaURL.path) {
            try StorageLayout.copySecure(from: metaURL, to: transactionMetaBackupURL, signingKey: encryptionKey)
        }
        // The state file, written next, says that these copies are complete.
        try BlazeAuthoritativeFileOps.synchronize([transactionBackupURL, transactionMetaBackupURL])
    }

    /// Puts the pre-transaction files back in this process, as the next open would.
    internal func restoreDurableTransactionBackup() throws {
        try Self.restoreDurableTransactionBackupIfPresent(
            fileURL: fileURL,
            metaURL: metaURL,
            backupURL: transactionBackupURL,
            metaBackupURL: transactionMetaBackupURL,
            stateURL: transactionStateURL
        )
    }

    internal static let openPhase = "open"
    private static let finishedPhase = "finished"

    /// Nil for a state file that cannot be decoded, which counts as interrupted.
    private static func durableTransactionState(at url: URL) throws -> DurableTransactionState? {
        let data = try Data(contentsOf: url)
        do {
            return try JSONDecoder().decode(DurableTransactionState.self, from: data)
        } catch {
            BlazeLogger.warn("Unreadable transaction state file \(url.path): \(error.localizedDescription)")
            return nil
        }
    }

    /// Ends a transaction, its rollback or a restore whose result is on disk.
    ///
    /// When this throws, the next open can still put the backup back over the result. Do not report success then,
    /// and do not let anything else be written.
    internal func clearDurableTransactionArtifacts() throws {
        try Self.markTransactionFinished(transactionStateURL)
        #if DEBUG
        if ProcessInfo.processInfo.environment["BLAZEDB_SIMULATE_TXN_CLEANUP_FAILURE"] != nil { return }
        #endif
        // The state file marks the backup as the version to restore, so it goes first.
        BlazeAuthoritativeFileOps.removeItemIfExists(at: transactionStateURL, context: "clearDurableTransactionArtifacts(state)")
        BlazeAuthoritativeFileOps.removeItemIfExists(at: transactionBackupURL, context: "clearDurableTransactionArtifacts(backup)")
        BlazeAuthoritativeFileOps.removeItemIfExists(at: transactionMetaBackupURL, context: "clearDurableTransactionArtifacts(metaBackup)")
    }

    /// After this the backup is never put back. When it throws, it still can be.
    private static func markTransactionFinished(_ stateURL: URL) throws {
        do {
            // In place: until this is on the disk nothing was reported as saved, and a half written state file counts
            // as interrupted.
            let state = DurableTransactionState(phase: finishedPhase, startedAtISO8601: ISO8601DateFormatter().string(from: Date()))
            try BlazeAuthoritativeFileOps.overwriteJSON(stateURL, with: JSONEncoder().encode(state))
            // The file can be one whose name did not reach the disk when it was written. An older one would come back.
            try BlazeAuthoritativeFileOps.syncFolder(of: stateURL)
        } catch {
            BlazeLogger.warn("Could not mark the transaction as finished, removing its state file instead: \(error)")
            try BlazeAuthoritativeFileOps.removeForGood(stateURL)
        }
    }

    private static func restoreDurableTransactionBackupIfPresent(
        fileURL: URL,
        metaURL: URL,
        backupURL: URL,
        metaBackupURL: URL,
        stateURL: URL
    ) throws {
        let fm = FileManager.default
        let hasBackup = fm.fileExists(atPath: backupURL.path)
        let hasState = fm.fileExists(atPath: stateURL.path)
        guard hasBackup || hasState else { return }

        // beginTransaction writes the state file only after both copies are complete. Without it
        // the backup may be half written, or belong to a transaction that already committed.
        guard hasState else {
            BlazeLogger.warn("Discarding transaction backup without a state file")
            // If its removal is not on the disk yet, a power loss would bring the state file back after new writes.
            try BlazeAuthoritativeFileOps.removeForGood(stateURL)
            BlazeAuthoritativeFileOps.removeItemIfExists(at: backupURL, context: "restoreDurableTransactionBackupIfPresent(incomplete backup)")
            BlazeAuthoritativeFileOps.removeItemIfExists(at: metaBackupURL, context: "restoreDurableTransactionBackupIfPresent(incomplete metaBackup)")
            return
        }

        let state = try durableTransactionState(at: stateURL)

        if state?.phase == finishedPhase {
            BlazeLogger.info("The last transaction or restore was finished; removing its backup")
            // What was read here may not be on the disk yet, when the sync failed or the process was killed before it.
            try markTransactionFinished(stateURL)
            for (artifact, name) in [(stateURL, "state"), (backupURL, "backup"), (metaBackupURL, "metaBackup")] {
                BlazeAuthoritativeFileOps.removeItemIfExists(at: artifact, context: "restoreDurableTransactionBackupIfPresent(finished \(name))")
            }
            return
        }

        if let state {
            BlazeLogger.warn("Detected interrupted transaction state '\(state.phase)'; restoring pre-transaction backup")
        } else {
            BlazeLogger.warn("Detected interrupted transaction artifacts; restoring pre-transaction backup")
        }

        guard hasBackup else {
            BlazeAuthoritativeFileOps.removeItemIfExists(at: stateURL, context: "restoreDurableTransactionBackupIfPresent(orphan state)")
            throw BlazeDBError.transactionFailed("Transaction state file exists but backup file is missing")
        }

        // The backup replaces the database, so a cut off one must not.
        for (backup, size) in [(backupURL, state?.backupSize), (metaBackupURL, state?.metaSize)] {
            guard let size, fileSize(backup) != size else { continue }
            throw BlazeDBError.corruptedData(
                location: backup.path,
                reason: "the backup of an interrupted transaction is incomplete; no file was changed"
            )
        }

        if fm.fileExists(atPath: fileURL.path) {
            try fm.removeItem(at: fileURL)
        }
        try fm.copyItem(at: backupURL, to: fileURL)

        if fm.fileExists(atPath: metaBackupURL.path) {
            BlazeAuthoritativeFileOps.removeItemIfExists(at: metaURL, context: "restoreDurableTransactionBackupIfPresent(meta replace)")
            try fm.copyItem(at: metaBackupURL, to: metaURL)
        }
        try BlazeAuthoritativeFileOps.synchronize([fileURL, metaURL])

        // beginTransaction empties the WAL before it takes the backup, so everything in the WAL
        // now belongs to the interrupted transaction. Replaying it would undo this restore.
        try BlazeAuthoritativeFileOps.removeForGood(fileURL.deletingPathExtension().appendingPathExtension("wal"))

        // Before anything new is written, or the open after this one would put the backup back over it.
        try markTransactionFinished(stateURL)
        BlazeAuthoritativeFileOps.removeItemIfExists(at: stateURL, context: "restoreDurableTransactionBackupIfPresent(state)")
        BlazeAuthoritativeFileOps.removeItemIfExists(at: backupURL, context: "restoreDurableTransactionBackupIfPresent(backup)")
        BlazeAuthoritativeFileOps.removeItemIfExists(at: metaBackupURL, context: "restoreDurableTransactionBackupIfPresent(metaBackup)")
    }

    internal func legacyTransactionLogNoOp(_ operation: String, payload: [String: BlazeDocumentField]) {
        // V1.5+: Intentionally empty. Document durability uses binary WAL in PageStore, not NDJSON logs.
        // Rollback for non-transactional writes uses in-memory indexMap snapshots (see performSafeWrite).
    }

    /// Removes obsolete **legacy NDJSON** transaction log sidecar files, if present.
    ///
    /// This does **not** replay the binary write-ahead log. **Binary WAL replay** happens inside
    /// `PageStore` initialization (`WALMode.legacy` default) before the client runs recovery.
    /// Pre-V1.5 NDJSON logs are not part of current high-level document durability; this method
    /// only deletes known legacy filenames to avoid stale files confusing operators.
    ///
    /// - Throws: Only if file removal fails in a way surfaced by `FileManager` (rare).
    public func removeLegacyNDJSONTransactionLogFilesIfPresent() throws {
        // V1.5: Clean up legacy transaction log files if they exist.
        // New WAL replay happens at the PageStore level.
        let fm = FileManager.default
        let candidates = [transactionLogURL, legacyTransactionLogURL]
        for logURL in candidates where fm.fileExists(atPath: logURL.path) {
            do {
                try fm.removeItem(at: logURL)
                BlazeLogger.info("Cleaned up transaction log: \(logURL.lastPathComponent)")
            } catch {
                BlazeLogger.warn("removeLegacyNDJSONTransactionLogFilesIfPresent: could not remove \(logURL.path): \(error.localizedDescription)")
            }
        }
        // Leave active durable transaction artifacts alone unless explicitly restored/cleared.
    }

    /// Deprecated. Use ``removeLegacyNDJSONTransactionLogFilesIfPresent()`` instead.
    ///
    /// This name incorrectly suggested WAL or operation replay; behavior is legacy NDJSON file cleanup only.
    @available(*, deprecated, renamed: "removeLegacyNDJSONTransactionLogFilesIfPresent")
    public func replayTransactionLogIfNeeded() throws {
        try removeLegacyNDJSONTransactionLogFilesIfPresent()
    }

    // MARK: - CRUD

    /// Shared validation and before-insert transforms for all public insert entry points.
    private func prepareRecordForInsert(
        _ data: BlazeDataRecord,
        explicitID: UUID? = nil
    ) throws -> (record: BlazeDataRecord, id: UUID) {
        var record = data
        let id: UUID
        if let explicitID {
            id = explicitID
            record.storage["id"] = .uuid(id)
        } else if case let .uuid(existingID)? = record.storage["id"] {
            id = existingID
        } else if case let .string(idStr)? = record.storage["id"], let parsed = UUID(uuidString: idStr) {
            id = parsed
            record.storage["id"] = .uuid(parsed)
        } else {
            id = UUID()
            record.storage["id"] = .uuid(id)
        }

        if record.storage["createdAt"] == nil {
            record.storage["createdAt"] = .date(Date())
        }

        try validateAgainstSchema(record)

        var modifiedRecord: BlazeDataRecord? = record
        try triggerManager.executeTriggers(for: .beforeInsert, record: record, modifiedRecord: &modifiedRecord)
        try executeEnhancedTriggers(
            for: .beforeInsert,
            record: record,
            modifiedRecord: &modifiedRecord,
            collection: collection,
            collectionName: name
        )
        let recordToInsert = modifiedRecord ?? record

        try enforceRLS(.insert, record: recordToInsert)
        try validateForeignKeys(for: recordToInsert, operation: "insert")
        try validateCheckConstraints(in: recordToInsert)
        try validateUniqueConstraints(in: recordToInsert)

        return (recordToInsert, id)
    }

    private func runAfterInsertTriggers(for record: BlazeDataRecord) throws {
        var modifiedRecord: BlazeDataRecord? = record
        try triggerManager.executeTriggers(for: .afterInsert, record: record, modifiedRecord: &modifiedRecord)
        try executeEnhancedTriggers(
            for: .afterInsert,
            record: record,
            modifiedRecord: &modifiedRecord,
            collection: collection,
            collectionName: name
        )
    }

    /// Inserts a new record into the database.
    ///
    /// If the record doesn't have an `id` field, a new UUID will be generated automatically.
    /// A `createdAt` timestamp is also added if not present.
    ///
    /// - Parameter data: The record to insert
    /// - Returns: The UUID of the inserted record
    /// - Throws: BlazeDBError if insertion fails
    ///
    /// ## Example
    /// ```swift
    /// let record = BlazeDataRecord([
    ///     "title": .string("Hello"),
    ///     "count": .int(42)
    /// ])
    /// let id = try db.insert(record)
    /// ```
    public func insert(_ data: BlazeDataRecord) throws -> UUID {
        let startTime = Date()
        
        do {
            let prepared = try prepareRecordForInsert(data)

            try performSafeWrite {
                _ = try collection.insert(prepared.record)
                notifyInsert(id: prepared.id)
            }
            legacyTransactionLogNoOp("insert", payload: prepared.record.storage)
            
            try runAfterInsertTriggers(for: prepared.record)
            
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry (if enabled)
            let insertDuration = Date().timeIntervalSince(startTime) * 1000 // Convert to ms
            telemetry.record(operation: "insert", duration: insertDuration, success: true, recordCount: 1)
            #endif
            
            return prepared.id
        } catch {
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry for failure
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "insert", duration: duration, success: false, recordCount: 0, error: error)
            #endif
            throw error
        }
    }

    /// Insert a record with a specific UUID (for transaction tests and deterministic inserts)
    public func insert(_ data: BlazeDataRecord, id: UUID) throws {
        let prepared = try prepareRecordForInsert(data, explicitID: id)
        try performSafeWrite {
            _ = try collection.insert(prepared.record)
            notifyInsert(id: prepared.id)
        }
        legacyTransactionLogNoOp("insert", payload: prepared.record.storage)
        try runAfterInsertTriggers(for: prepared.record)
    }
    
    /// Insert multiple records in a single batch (much faster than individual inserts)
    ///
    /// OPTIMIZED: Uses batch insert for 3-5x speedup over individual operations.
    ///
    /// - Parameter records: Array of records to insert
    /// - Returns: Array of UUIDs for the inserted records
    /// - Throws: BlazeDBError if insertion fails
    public func insertMany(_ records: [BlazeDataRecord]) throws -> [UUID] {
        let startTime = Date()
        
        do {
            var preparedRecords: [BlazeDataRecord] = []
            preparedRecords.reserveCapacity(records.count)
            for record in records {
                let prepared = try prepareRecordForInsert(record).record
                // Durable uniqueness is checked in prepare; also reject duplicates among
                // not-yet-written siblings so insertMany matches sequential insert().
                try validateUniqueConstraintsAgainstPending(in: prepared, pending: preparedRecords)
                preparedRecords.append(prepared)
            }

            var ids: [UUID] = []
            try performSafeWrite {
                // One commit for the whole batch, so a crash leaves all of it or none.
                ids = try collection.insertBatch(preparedRecords)
                
                // Log to transaction log
                for (index, record) in preparedRecords.enumerated() where index < ids.count {
                    legacyTransactionLogNoOp("insert", payload: record.storage)
                }
                notifyBatchChanges(ids.map { DatabaseChange(type: .insert($0), collectionName: name) })
            }
            BlazeLogger.info("Inserted \(ids.count) records in optimized batch")

            for (index, record) in preparedRecords.enumerated() where index < ids.count {
                try runAfterInsertTriggers(for: record)
            }
            
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "insertMany", duration: duration, success: true, recordCount: ids.count)
            #endif
            
            return ids
        } catch {
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry for failure
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "insertMany", duration: duration, success: false, recordCount: 0, error: error)
            #endif
            throw error
        }
    }
    
    /// Update multiple records matching a predicate
    /// - Parameters:
    ///   - predicate: Records matching this closure are updated
    ///   - fields: Field values to set on matched records
    /// - Returns: Number of records updated
    public func updateMany(where predicate: @escaping (BlazeDataRecord) -> Bool, set fields: [String: BlazeDocumentField]) throws -> Int {
        var updateCount = 0
        try performSafeWrite {
            // Snapshot IDs under the collection queue. Do not iterate live
            // `indexMap.keys` while update mutates the dictionary (#278).
            let allIDs: [UUID] = collection.queue.sync {
                Array(collection.indexMap.keys)
            }
            for id in allIDs {
                let record: BlazeDataRecord
                do {
                    guard let r = try collection.fetch(id: id) else { continue }
                    record = r
                } catch {
                    BlazeLogger.warn("updateMany: could not fetch \(id): \(error.localizedDescription)")
                    continue
                }

                // Predicates are caller-provided code and must never receive records
                // that the active context is not allowed to read.
                if shouldEnforceRLS && !rls.isAllowed(operation: .select, record: record) {
                    continue
                }
                
                // Check if record matches predicate
                guard predicate(record) else { continue }
                try enforceRLS(.update, record: record)
                
                // Update matching record
                var updated = record
                for (key, value) in fields {
                    updated.storage[key] = value
                }
                updated.storage["updatedAt"] = .date(Date())
                // WITH CHECK: resulting row must also pass UPDATE policy (#335)
                try enforceRLS(.update, record: updated)
                try collection.update(id: id, with: updated)
                notifyUpdate(id: id)
                updateCount += 1
            }
        }
        BlazeLogger.info("Updated \(updateCount) records in batch")
        return updateCount
    }
    
    /// Delete multiple records by IDs (optimized batch delete)
    ///
    /// Much faster than calling delete() in a loop because it:
    /// - Batches all page deletions in a single sync block
    /// - Saves metadata only once at the end
    /// - Syncs to disk only once at the end
    ///
    /// Ids that are not in the database are skipped, and a repeated id counts once.
    ///
    /// - Parameter ids: Array of UUIDs to delete
    /// - Returns: Number of records actually deleted
    ///
    /// ## Example
    /// ```swift
    /// let idsToDelete = [id1, id2, id3]
    /// let deleted = try db.deleteMany(ids: idsToDelete)
    /// print("Deleted \(deleted) records")
    /// ```
    public func deleteMany(ids: [UUID]) throws -> Int {
        let startTime = Date()
        
        do {
            var allowedIDs = ids
            if shouldEnforceRLS {
                allowedIDs = []
                for id in ids {
                    guard let record = try collection.fetch(id: id) else { continue }
                    try enforceRLS(.delete, record: record)
                    allowedIDs.append(id)
                }
            }
            var deletedCount = 0
            try performSafeWrite {
                let deletedIDs = try collection.deleteBatchReturningIDs(allowedIDs)
                deletedCount = deletedIDs.count
                
                // Log to transaction log
                for id in deletedIDs {
                    legacyTransactionLogNoOp("delete", payload: ["id": .uuid(id)])
                }
                notifyBatchChanges(deletedIDs.map { DatabaseChange(type: .delete($0), collectionName: name) })
            }
            
            BlazeLogger.info("Deleted \(deletedCount) records in optimized batch")
            
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "deleteMany", duration: duration, success: true, recordCount: deletedCount)
            #endif
            
            return deletedCount
        } catch {
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry for failure
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "deleteMany", duration: duration, success: false, recordCount: 0, error: error)
            #endif
            throw error
        }
    }
    
    /// Delete multiple records matching a predicate
    /// - Parameter predicate: Records matching this closure are deleted
    /// - Returns: Number of records deleted
    public func deleteMany(where predicate: @escaping (BlazeDataRecord) -> Bool) throws -> Int {
        var deleteCount = 0
        try performSafeWrite {
            // Snapshot IDs under the collection queue. Do not iterate live
            // `indexMap.keys` while delete mutates the dictionary (#278).
            let allIDs: [UUID] = collection.queue.sync {
                Array(collection.indexMap.keys)
            }
            // Decide on every record before the first delete, so a refused one leaves all of them.
            var matching: [UUID] = []
            for id in allIDs {
                let record: BlazeDataRecord
                do {
                    guard let r = try collection.fetch(id: id) else { continue }
                    record = r
                } catch {
                    BlazeLogger.warn("deleteMany(where): could not fetch \(id): \(error.localizedDescription)")
                    continue
                }

                // Predicates are caller-provided code and must never receive records
                // that the active context is not allowed to read.
                if shouldEnforceRLS && !rls.isAllowed(operation: .select, record: record) {
                    continue
                }
                
                // Check if record matches predicate
                guard predicate(record) else { continue }
                try enforceRLS(.delete, record: record)
                matching.append(id)
            }
            for id in matching {
                try collection.delete(id: id)
                notifyDelete(id: id)
                deleteCount += 1
            }
        }
        BlazeLogger.info("Deleted \(deleteCount) records in batch")
        return deleteCount
    }
    
    /// Insert or update a record (upsert)
    /// - Parameters:
    ///   - id: UUID of the record
    ///   - data: Record data
    /// - Returns: True if inserted, false if updated
    @discardableResult
    public func upsert(id: UUID, data: BlazeDataRecord) throws -> Bool {
        do {
            _ = try fetch(id: id)
            // Record exists - update it
            try update(id: id, with: data)
            BlazeLogger.debug("Upsert: Updated existing record \(id)")
            return false
        } catch BlazeDBError.recordNotFound {
            // Record doesn't exist - try insert
            do {
                try insert(data, id: id)
                BlazeLogger.debug("Upsert: Inserted new record \(id)")
                return true
            } catch BlazeDBError.recordExists {
                // TOCTOU race: another thread inserted between our fetch and insert.
                // Retry as update.
                try update(id: id, with: data)
                BlazeLogger.debug("Upsert: Updated record \(id) after insert race")
                return false
            }
        }
    }

    /// Fetches a single record by its UUID.
    ///
    /// - Parameter id: The UUID of the record to fetch
    /// - Returns: The record if found, or `nil` if not found
    /// - Throws: BlazeDBError if the fetch operation fails
    ///
    /// ## Example
    /// ```swift
    /// if let record = try db.fetch(id: someUUID) {
    ///     print("Found: \(record)")
    /// }
    /// ```
    public func fetch(id: UUID) throws -> BlazeDataRecord? {
        try ensureNotClosed()
        let startTime = Date()

        do {
            let record = try readCollection { try $0.fetch(id: id) }

            // Filter out soft-deleted records
            if let record = record,
               let isDeleted = record.storage["isDeleted"]?.boolValue, isDeleted {
                #if !BLAZEDB_LINUX_CORE
                let duration = Date().timeIntervalSince(startTime) * 1000
                telemetry.record(operation: "fetch", duration: duration, success: true, recordCount: 0)
                #endif
                return nil
            }

            if let record = record, shouldEnforceRLS {
                guard rls.isAllowed(operation: .select, record: record) else {
                    #if !BLAZEDB_LINUX_CORE
                    let duration = Date().timeIntervalSince(startTime) * 1000
                    telemetry.record(operation: "fetch", duration: duration, success: true, recordCount: 0)
                    #endif
                    return nil
                }
            }

            #if !BLAZEDB_LINUX_CORE
            // Track telemetry
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "fetch", duration: duration, success: true, recordCount: record == nil ? 0 : 1)
            #endif

            return record
        } catch {
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry for failure
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "fetch", duration: duration, success: false, recordCount: 0, error: error)
            #endif
            throw error
        }
    }

    /// Fetches all records in the database.
    ///
    /// - Returns: Array of all records
    /// - Throws: BlazeDBError if the fetch fails
    ///
    /// - Warning: For large databases, consider using pagination with `fetchPage(offset:limit:)` instead.
    ///
    /// ## Example
    /// ```swift
    /// let allRecords = try db.fetchAll()
    /// print("Total records: \(allRecords.count)")
    /// ```
    public func fetchAll() throws -> [BlazeDataRecord] {
        try ensureNotClosed()
        let startTime = Date()

        do {
            let visibleRecords = visible(try readCollection { try $0.fetchAll() })

            #if !BLAZEDB_LINUX_CORE
            // Track telemetry
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "fetchAll", duration: duration, success: true, recordCount: visibleRecords.count)
            #endif

            return visibleRecords
        } catch {
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry for failure
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "fetchAll", duration: duration, success: false, recordCount: 0, error: error)
            #endif
            throw error
        }
    }
    
    /// Reads every record, and says which ones could not be read and why.
    ///
    /// `fetchAll()` returns the readable records and logs the rest. Use this when a missing record
    /// matters:
    /// ```swift
    /// let report = try db.readAll()
    /// show(report.records)
    /// for lost in report.unreadable { print(lost.id, lost.reason) }
    ///
    /// // All records or an error
    /// let all = try db.readAll().requireComplete()
    /// ```
    /// Nothing is repaired or removed. With row-level security on, `unreadable` can list records
    /// the current user may not see, because their contents are needed to decide that.
    public func readAll() throws -> RecordReadReport {
        try ensureNotClosed()
        var report = try readCollection { try $0.readAll() }
        report.records = visible(report.records)
        return report
    }

    /// Without soft-deleted records and those the RLS select policy hides.
    private func visible(_ records: [BlazeDataRecord]) -> [BlazeDataRecord] {
        let kept = records.filter { $0.storage["isDeleted"]?.boolValue != true }
        return shouldEnforceRLS ? rls.filterRecords(operation: .select, records: kept) : kept
    }

    /// Get distinct values for a field
    /// - Parameter field: Field name to get unique values for
    /// - Returns: Array of unique field values
    public func distinct(field: String) throws -> [BlazeDocumentField] {
        try ensureNotClosed()
        let records = try fetchAll()
        let values = records.compactMap { $0.storage[field] }
        let uniqueValues = Array(Set(values))
        BlazeLogger.info("Found \(uniqueValues.count) distinct values for field '\(field)' from \(records.count) records")
        return uniqueValues
    }
    
    // MARK: - Pagination
    
    /// Fetch a page of records
    /// - Parameters:
    ///   - offset: Number of records to skip
    ///   - limit: Maximum number of records to return
    /// - Returns: Array of records for the requested page
    public func fetchPage(offset: Int, limit: Int) throws -> [BlazeDataRecord] {
        try ensureNotClosed()
        if offset < 0 || limit < 0 {
            throw BlazeDBError.invalidInput(reason: "fetchPage requires non-negative offset and limit")
        }
        guard limit > 0 else { return [] }

        let sortedRecords = try fetchAll().sorted {
            let lhsID = $0.storage["id"]?.uuidValue?.uuidString ?? ""
            let rhsID = $1.storage["id"]?.uuidValue?.uuidString ?? ""
            return lhsID < rhsID
        }

        guard offset < sortedRecords.count else { return [] }
        return Array(sortedRecords.dropFirst(offset).prefix(limit))
    }
    
    /// Get total count of records without loading them all
    /// - Returns: Total number of records
    public func count() throws -> Int {
        try ensureNotClosed()
        return try fetchAll().count
    }
    
    /// Fetch multiple records by their IDs
    /// - Parameter ids: Array of UUIDs to fetch
    /// - Returns: Dictionary mapping UUID to record
    public func fetchBatch(ids: [UUID]) throws -> [UUID: BlazeDataRecord] {
        try ensureNotClosed()
        var out: [UUID: BlazeDataRecord] = [:]
        for id in ids {
            if let record = try fetch(id: id) {
                out[id] = record
            }
        }
        return out
    }

    /// Updates an existing record by its UUID.
    ///
    /// The entire record is replaced with the new data. An `updatedAt` timestamp is added automatically.
    ///
    /// - Parameters:
    ///   - id: The UUID of the record to update
    ///   - data: The new record data (replaces the entire record)
    /// - Throws: BlazeDBError.recordNotFound if the record doesn't exist
    ///
    /// ## Example
    /// ```swift
    /// var record = try db.fetch(id: someUUID)!
    /// record.storage["status"] = .string("completed")
    /// try db.update(id: someUUID, with: record)
    /// ```
    public func update(id: UUID, with data: BlazeDataRecord) throws {
        try ensureNotClosed()
        // Get existing record for triggers
        guard let existingRecord = try readCollection({ try $0.fetch(id: id) }) else {
            throw BlazeDBError.recordNotFound(id: id)
        }

        try enforceRLS(.update, record: existingRecord)
        
        // Execute BEFORE UPDATE triggers
        var modifiedRecord: BlazeDataRecord? = data
        try triggerManager.executeTriggers(for: .beforeUpdate, record: existingRecord, modifiedRecord: &modifiedRecord)
        // Execute enhanced triggers
        try executeEnhancedTriggers(for: .beforeUpdate, record: existingRecord, modifiedRecord: &modifiedRecord, collection: collection, collectionName: name)
        let recordToUpdate = modifiedRecord ?? data
        
        // WITH CHECK: resulting row must also pass UPDATE policy (#335)
        try enforceRLS(.update, record: recordToUpdate)
        
        // Validate foreign keys
        try validateForeignKeys(for: recordToUpdate, operation: "update")
        
        // Validate check constraints
        try validateCheckConstraints(in: recordToUpdate)
        
        // Validate unique constraints (exclude current record)
        try validateUniqueConstraints(in: recordToUpdate, excludeId: id)
        let startTime = Date()
        
        do {
            if getenv("BLAZEDB_CRASH_BEFORE_UPDATE") != nil {
                BlazeLogger.warn("💥 Simulating crash before update (BLAZEDB_CRASH_BEFORE_UPDATE set)")
                throw NSError(domain: "BlazeDBCrashSimulation", code: 999, userInfo: [
                    NSLocalizedDescriptionKey: "Simulated crash before update"
                ])
            }
            
            // Validate against schema (if defined)
            try validateAgainstSchema(recordToUpdate)
            
            try performSafeWrite {
                try collection.update(id: id, with: recordToUpdate)
                notifyUpdate(id: id)
            }
            legacyTransactionLogNoOp("update", payload: recordToUpdate.storage)
            
            // Execute AFTER UPDATE triggers
            try triggerManager.executeTriggers(for: .afterUpdate, record: recordToUpdate, modifiedRecord: &modifiedRecord)
            // Execute enhanced triggers - pass both old and new records
            // For afterUpdate, record is the old record, modifiedRecord is the new record
            var newRecord: BlazeDataRecord? = recordToUpdate
            try executeEnhancedTriggers(for: .afterUpdate, record: existingRecord, modifiedRecord: &newRecord, collection: collection, collectionName: name)
            
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry (if enabled)
            let updateDuration = Date().timeIntervalSince(startTime) * 1000 // Convert to ms
            telemetry.record(operation: "update", duration: updateDuration, success: true, recordCount: 1)
            #endif
        } catch {
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry for failure
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "update", duration: duration, success: false, recordCount: 0, error: error)
            #endif
            throw error
        }
    }
    
    /// Update specific fields of a record without fetching first (partial update)
    /// - Parameters:
    ///   - id: UUID of the record to update
    ///   - fields: Dictionary of fields to update
    /// - Throws: BlazeDBError if record not found
    public func updateFields(id: UUID, fields: [String: BlazeDocumentField]) throws {
        // Fetch and write under the write lock: update replaces the whole record, so a
        // concurrent updateFields between our fetch and write would lose its fields.
        // The plain lock, not performSafeWrite: update's own write already rolls back a
        // failed store write, and a missing id or a validation error (RLS, constraints,
        // schema, trigger veto) is not a failed write to roll back.
        writeLock.lock()
        defer { writeLock.unlock() }
        guard var record = try fetch(id: id) else {
            throw BlazeDBError.recordNotFound(id: id)
        }
        for (key, value) in fields {
            record.storage[key] = value
        }
        record.storage["updatedAt"] = .date(Date())
        try update(id: id, with: record)
        BlazeLogger.debug("Partial update: Updated \(fields.count) fields for record \(id)")
    }

    /// Permanently deletes a record by its UUID.
    ///
    /// This is a hard delete - the record is removed from disk immediately.
    /// For recoverable deletion, use `softDelete(id:)` instead.
    ///
    /// - Parameter id: The UUID of the record to delete
    /// - Throws: BlazeDBError if deletion fails
    ///
    /// ## Example
    /// ```swift
    /// try db.delete(id: recordToRemove)
    /// ```
    public func delete(id: UUID) throws {
        try ensureNotClosed()
        let startTime = Date()
        
        do {
            // Get existing record for triggers and foreign keys
            // Delete is idempotent: if record doesn't exist, return silently
            guard let existingRecord = try readCollection({ try $0.fetch(id: id) }) else {
                // Record doesn't exist - delete is idempotent, so just return
                #if !BLAZEDB_LINUX_CORE
                let duration = Date().timeIntervalSince(startTime) * 1000
                telemetry.record(operation: "delete", duration: duration, success: true, recordCount: 0)
                #endif
                return
            }

            try enforceRLS(.delete, record: existingRecord)
            
            // Execute BEFORE DELETE triggers
            var modifiedRecord: BlazeDataRecord? = existingRecord
            try triggerManager.executeTriggers(for: .beforeDelete, record: existingRecord, modifiedRecord: &modifiedRecord)
            // Execute enhanced triggers
            try executeEnhancedTriggers(for: .beforeDelete, record: existingRecord, modifiedRecord: &modifiedRecord, collection: collection, collectionName: name)
            
            // Handle foreign key constraints (CASCADE, SET NULL, RESTRICT)
            // Note: foreignKeyManager is private, use ForeignKeys.validateForeignKeys instead
            try validateForeignKeys(for: existingRecord, operation: "delete")
            
            // OPTIMIZATION: Pass record to avoid double-fetch in collection.delete()
            try performSafeWrite { 
                // Pass the record to avoid re-fetching in _deleteNoSync
                try collection.delete(id: id, record: existingRecord)
                notifyDelete(id: id)
            }
            legacyTransactionLogNoOp("delete", payload: ["id": .string(id.uuidString)])
            
            // Execute AFTER DELETE triggers
            try triggerManager.executeTriggers(for: .afterDelete, record: existingRecord, modifiedRecord: &modifiedRecord)
            // Execute enhanced triggers
            try executeEnhancedTriggers(for: .afterDelete, record: existingRecord, modifiedRecord: &modifiedRecord, collection: collection, collectionName: name)
            
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "delete", duration: duration, success: true, recordCount: 1)
            #endif
        } catch {
            #if !BLAZEDB_LINUX_CORE
            // Track telemetry for failure
            let duration = Date().timeIntervalSince(startTime) * 1000
            telemetry.record(operation: "delete", duration: duration, success: false, recordCount: 0, error: error)
            #endif
            throw error
        }
    }

    /// Marks a record as deleted without removing it from disk.
    ///
    /// Sets the `isDeleted` field to `true`. The record remains in the database
    /// until `purge()` is called. This allows for recovery if needed.
    ///
    /// - Parameter id: The UUID of the record to soft-delete
    /// - Throws: BlazeDBError if the operation fails
    ///
    /// ## Example
    /// ```swift
    /// try db.softDelete(id: someUUID)
    /// // Can still fetch the record, but isDeleted = true
    /// // Call purge() to permanently remove all soft-deleted records
    /// ```
    public func softDelete(id: UUID) throws {
        try ensureNotClosed()
        guard let existingRecord = try readCollection({ try $0.fetch(id: id) }) else {
            throw BlazeDBError.recordNotFound(id: id)
        }
        try enforceRLS(.delete, record: existingRecord)
        try performSafeWrite {
            guard var record = try collection.fetch(id: id) else {
                throw BlazeDBError.recordNotFound(id: id)
            }
            record.storage["isDeleted"] = .bool(true)
            try collection.update(id: id, with: record)
            notifyUpdate(id: id)
        }
    }

    /// Permanently removes all soft-deleted records from disk.
    ///
    /// This goes through all records marked with `isDeleted = true` and
    /// permanently deletes them. This operation cannot be undone.
    ///
    /// - Throws: BlazeDBError if purge fails
    ///
    /// ## Example
    /// ```swift
    /// try db.softDelete(id: uuid1)
    /// try db.softDelete(id: uuid2)
    /// try db.purge()  // Both records now permanently deleted
    /// ```
    public func purge() throws {
        try ensureNotClosed()
        try performSafeWrite {
            guard shouldEnforceRLS else {
                try collection.purge(ids: nil) { notifyDelete(id: $0) }
                return
            }

            // Authorize the complete purge set before deleting anything. The
            // collection then purges only those IDs, so concurrent additions
            // cannot enter the operation after authorization.
            let candidates = try collection.softDeletedRecords()
            for candidate in candidates {
                try enforceRLS(.delete, record: candidate.record)
            }
            try collection.purge(ids: Set(candidates.map(\.id))) { notifyDelete(id: $0) }
        }
    }

    public func rawDump() throws -> [Int: Data] {
        try collection.rawDump()
    }
    
    // MARK: - Manual Flush
    
    /// Manually flush pending metadata changes to disk
    /// Useful when you need to ensure data is persisted before critical operations
    public func persist() throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureNotClosed()
        try collection.persist()
        
        // ✅ FIX: Delete transaction log after successful persist
        // This prevents replaying already-persisted operations on next open
        let logURL = transactionLogURL
        BlazeAuthoritativeFileOps.removeItemIfExists(at: logURL, context: "persist(legacy NDJSON txn log after successful persist)")
    }
    
    /// Alias for persist() - flushes pending metadata to disk
    @available(*, deprecated, message: "Use persist() instead. persist() syncs data to disk and finalizes the transaction log. flush() did the same sync but left the transaction log in place, which is rarely the intended behavior.")
    public func flush() throws {
        try persist()
    }
    
    // MARK: - JOIN Operations
    
    /// Join this database with another database
    /// - Parameters:
    ///   - other: The other database to join with
    ///   - foreignKey: Field name in this database that references the other database
    ///   - primaryKey: Field name in the other database to match against (default: "id")
    ///   - type: Type of join operation (default: .inner)
    /// - Returns: Array of joined records
    /// - Note: Reads both databases in full for every join type
    ///
    /// Example:
    /// ```swift
    /// // Join bugs with users (bugs.author_id = users.id)
    /// let bugsWithAuthors = try bugsDB.join(
    ///     with: usersDB,
    ///     on: "author_id",
    ///     equals: "id",
    ///     type: .left
    /// )
    ///
    /// for joined in bugsWithAuthors {
    ///     let bugTitle = joined.left["title"]?.stringValue
    ///     let authorName = joined.right?["name"]?.stringValue ?? "Unknown"
    ///     print("\(bugTitle) by \(authorName)")
    /// }
    /// ```
    public func join(
        with other: BlazeDBClient,
        on foreignKey: String,
        equals primaryKey: String = "id",
        type: JoinType = .inner
    ) throws -> [JoinedRecord] {
        try ensureNotClosed()
        try other.ensureNotClosed()

        let leftRecords = try fetchAll()
        let rightRecords = try other.fetchAll()
        return Self.joinRecords(left: leftRecords, right: rightRecords, on: foreignKey, equals: primaryKey, type: type)
    }

    /// Matches `leftRecords` to `rightRecords` for `join(with:on:equals:type:)`; a `QueryBuilder` join
    /// runs it too when executed, so both APIs match rows the same way.
    internal static func joinRecords(
        left leftRecords: [BlazeDataRecord],
        right rightRecords: [BlazeDataRecord],
        on foreignKey: String,
        equals primaryKey: String,
        type: JoinType
    ) -> [JoinedRecord] {
        var rightIndexByField: [BlazeDocumentField: [BlazeDataRecord]] = [:]
        var rightIndexByUUID: [UUID: [BlazeDataRecord]] = [:]
        for right in rightRecords {
            guard let key = right.storage[primaryKey] else { continue }
            rightIndexByField[key, default: []].append(right)
            if let uuid = key.uuidValue {
                rightIndexByUUID[uuid, default: []].append(right)
            }
        }

        var joined: [JoinedRecord] = []
        var matchedRightIDs = Set<UUID>()

        for left in leftRecords {
            guard let key = left.storage[foreignKey] else {
                if type == .left || type == .full {
                    joined.append(JoinedRecord(left: left, right: nil))
                }
                continue
            }

            let matches: [BlazeDataRecord] = {
                if let uuid = key.uuidValue, let byUUID = rightIndexByUUID[uuid], !byUUID.isEmpty {
                    return byUUID
                }
                if let byField = rightIndexByField[key], !byField.isEmpty {
                    return byField
                }
                return []
            }()

            guard !matches.isEmpty else {
                if type == .left || type == .full {
                    joined.append(JoinedRecord(left: left, right: nil))
                }
                continue
            }

            for right in matches {
                joined.append(JoinedRecord(left: left, right: right))
                if let rid = right.storage["id"]?.uuidValue {
                    matchedRightIDs.insert(rid)
                }
            }
        }

        if type == .right || type == .full {
            let emptyLeft = BlazeDataRecord([:])
            for right in rightRecords {
                if let rid = right.storage["id"]?.uuidValue, matchedRightIDs.contains(rid) {
                    continue
                }
                joined.append(JoinedRecord(left: emptyLeft, right: right))
            }
        }

        return joined
    }
    
    // MARK: - Query Builder
    
    /// Create a query builder for chainable queries
    /// - Returns: QueryBuilder instance
    ///
    /// Example:
    /// ```swift
    /// let results = try db.query()
    ///     .where("status", equals: .string("open"))
    ///     .where("priority", greaterThan: .int(2))
    ///     .orderBy("created_at", descending: true)
    ///     .limit(10)
    ///     .execute()
    /// ```
    public func query() -> QueryBuilder {
        // Note: QueryBuilder operations will fail when executed if database is closed
        // We don't check here to allow query builder construction
        let builder: QueryBuilder = collection.query()
        if shouldEnforceRLS {
            let rls = self.rls
            builder.cachePartitionProvider = { [weak rls] in
                rls?.queryCachePartition() ?? "rls-deallocated"
            }
            _ = builder.where { [rls] record in
                rls.isAllowed(operation: .select, record: record)
            }
        }
        return builder
    }

    // MARK: - Sync Index Management

    /// Create a secondary index on a field for faster queries.
    ///
    /// ```swift
    /// try db.createIndex(on: "status")
    /// ```
    public func createIndex(on field: String) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureNotClosed()
        try collection.createIndex(on: field)
    }

    /// Create a compound secondary index on multiple fields.
    ///
    /// ```swift
    /// try db.createIndex(on: ["status", "priority"])
    /// ```
    public func createIndex(on fields: [String]) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureNotClosed()
        try collection.createIndex(on: fields)
    }

    // MARK: - MetaStore

    #if !BLAZEDB_LINUX_CORE
    internal var metaStore: any MetaStore { collection }
    #endif

    // MARK: - Safe Write / Rollback

    /// Execute a write-critical section under the client write gate.
    ///
    /// Contract:
    /// - `block` MUST remain synchronous.
    /// - Do not introduce `await` or async hop semantics while the lock is held.
    ///
    /// Why:
    /// `NSRecursiveLock` recursion is thread-based, not task-based. If this critical
    /// section ever awaited and resumed on a different thread, recursion assumptions
    /// would no longer hold.
    ///
    /// Note:
    /// The non-async, non-escaping closure type gives compile-time protection against
    /// direct `await` usage inside this critical section.
    internal func performSafeWrite(_ block: () throws -> Void) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureNotClosed()

        safeWriteDepth += 1
        if safeWriteDepth == 1 { uncommittedRows.begin() }
        // Last, after the invalidation, so an observer cannot get a cached result from before the write. A trigger
        // of a nested write can have begun or ended a transaction, so ask again whether one is open.
        defer {
            safeWriteDepth -= 1
            if safeWriteDepth == 0 { uncommittedRows.end() }
            if transactionIndexMapSnapshot == nil { settlePendingChanges() }
            publishSettledChanges()
        }

        // When an explicit transaction is active, rollback is handled by
        // the transaction snapshot. Skip per-write overhead.
        if transactionIndexMapSnapshot != nil {
            // Also when the block throws, because what it wrote before that stays in the transaction.
            defer {
                QueryCache.shared.notifyWrite()
                #if !BLAZEDB_LINUX_CORE
                collection.invalidateQueryCacheSync()
                #endif
            }
            try block()
            return
        }

        // What was settled before this write, by the earlier writes of an enclosing batch, stays when it fails.
        let settledBefore = settledChanges.count

        // Snapshot indexMap on the collection queue so rollback does not race with fetch().
        let indexMapBackup = collection.queue.sync(flags: .barrier) {
            collection.indexMap
        }

        do {
            try block()
            // Invalidate query cache after successful write
            QueryCache.shared.notifyWrite()
            #if !BLAZEDB_LINUX_CORE
            collection.invalidateQueryCacheSync()
            #endif
        } catch {
            BlazeLogger.error("Rolling back write due to error: \(error)")
            let (tookRecordsBack, stored) = collection.queue.sync(flags: .barrier) { () -> (Bool, [UUID: [Int]]) in
                let tookRecordsBack = collection.undoFailedWrite(backTo: indexMapBackup)
                collection.store.pageCache.clear()
                collection.recordCache.clear()
                return (tookRecordsBack, collection.indexMap)
            }
            QueryCache.shared.clearAll()
            #if !BLAZEDB_LINUX_CORE
            collection.invalidateQueryCacheSync()
            #endif

            // Drop this write's changes of the records it had added. Known limit: if a trigger left a transaction
            // open, rolling that back later brings the records added before it back, without a change.
            let stays = { (change: DatabaseChange) -> Bool in
                guard let id = change.recordID else { return true }
                return indexMapBackup[id] != nil || stored[id] != nil
            }
            settledChanges.replaceSubrange(settledBefore..., with: settledChanges[settledBefore...].filter(stays))
            pendingChanges = pendingChanges.filter(stays)
            if tookRecordsBack {
                ChangeNotificationManager.shared.notifyRollback(of: self)
                if transactionIndexMapSnapshot != nil { rollbackRestoresTakenBackRecords = true }
            }
            throw error
        }
    }

    internal func reloadFromDisk() throws {
        BlazeLogger.info("Reloading database from disk after rollback...")
        let mvccEnabled = collection.mvccEnabled
        // Readers can use the collection as soon as it is assigned, so its versions come first.
        func use(_ reloaded: DynamicCollection) throws {
            reloaded.mvccEnabled = mvccEnabled
            reloaded.resyncMVCCWithCatalog()
            try reloaded.takeOverMemoryOnlyIndexes(of: collection)
            collection = reloaded
        }

        // Reopen the PageStore from the restored file
        // The restored files are complete, so the catalog needs nothing from the WAL.
        let store = try PageStore(fileURL: fileURL, key: encryptionKey, catalogOwnsWAL: false)

        // Load the layout from the meta file. Only an empty data file may go without one.
        do {
            if FileManager.default.fileExists(atPath: metaURL.path) {
                // Use loadSecure to handle HMAC-signed metadata files
                BlazeLogger.debug("Attempting to load layout from meta file: \(metaURL.path)")
                let layout = try StorageLayout.loadSecure(
                    from: metaURL,
                    signingKey: encryptionKey,
                    password: password,
                    salt: kdfSalt
                )
                BlazeLogger.debug("Successfully loaded layout: \(layout.indexMap.count) records in indexMap")
                try use(DynamicCollection(
                    store: store,
                    layout: layout,
                    metaURL: metaURL,
                    project: project,
                    encryptionKey: encryptionKey,
                    password: password,
                    kdfSalt: kdfSalt
                ))
                BlazeLogger.info("✅ Successfully reloaded collection from disk")
                return
            } else {
                guard try store.fileSize() == 0 else {
                    throw StorageLayout.missingCatalogError(metaURL: metaURL)
                }
            }
        } catch let loadError {
            BlazeLogger.warn("Failed to load layout from meta: \(loadError)")
            throw loadError
        }

        // Empty data file: start with an empty layout and persist it
        let rebuilt = try StorageLayout.rebuild(from: store)
        do {
            // Persist the rebuilt layout so future opens are fast (use saveSecure for consistency)
            try rebuilt.saveSecure(to: metaURL, signingKey: encryptionKey)
        } catch {
            // If saving fails, continue with in-memory layout
            BlazeLogger.warn("Failed to save rebuilt layout to meta: \(error)")
        }
        try use(DynamicCollection(
            store: store,
            layout: rebuilt,
            metaURL: metaURL,
            project: project,
            encryptionKey: encryptionKey,
            password: password,
            kdfSalt: kdfSalt
        ))
    }

    // MARK: - Transaction API

    /// Begins an ACID transaction.
    ///
    /// Creates a snapshot of the current database state. All subsequent operations
    /// are logged until `commitTransaction()` or `rollbackTransaction()` is called.
    ///
    /// - Throws: BlazeDBError.transactionFailed if a transaction is already in progress
    ///
    /// ## Example
    /// ```swift
    /// try db.beginTransaction()
    /// try db.insert(record1)
    /// try db.insert(record2)
    /// try db.commitTransaction()  // Both inserts succeed together
    /// ```
    ///
    /// ## Important
    /// - Only one transaction can be active at a time
    /// - Always call commit or rollback to clean up transaction state
    /// - Transactions provide ACID guarantees and crash-safe rollback semantics.
    public func beginTransaction() throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureNotClosed()

        guard transactionIndexMapSnapshot == nil else {
            throw BlazeDBError.transactionFailed("Transaction already in progress")
        }
        // A rollback that could not finish leaves its durable backup behind. Starting a new
        // transaction would overwrite that backup with the half-restored file, so fail closed:
        // reopening the database restores the pre-transaction state from the backup.
        // What a finished one left behind is not needed any more.
        if FileManager.default.fileExists(atPath: transactionStateURL.path),
           try Self.durableTransactionState(at: transactionStateURL)?.phase != Self.finishedPhase {
            throw BlazeDBError.transactionFailed(
                "A previous transaction rollback did not complete; reopen the database to restore its pre-transaction backup"
            )
        }

        // Persist all in-memory changes before snapshotting
        try persist()
        try collection.store.synchronize()
        try collection.store.checkpoint()

        // Snapshot collection state under its barrier so the rollback baseline cannot
        // race concurrent reads or collection mutations.
        let snapshot = try collection.queue.sync(flags: .barrier) {
            let indexMap = collection.indexMap
            // Rollback leaves the pages of a record it has no copy of as they are.
            var baselineRecords: [UUID: BlazeDataRecord] = [:]
            for record in try collection._fetchAllNoSync() {
                if let id = record.storage["id"]?.uuidValue { baselineRecords[id] = record }
            }
            return (indexMap, collection.secondaryIndexes, baselineRecords,
                    collection.cachedDeletedPages, collection.nextPageIndex, collection.catalogSettings)
        }

        // Create crash-safe backup and mark transaction as open. Nothing after this may throw: the
        // next open restores the backup, and with it drops every write made in between.
        try createDurableTransactionBackups()
        try writeDurableTransactionState(phase: Self.openPhase)

        transactionIndexMapSnapshot = snapshot.0
        uncommittedRows.begin()
        // A write that is still running can begin a transaction, for example in the closure of
        // `updateMany(where:)`. What it changed before is not taken back by a rollback.
        settlePendingChanges()
        transactionSecondaryIndexesSnapshot = snapshot.1
        transactionRecordSnapshot = snapshot.2
        transactionFreePagesSnapshot = snapshot.3
        transactionNextPageIndexSnapshot = snapshot.4
        transactionSettingsSnapshot = snapshot.5
        transactionRangeIndexFieldsSnapshot = collection.btreeIndexManager.indexNames

        metrics.incrementTransactionsStarted()
        BlazeLogger.debug("Transaction started (indexMap snapshot: \(snapshot.0.count) records)")
    }

    /// Commits the current transaction, making all changes permanent.
    ///
    /// All operations performed since `beginTransaction()` are permanently written to disk.
    /// If any operation failed, the entire transaction can still be rolled back.
    /// Observers are told of the transaction's changes only after it was committed.
    ///
    /// - Throws: BlazeDBError.transactionFailed if no transaction is active or commit fails
    ///
    /// ## Example
    /// ```swift
    /// try db.beginTransaction()
    /// try db.insert(record1)
    /// try db.update(id: id2, with: record2)
    /// try db.commitTransaction()  // Both operations persisted atomically
    /// ```
    public func commitTransaction() throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureNotClosed()

        guard transactionIndexMapSnapshot != nil else {
            throw BlazeDBError.transactionFailed("No transaction in progress")
        }

        do {
            // Enter committing phase before durable write; any crash during commit rolls back.
            try writeDurableTransactionState(phase: "committing")

            // Persist committed state to disk and checkpoint WAL.
            try persist()
            try collection.store.synchronize()
            try collection.store.checkpoint()
        } catch {
            throw commitFailure(error)
        }

        // Nothing is reported as saved before this: until then, the next open after a crash would undo the commit.
        do {
            try clearDurableTransactionArtifacts()
        } catch {
            // The transaction goes on, so a crash has to undo all of it again.
            do {
                try writeDurableTransactionState(phase: Self.openPhase)
            } catch {
                // Now the next open decides.
                requireReopen()
                throw BlazeDBError.transactionFailed("It is not known whether the commit is saved. Close and reopen the database to find out", underlyingError: error)
            }
            throw commitFailure(error)
        }
        settlePendingChanges()
        publishSettledChanges()

        // Discard snapshot — changes are now permanent
        clearInMemoryTransactionState()

        metrics.incrementTransactionsCommitted()
        BlazeLogger.info("Transaction committed successfully")
    }

    /// Rolls back the current transaction, discarding all changes.
    ///
    /// Restores the database to the state it was in when `beginTransaction()` was called.
    /// All operations performed during the transaction are undone, and observers are not told of them.
    /// Live queries on this client that can show undone rows refresh.
    ///
    /// - Throws: BlazeDBError.transactionFailed if no transaction is active or rollback fails
    ///
    /// ## Example
    /// ```swift
    /// try db.beginTransaction()
    /// try db.insert(record1)
    /// if someCondition {
    ///     try db.rollbackTransaction()  // Insert is undone
    /// } else {
    ///     try db.commitTransaction()
    /// }
    /// ```
    public func rollbackTransaction() throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureNotClosed()

        guard let snapshot = transactionIndexMapSnapshot else {
            throw BlazeDBError.transactionFailed("No transaction to roll back")
        }
        let baselineRecords = transactionRecordSnapshot ?? [:]
        let freePagesSnapshot = transactionFreePagesSnapshot
        let nextPageIndexSnapshot = transactionNextPageIndexSnapshot
        // Whatever happens below, this transaction is over: never leave the client wedged
        // on "Transaction already in progress". If the restore throws, the durable backup
        // stays on disk (see beginTransaction) and reopening restores it.
        var rollbackSucceeded = false
        defer {
            if !rollbackSucceeded { requireReopen() }
            clearInMemoryTransactionState()
        }

        try collection.queue.sync(flags: .barrier) {
            let txnIndexMap = collection.indexMap
            let txnNextPageIndex = collection.nextPageIndex

            // Restore indexMap to pre-transaction state
            collection.indexMap = snapshot
            if let secondarySnapshot = transactionSecondaryIndexesSnapshot {
                collection.secondaryIndexes = secondarySnapshot
            }
            if let settings = transactionSettingsSnapshot { collection.catalogSettings = settings }

            // Restore pre-transaction payloads for every baseline record, including ones
            // deleted in the transaction (delete zeroes their pages). Records larger than
            // one page span an overflow chain, so rewrite the whole chain onto the
            // record's original pages; a plain writePage cannot hold them and threw here.
            for (id, pages) in snapshot {
                guard let pageIndex = pages.first, let baseline = baselineRecords[id] else { continue }
                let encoded = try BlazeBinaryEncoder.encodeOptimized(baseline)
                var originalChain = pages.dropFirst().makeIterator()
                collection.indexMap[id] = try collection.store.writePageWithOverflow(
                    index: pageIndex,
                    plaintext: encoded,
                    allocatePage: {
                        if let page = originalChain.next() { return page }
                        defer { collection.nextPageIndex += 1 }
                        return collection.nextPageIndex
                    }
                )
            }
            let restoredPages = Set(collection.indexMap.values.joined())

            // Zero pages that hold discarded in-transaction data (new records, new versions),
            // so neither reads nor a layout rebuild from pages can resurrect them.
            let txnPages = Set(txnIndexMap.values.joined())
                .union(nextPageIndexSnapshot..<txnNextPageIndex)
                .subtracting(restoredPages)
            for pageIndex in txnPages.sorted() {
                do {
                    try collection.store.deletePage(index: pageIndex)
                } catch {
                    // The WAL still holds this page as committed, and a crash would bring its record back. If it
                    // cannot be deleted now either, the rollback fails, and the next open restores the backup.
                    BlazeLogger.warn("rollbackTransaction: trying again to delete staged page \(pageIndex): \(error.localizedDescription)")
                    try collection.store.deletePage(index: pageIndex)
                }
            }

            // Restore the free-list. Pages freed by in-transaction deletes belong to restored
            // records again; leaving them free lets the next insert overwrite those records.
            collection.cachedDeletedPages = freePagesSnapshot.filter { !restoredPages.contains($0) }
                + (nextPageIndexSnapshot..<txnNextPageIndex).filter { !restoredPages.contains($0) }
            collection.resyncMVCCWithCatalog()

            // Clear caches so reads reflect rolled-back state
            collection.store.pageCache.clear()
            collection.recordCache.clear()
            collection.btreeIndexManager.clearAll()
            for field in transactionRangeIndexFieldsSnapshot {
                _ = collection.btreeIndexManager.getOrCreateIndex(for: field)
            }
            for (id, record) in baselineRecords {
                collection.btreeIndexManager.indexRecord(id: id, fields: record.storage)
            }
            collection.refillSearchSpatialAndVectorIndexes(from: Array(baselineRecords.values))
            #if !BLAZEDB_LINUX_CORE
            collection.clearFetchAllCache()
            #endif

            // Persist the rolled-back layout before readers can observe restored state.
            try collection.saveLayout()
            try collection.store.synchronize()
        }

        // Writes during the transaction invalidate query caches, but a subsequent
        // cached query can repopulate them with in-transaction results. Clear both
        // caches after restore so rollback cannot return discarded rows.
        QueryCache.shared.clearAll()
        #if !BLAZEDB_LINUX_CORE
        collection.invalidateQueryCacheSync()
        #endif

        try clearDurableTransactionArtifacts()
        rollbackSucceeded = true
        ChangeNotificationManager.shared.notifyRollback(of: self, toAll: rollbackRestoresTakenBackRecords)

        metrics.incrementTransactionsAborted()
        BlazeLogger.info("Transaction rolled back (indexMap restored to \(snapshot.count) records)")
    }

    private func commitFailure(_ error: Error) -> BlazeDBError {
        .transactionFailed("Commit failed, so nothing of this transaction is saved yet. Roll it back, or commit again", underlyingError: error)
    }

    private func clearInMemoryTransactionState() {
        endAllSavepoints()
        if transactionIndexMapSnapshot != nil { uncommittedRows.end() }
        transactionIndexMapSnapshot = nil
        transactionRecordSnapshot = nil
        transactionSecondaryIndexesSnapshot = nil
        transactionRangeIndexFieldsSnapshot = []
        transactionFreePagesSnapshot = []
        transactionNextPageIndexSnapshot = 0
        rollbackRestoresTakenBackRecords = false
        transactionSettingsSnapshot = nil
        pendingChanges = []
    }

    // MARK: - Migration
    // Migration logic is defined in Internal/Migration.swift as an extension
}

// MARK: - Integrity validation

extension BlazeDBClient {
    /// Performs a comprehensive integrity check on the database.
    ///
    /// Validates the database structure, checksums, and internal consistency.
    /// Returns a report with any issues found.
    ///
    /// - Returns: A ValidationReport containing any warnings or errors detected
    ///
    /// ## Example
    /// ```swift
    /// let report = db.checkDatabaseIntegrity()
    /// if report.ok {
    ///     print("Database is healthy")
    /// } else {
    ///     print("Issues found: \(report.issues)")
    /// }
    /// ```
    public func checkDatabaseIntegrity() -> ValidationReport {
        var issues: [IntegrityIssue] = []
        let layout: StorageLayout
        do {
            if FileManager.default.fileExists(atPath: metaURL.path) {
                layout = try StorageLayout.loadSecure(
                    from: metaURL,
                    signingKey: encryptionKey,
                    password: password,
                    salt: kdfSalt
                )
            } else {
                issues.append(.init(severity: .warning, message: "Metadata file is missing; layout validation skipped"))
                return ValidationReport(ok: true, issues: issues)
            }
        } catch {
            issues.append(.init(severity: .error, message: "Failed to load layout: \(error)"))
            return ValidationReport(ok: false, issues: issues)
        }
        if layout.version < 1 {
            issues.append(.init(severity: .error, message: "Unsupported layout version: \(layout.version)"))
        }
        if layout.nextPageIndex < 0 {
            issues.append(.init(severity: .error, message: "Invalid nextPageIndex: \(layout.nextPageIndex)"))
        }
        if layout.encodingFormat.isEmpty {
            issues.append(.init(severity: .warning, message: "Layout encoding format is empty"))
        }
        for field in layout.fields where !field.isValidType() {
            issues.append(.init(severity: .warning, message: "Invalid field type: \(field.typeName)"))
        }
        for (id, pages) in layout.indexMap where pages.isEmpty {
            issues.append(.init(severity: .warning, message: "Record \(id.uuidString) has no page mapping"))
        }
        return ValidationReport(ok: !issues.contains { $0.severity == .error }, issues: issues)
    }

    public func validateDatabaseIntegrity(strict: Bool = false) throws -> ValidationReport {
        let report = checkDatabaseIntegrity()
        if strict, !report.ok { throw BlazeCorruptionError.corrupt }
        return report
    }
}

// MARK: - Security Audit

extension BlazeDBClient {
    /// Perform security audit and get recommendations
    /// Returns a comprehensive security audit report with findings and recommendations
    ///
    /// ## Example
    /// ```swift
    /// let report = db.performSecurityAudit()
    /// if !report.isSecure {
    ///     print("⚠️ Security issues found:")
    ///     for finding in report.findings {
    ///         print("  \(finding.severity.rawValue): \(finding.title)")
    ///         print("    → \(finding.recommendation)")
    ///     }
    /// }
    /// ```
    public func performSecurityAudit() -> SecurityAuditReport {
        // RBAC is not currently tracked as a first-class runtime capability.
        let hasRBAC = false
        // RLS should reflect policy configuration, not transient request context.
        let hasRLS = rls.isEnabled() && !rls.getPolicies().isEmpty
        
        let passwordValue = password ?? ""
        return SecurityAuditor.auditWithCapabilityStates(
            isEncrypted: !passwordValue.isEmpty,
            password: passwordValue.isEmpty ? nil : passwordValue,
            hasRBAC: hasRBAC,
            hasRLS: hasRLS,
            hasAuditLoggingState: .unknown,
            usesTLSState: .unknown,
            hasCertificatePinningState: .unknown,
            crc32Enabled: BlazeBinaryEncoder.crc32Mode == .enabled
        )
    }
}

// MARK: - StorageLayout helpers

extension StorageLayout {
    func checksumMatchesStoredValue() -> Bool {
        // No dedicated checksum field is currently persisted in StorageLayout;
        // treat structural invariants as the integrity signal for this helper.
        if nextPageIndex < 0 { return false }
        if indexMap.values.contains(where: { $0.contains(where: { $0 < 0 }) }) { return false }
        return true
    }
    func headerIsValid() -> Bool {
        version >= 1 && !encodingFormat.isEmpty
    }
}

extension FieldDefinition {
    func isValidType() -> Bool {
        switch typeName {
        case "string","int","double","bool","uuid","date": return true
        default: return false
        }
    }
}


// MARK: - StorageLayout rebuild helper

extension StorageLayout {
    static func rebuild(from store: PageStore) throws -> StorageLayout {
        // Walk valid pages from the PageStore and rebuild indexMap/nextPageIndex/etc.
        var indexMap: [UUID: [Int]] = [:]
        var nextPageIndex = 0
        var i = 0
        while true {
            do {
                guard let pageData = try store.readPage(index: i) else { break }
                // Decode full record payload and use its explicit "id" field.
                let record: BlazeDataRecord
                do {
                    record = try BlazeBinaryDecoder.decode(pageData)
                } catch {
                    BlazeLogger.debug("StorageLayout.rebuild: skip page \(i) (decode failed): \(error.localizedDescription)")
                    nextPageIndex = i + 1
                    i += 1
                    continue
                }
                if let idField = record.storage["id"] {
                    let id: UUID?
                    switch idField {
                    case .uuid(let uuid):
                        id = uuid
                    case .string(let raw):
                        id = UUID(uuidString: raw)
                    default:
                        id = nil
                    }
                    if let id {
                        indexMap[id] = [i]
                    }
                }
                nextPageIndex = i + 1
                i += 1
            } catch {
                // Stop if we can't read the page (invalid index or header)
                break
            }
        }
        return StorageLayout(
            indexMap: indexMap,
            nextPageIndex: nextPageIndex,
            compoundIndexes: [:],
            searchIndex: nil,
            searchIndexedFields: []
        )
    }
}

// MARK: - Ordering Index Support (Optional)

extension BlazeDBClient {
    /// Enable fractional ordering support for this database
    /// 
    /// This is completely optional and off by default. When enabled, records can be
    /// ordered using a fractional index field (like Notion/Linear).
    ///
    /// - Parameter fieldName: Field name for ordering index (default: "orderingIndex")
    /// - Throws: BlazeDBError if enabling fails
    ///
    /// Example:
    /// ```swift
    /// try db.enableOrdering()
    /// // Now records can use orderingIndex field for natural ordering
    /// ```
    public func enableOrdering(fieldName: String = "orderingIndex") throws {
        BlazeLogger.info("BlazeDBClient.enableOrdering: enabling ordering with field '\(fieldName)'")
        try performSafeWrite {
            try collection.enableOrdering(fieldName: fieldName)
        }
        BlazeLogger.info("BlazeDBClient.enableOrdering: ordering enabled successfully")
    }
    
    /// Check if ordering is enabled
    /// - Returns: true if ordering is enabled, false otherwise
    public func isOrderingEnabled() -> Bool {
        let enabled = collection.supportsOrdering()
        BlazeLogger.trace("BlazeDBClient.isOrderingEnabled: \(enabled)")
        return enabled
    }
    
    /// Move a record before another record (only modifies orderingIndex)
    /// 
    /// Requires ordering to be enabled. Calculates a fractional index between
    /// the target record and the record before it.
    ///
    /// - Parameters:
    ///   - recordId: ID of record to move
    ///   - beforeId: ID of record to move before
    /// - Throws: BlazeDBError if ordering not enabled or records not found
    public func moveBefore(recordId: UUID, beforeId: UUID) throws {
        BlazeLogger.info("BlazeDBClient.moveBefore: moving record \(recordId) before \(beforeId)")
        
        guard collection.supportsOrdering() else {
            BlazeLogger.error("BlazeDBClient.moveBefore: ordering not enabled")
            throw BlazeDBError.invalidQuery(reason: "Ordering not enabled", suggestion: "Call enableOrdering() first.")
        }
        
        let fieldName = collection.orderingFieldName()
        BlazeLogger.debug("BlazeDBClient.moveBefore: using field '\(fieldName)'")
        
        // Get target record
        guard let targetRecord = try collection.fetch(id: beforeId) else {
            throw BlazeDBError.recordNotFound(id: beforeId)
        }
        let targetIndex = OrderingIndex.getIndex(from: targetRecord, fieldName: fieldName)
        
        // Get record before target (if exists)
        let allRecords = try collection.fetchAll()
        let sortedRecords = allRecords.sorted { (left, right) -> Bool in
            let leftIndex = OrderingIndex.getIndex(from: left, fieldName: fieldName)
            let rightIndex = OrderingIndex.getIndex(from: right, fieldName: fieldName)
            if leftIndex == nil && rightIndex == nil { return false }
            if leftIndex == nil { return false }
            if rightIndex == nil { return true }
            guard let li = leftIndex, let ri = rightIndex else { return false }
            return li < ri
        }
        
        guard let targetPosition = sortedRecords.firstIndex(where: { $0.storage["id"]?.uuidValue == beforeId }) else {
            throw BlazeDBError.recordNotFound(id: beforeId)
        }
        
        let beforeIndex: Double? = targetPosition > 0 ? OrderingIndex.getIndex(from: sortedRecords[targetPosition - 1], fieldName: fieldName) : nil
        
        // Calculate new index
        let newIndex = OrderingIndex.between(beforeIndex, targetIndex)
        BlazeLogger.debug("BlazeDBClient.moveBefore: calculated index \(newIndex) between \(beforeIndex?.description ?? "nil") and \(targetIndex?.description ?? "nil")")
        
        // Update record
        guard var record = try collection.fetch(id: recordId) else {
            BlazeLogger.error("BlazeDBClient.moveBefore: record \(recordId) not found")
            throw BlazeDBError.recordNotFound(id: recordId)
        }
        record = OrderingIndex.setIndex(newIndex, on: record, fieldName: fieldName)
        
        // Record telemetry
        let startTime = Date()
        try update(id: recordId, with: record)
        let duration = Date().timeIntervalSince(startTime) * 1000
        #if !BLAZEDB_LINUX_CORE
        telemetry.record(operation: "moveBefore", duration: duration, success: true, recordCount: 1)
        #endif
        
        // Invalidate cache
        OrderingIndexCache.shared.invalidate(fieldName: fieldName)
        
        BlazeLogger.info("BlazeDBClient.moveBefore: successfully moved record \(recordId) to index \(newIndex)")
    }
    
    /// Move a record after another record (only modifies orderingIndex)
    /// 
    /// Requires ordering to be enabled. Calculates a fractional index between
    /// the target record and the record after it.
    ///
    /// - Parameters:
    ///   - recordId: ID of record to move
    ///   - afterId: ID of record to move after
    /// - Throws: BlazeDBError if ordering not enabled or records not found
    public func moveAfter(recordId: UUID, afterId: UUID) throws {
        BlazeLogger.info("BlazeDBClient.moveAfter: moving record \(recordId) after \(afterId)")
        
        guard collection.supportsOrdering() else {
            BlazeLogger.error("BlazeDBClient.moveAfter: ordering not enabled")
            throw BlazeDBError.invalidQuery(reason: "Ordering not enabled", suggestion: "Call enableOrdering() first.")
        }
        
        let fieldName = collection.orderingFieldName()
        BlazeLogger.debug("BlazeDBClient.moveAfter: using field '\(fieldName)'")
        
        // Get target record
        guard let targetRecord = try collection.fetch(id: afterId) else {
            throw BlazeDBError.recordNotFound(id: afterId)
        }
        let targetIndex = OrderingIndex.getIndex(from: targetRecord, fieldName: fieldName)
        
        // Get record after target (if exists)
        let allRecords = try collection.fetchAll()
        let sortedRecords = allRecords.sorted { (left, right) -> Bool in
            let leftIndex = OrderingIndex.getIndex(from: left, fieldName: fieldName)
            let rightIndex = OrderingIndex.getIndex(from: right, fieldName: fieldName)
            if leftIndex == nil && rightIndex == nil { return false }
            if leftIndex == nil { return false }
            if rightIndex == nil { return true }
            guard let li = leftIndex, let ri = rightIndex else { return false }
            return li < ri
        }
        
        guard let targetPosition = sortedRecords.firstIndex(where: { $0.storage["id"]?.uuidValue == afterId }) else {
            throw BlazeDBError.recordNotFound(id: afterId)
        }
        
        let afterIndex: Double? = targetPosition < sortedRecords.count - 1 ? OrderingIndex.getIndex(from: sortedRecords[targetPosition + 1], fieldName: fieldName) : nil
        
        // Calculate new index
        let newIndex = OrderingIndex.between(targetIndex, afterIndex)
        BlazeLogger.debug("BlazeDBClient.moveAfter: calculated index \(newIndex) between \(targetIndex?.description ?? "nil") and \(afterIndex?.description ?? "nil")")
        
        // Update record
        guard var record = try collection.fetch(id: recordId) else {
            BlazeLogger.error("BlazeDBClient.moveAfter: record \(recordId) not found")
            throw BlazeDBError.recordNotFound(id: recordId)
        }
        record = OrderingIndex.setIndex(newIndex, on: record, fieldName: fieldName)
        
        // Record telemetry
        let startTime = Date()
        try update(id: recordId, with: record)
        let duration = Date().timeIntervalSince(startTime) * 1000
        #if !BLAZEDB_LINUX_CORE
        telemetry.record(operation: "moveAfter", duration: duration, success: true, recordCount: 1)
        #endif
        
        // Invalidate cache
        OrderingIndexCache.shared.invalidate(fieldName: fieldName)
        
        BlazeLogger.info("BlazeDBClient.moveAfter: successfully moved record \(recordId) to index \(newIndex)")
    }
    
    /// Set a specific ordering index for a record
    /// 
    /// Requires ordering to be enabled. Directly sets the ordering index value.
    ///
    /// - Parameters:
    ///   - recordId: ID of record to update
    ///   - index: Ordering index value
    /// - Throws: BlazeDBError if ordering not enabled or record not found
    public func moveToIndex(recordId: UUID, index: Double) throws {
        BlazeLogger.info("BlazeDBClient.moveToIndex: setting record \(recordId) to index \(index)")
        
        guard collection.supportsOrdering() else {
            BlazeLogger.error("BlazeDBClient.moveToIndex: ordering not enabled")
            throw BlazeDBError.invalidQuery(reason: "Ordering not enabled", suggestion: "Call enableOrdering() first.")
        }
        
        let fieldName = collection.orderingFieldName()
        BlazeLogger.debug("BlazeDBClient.moveToIndex: using field '\(fieldName)'")
        
        guard var record = try collection.fetch(id: recordId) else {
            BlazeLogger.error("BlazeDBClient.moveToIndex: record \(recordId) not found")
            throw BlazeDBError.recordNotFound(id: recordId)
        }
        
        record = OrderingIndex.setIndex(index, on: record, fieldName: fieldName)
        
        // Record telemetry
        let startTime = Date()
        try update(id: recordId, with: record)
        let duration = Date().timeIntervalSince(startTime) * 1000
        #if !BLAZEDB_LINUX_CORE
        telemetry.record(operation: "moveToIndex", duration: duration, success: true, recordCount: 1)
        #endif
        
        // Invalidate cache
        OrderingIndexCache.shared.invalidate(fieldName: fieldName)
        
        BlazeLogger.info("BlazeDBClient.moveToIndex: successfully set record \(recordId) to index \(index)")
    }
    
    // MARK: - Advanced Ordering Features
    
    /// Move a record up N positions (relative move)
    /// 
    /// Requires ordering to be enabled. Moves record up by N positions in the sorted order.
    ///
    /// - Parameters:
    ///   - recordId: ID of record to move
    ///   - positions: Number of positions to move up (default: 1)
    /// - Throws: BlazeDBError if ordering not enabled or record not found
    public func moveUp(recordId: UUID, positions: Int = 1) throws {
        BlazeLogger.info("BlazeDBClient.moveUp: moving record \(recordId) up \(positions) positions")
        
        guard collection.supportsOrdering() else {
            BlazeLogger.error("BlazeDBClient.moveUp: ordering not enabled")
            throw BlazeDBError.invalidQuery(reason: "Ordering not enabled", suggestion: "Call enableOrdering() first.")
        }
        
        let fieldName = collection.orderingFieldName()
        let startTime = Date()
        
        guard var record = try collection.fetch(id: recordId) else {
            BlazeLogger.error("BlazeDBClient.moveUp: record \(recordId) not found")
            throw BlazeDBError.recordNotFound(id: recordId)
        }
        
        let newIndex: Double
        if let currentIndex = OrderingIndex.getIndex(from: record, fieldName: fieldName) {
            newIndex = OrderingIndex.moveUp(from: currentIndex, positions: positions)
        } else {
            BlazeLogger.warn("BlazeDBClient.moveUp: record \(recordId) has no ordering index, using default")
            newIndex = OrderingIndex.default - Double(positions)
        }
        record = OrderingIndex.setIndex(newIndex, on: record, fieldName: fieldName)
        
        try update(id: recordId, with: record)
        let duration = Date().timeIntervalSince(startTime) * 1000
        #if !BLAZEDB_LINUX_CORE
        telemetry.record(operation: "moveUp", duration: duration, success: true, recordCount: 1)
        #endif
        
        // Invalidate cache
        OrderingIndexCache.shared.invalidate(fieldName: fieldName)
        
        BlazeLogger.info("BlazeDBClient.moveUp: successfully moved record \(recordId) up \(positions) positions")
    }
    
    /// Move a record down N positions (relative move)
    /// 
    /// Requires ordering to be enabled. Moves record down by N positions in the sorted order.
    ///
    /// - Parameters:
    ///   - recordId: ID of record to move
    ///   - positions: Number of positions to move down (default: 1)
    /// - Throws: BlazeDBError if ordering not enabled or record not found
    public func moveDown(recordId: UUID, positions: Int = 1) throws {
        BlazeLogger.info("BlazeDBClient.moveDown: moving record \(recordId) down \(positions) positions")
        
        guard collection.supportsOrdering() else {
            BlazeLogger.error("BlazeDBClient.moveDown: ordering not enabled")
            throw BlazeDBError.invalidQuery(reason: "Ordering not enabled", suggestion: "Call enableOrdering() first.")
        }
        
        let fieldName = collection.orderingFieldName()
        let startTime = Date()
        
        guard var record = try collection.fetch(id: recordId) else {
            BlazeLogger.error("BlazeDBClient.moveDown: record \(recordId) not found")
            throw BlazeDBError.recordNotFound(id: recordId)
        }
        
        let newIndex: Double
        if let currentIndex = OrderingIndex.getIndex(from: record, fieldName: fieldName) {
            newIndex = OrderingIndex.moveDown(from: currentIndex, positions: positions)
        } else {
            BlazeLogger.warn("BlazeDBClient.moveDown: record \(recordId) has no ordering index, using default")
            newIndex = OrderingIndex.default + Double(positions)
        }
        record = OrderingIndex.setIndex(newIndex, on: record, fieldName: fieldName)
        
        try update(id: recordId, with: record)
        let duration = Date().timeIntervalSince(startTime) * 1000
        #if !BLAZEDB_LINUX_CORE
        telemetry.record(operation: "moveDown", duration: duration, success: true, recordCount: 1)
        #endif
        
        // Invalidate cache
        OrderingIndexCache.shared.invalidate(fieldName: fieldName)
        
        BlazeLogger.info("BlazeDBClient.moveDown: successfully moved record \(recordId) down \(positions) positions")
    }
    
    /// Bulk reorder multiple records at once
    /// 
    /// Requires ordering to be enabled. Efficiently updates multiple records' ordering indices.
    ///
    /// - Parameter operations: Array of reorder operations
    /// - Returns: Result with success/failure counts
    /// - Throws: BlazeDBError if ordering not enabled
    public func bulkReorder(_ operations: [BulkReorderOperation]) throws -> BulkReorderResult {
        BlazeLogger.info("BlazeDBClient.bulkReorder: reordering \(operations.count) records")
        
        guard collection.supportsOrdering() else {
            BlazeLogger.error("BlazeDBClient.bulkReorder: ordering not enabled")
            throw BlazeDBError.invalidQuery(reason: "Ordering not enabled", suggestion: "Call enableOrdering() first.")
        }
        
        let fieldName = collection.orderingFieldName()
        let startTime = Date()
        
        var successful = 0
        var failed = 0
        var errors: [(UUID, Error)] = []
        
        // Perform bulk update
        for operation in operations {
            do {
                guard var record = try collection.fetch(id: operation.recordId) else {
                    let error = BlazeDBError.recordNotFound(id: operation.recordId)
                    errors.append((operation.recordId, error))
                    failed += 1
                    continue
                }
                
                record = OrderingIndex.setIndex(operation.newIndex, on: record, fieldName: fieldName)
                try update(id: operation.recordId, with: record)
                successful += 1
            } catch {
                errors.append((operation.recordId, error))
                failed += 1
                BlazeLogger.warn("BlazeDBClient.bulkReorder: failed to reorder \(operation.recordId): \(error)")
            }
        }
        
        let duration = Date().timeIntervalSince(startTime) * 1000
        #if !BLAZEDB_LINUX_CORE
        telemetry.record(operation: "bulkReorder", duration: duration, success: failed == 0, recordCount: successful)
        #endif
        
        // Invalidate cache
        OrderingIndexCache.shared.invalidate(fieldName: fieldName)
        
        BlazeLogger.info("BlazeDBClient.bulkReorder: completed - \(successful) successful, \(failed) failed")
        
        return BulkReorderResult(successful: successful, failed: failed, errors: errors)
    }
    
    /// Enable ordering with category support (multiple ordering fields)
    /// 
    /// When enabled, each category can have its own ordering index field.
    /// For example, if categoryField is "status", records with status="todo" will use
    /// "orderingIndex_todo", and records with status="done" will use "orderingIndex_done".
    ///
    /// - Parameters:
    ///   - fieldName: Base ordering field name (default: "orderingIndex")
    ///   - categoryField: Field name for category grouping (e.g., "status", "category")
    /// - Throws: BlazeDBError if enabling fails
    public func enableOrderingWithCategories(
        fieldName: String = "orderingIndex",
        categoryField: String
    ) throws {
        BlazeLogger.info("BlazeDBClient.enableOrderingWithCategories: enabling with category field '\(categoryField)'")
        
        #if !BLAZEDB_LINUX_CORE
        try performSafeWrite {
            var meta = try collection.fetchMeta()
            meta["supportsOrdering"] = .bool(true)
            meta["orderingFieldName"] = .string(fieldName)
            meta["orderingCategoryField"] = .string(categoryField)
            meta["supportsMultipleOrdering"] = .bool(true)
            
            try collection.updateMeta(meta)
        }
        #endif
        BlazeLogger.info("BlazeDBClient.enableOrderingWithCategories: enabled with category field '\(categoryField)'")
    }
    
    /// Move a record within its category
    /// 
    /// Requires category-based ordering to be enabled.
    ///
    /// - Parameters:
    ///   - recordId: ID of record to move
    ///   - categoryValue: Category value (e.g., "todo", "done")
    ///   - beforeId: ID of record to move before (optional)
    ///   - afterId: ID of record to move after (optional)
    /// - Throws: BlazeDBError if category ordering not enabled or records not found
    public func moveInCategory(
        recordId: UUID,
        categoryValue: String,
        beforeId: UUID? = nil,
        afterId: UUID? = nil
    ) throws {
        BlazeLogger.info("BlazeDBClient.moveInCategory: moving record \(recordId) in category '\(categoryValue)'")
        
        guard collection.supportsOrdering() else {
            throw BlazeDBError.invalidQuery(reason: "Ordering not enabled", suggestion: "Call enableOrdering() first.")
        }
        
        // Check if category ordering is enabled (not just regular ordering)
        guard collection.supportsMultipleOrdering(), let categoryField = collection.orderingCategoryField() else {
            throw BlazeDBError.invalidQuery(reason: "Category ordering not enabled", suggestion: "Call enableOrderingWithCategories() first.")
        }
        
        let fieldName = collection.orderingFieldName()
        let startTime = Date()
        
        BlazeLogger.debug("BlazeDBClient.moveInCategory: using categoryField='\(categoryField)', fieldName='\(fieldName)'")
        
        // Get all records in the category
        let allRecords = try collection.fetchAll()
        let categoryRecords = allRecords.filter { record in
            record.storage[categoryField]?.stringValue == categoryValue
        }
        
        let sortedCategoryRecords = categoryRecords.sorted { (left, right) -> Bool in
            let leftIndex = OrderingIndex.getIndex(from: left, categoryField: categoryField, categoryValue: categoryValue, fieldName: fieldName)
            let rightIndex = OrderingIndex.getIndex(from: right, categoryField: categoryField, categoryValue: categoryValue, fieldName: fieldName)
            if leftIndex == nil && rightIndex == nil { return false }
            if leftIndex == nil { return false }
            if rightIndex == nil { return true }
            guard let li = leftIndex, let ri = rightIndex else { return false }
            return li < ri
        }
        
        guard let targetId = beforeId ?? afterId else {
            throw BlazeDBError.invalidQuery(reason: "Either beforeId or afterId must be provided")
        }
        
        guard let targetRecord = sortedCategoryRecords.first(where: { $0.storage["id"]?.uuidValue == targetId }) else {
            throw BlazeDBError.recordNotFound(id: targetId)
        }
        
        let targetIndex = OrderingIndex.getIndex(from: targetRecord, categoryField: categoryField, categoryValue: categoryValue, fieldName: fieldName)
        
        let beforeIndex: Double?
        let afterIndex: Double?
        
        if let beforeId = beforeId {
            guard let targetPos = sortedCategoryRecords.firstIndex(where: { $0.storage["id"]?.uuidValue == beforeId }) else {
                throw BlazeDBError.recordNotFound(id: beforeId)
            }
            beforeIndex = targetPos > 0 ? OrderingIndex.getIndex(from: sortedCategoryRecords[targetPos - 1], categoryField: categoryField, categoryValue: categoryValue, fieldName: fieldName) : nil
            afterIndex = targetIndex
        } else {
            // CRITICAL: Throw proper error instead of crashing with fatalError()
            // This should never happen due to guard at line 2023, but handle gracefully
            guard let afterId = afterId else {
                BlazeLogger.error("❌ insertOrdered: Both beforeId and afterId are nil (should be caught by earlier guard)")
                throw BlazeDBError.invalidQuery(reason: "Internal error: Both beforeId and afterId are nil. This indicates a programming error.")
            }
            guard let targetPos = sortedCategoryRecords.firstIndex(where: { $0.storage["id"]?.uuidValue == afterId }) else {
                throw BlazeDBError.recordNotFound(id: afterId)
            }
            beforeIndex = targetIndex
            afterIndex = targetPos < sortedCategoryRecords.count - 1 ? OrderingIndex.getIndex(from: sortedCategoryRecords[targetPos + 1], categoryField: categoryField, categoryValue: categoryValue, fieldName: fieldName) : nil
        }
        
        let newIndex = OrderingIndex.between(beforeIndex, afterIndex)
        
        guard var record = try collection.fetch(id: recordId) else {
            throw BlazeDBError.recordNotFound(id: recordId)
        }
        
        record = OrderingIndex.setIndex(newIndex, on: record, categoryField: categoryField, categoryValue: categoryValue, fieldName: fieldName)
        try update(id: recordId, with: record)
        
        let duration = Date().timeIntervalSince(startTime) * 1000
        #if !BLAZEDB_LINUX_CORE
        telemetry.record(operation: "moveInCategory", duration: duration, success: true, recordCount: 1)
        #endif
        
        BlazeLogger.info("BlazeDBClient.moveInCategory: successfully moved record \(recordId) in category '\(categoryValue)'")
    }
}

// MARK: - Category Ordering Support

extension DynamicCollection {
    /// Get the category field name for ordering
    internal func orderingCategoryField() -> String? {
        #if !BLAZEDB_LINUX_CORE
        do {
            let meta = try fetchMeta()
            return meta["orderingCategoryField"]?.stringValue
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }
    
    /// Check if multiple ordering (per category) is supported
    internal func supportsMultipleOrdering() -> Bool {
        #if !BLAZEDB_LINUX_CORE
        do {
            let meta = try fetchMeta()
            return meta["supportsMultipleOrdering"]?.boolValue ?? false
        } catch {
            return false
        }
        #else
        return false
        #endif
    }
}

// MARK: - Graph Query Extension
// Note: Full implementation is in BlazeDB/Query/GraphQuery.swift
// The graph() methods are defined in GraphQuery.swift extension

