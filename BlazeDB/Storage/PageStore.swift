//  PageStore.swift
//  BlazeDB
//  Created by Michael Danylchuk on 6/15/25.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

// Note: Logger is available within the same module (BlazeDBCore)

internal extension FileHandle {
    func compatSeek(toOffset offset: UInt64) throws {
        if #available(iOS 13.4, macOS 10.15.4, *) {
            try self.seek(toOffset: offset)
        } else {
            self.seek(toFileOffset: offset)
        }
    }
    func compatRead(upToCount count: Int) throws -> Data {
        if #available(iOS 13.4, macOS 10.15.4, *) {
            return try self.read(upToCount: count) ?? Data()
        } else {
            return self.readData(ofLength: count)
        }
    }
    func compatWrite(_ data: Data) throws {
        if #available(iOS 13.4, macOS 10.15.4, *) {
            try self.write(contentsOf: data)
        } else {
            self.write(data)
        }
    }
    func compatClose() {
        if #available(iOS 13.4, macOS 10.15.4, *) {
            try? self.close()
        } else {
            self.closeFile()
        }
    }
    func compatSynchronize() throws {
        if #available(iOS 13.4, macOS 10.15.4, *) {
            try self.synchronize()
        } else {
            self.synchronizeFile()
        }
    }
    func compatTruncate(atOffset offset: UInt64) throws {
        #if os(Linux)
        // Linux doesn't have truncate(atOffset:), use seek + truncate
        try self.seek(toOffset: offset)
        // Note: FileHandle on Linux may not support truncate directly
        // This is a limitation - truncate should be done at the file system level
        #else
        if #available(iOS 13.4, macOS 10.15.4, *) {
            try self.truncate(atOffset: offset)
        } else {
            self.truncateFile(atOffset: offset)
        }
        #endif
    }
    func compatOffset() throws -> UInt64 {
        if #available(iOS 13.4, macOS 10.15.4, *) {
            return try self.offset()
        } else {
            return self.offsetInFile
        }
    }
}

/// Controls which WAL implementation a `PageStore` instance uses. Each store picks one mode at initialization.
///
/// - `.legacy` — Binary `WriteAheadLog` entries are appended before corresponding main-file page writes (default for `PageStore(fileURL:key:)`).
/// - `.unified` — Uses `DurabilityManager` and `RecoveryManager` instead of the legacy binary WAL type.
///
/// The default `BlazeDBClient` path uses `.legacy`. High-level NDJSON `TransactionLog` is not the default document durability mechanism for the client API.
public enum WALMode: Sendable {
    case legacy
    case unified
}

/// **Advanced API:** low-level encrypted page file access and WAL integration. Typical application code
/// should use `BlazeDBClient` instead of talking to `PageStore` directly.
///
/// Application code should normally use `BlazeDBClient`. This type is public for benchmarks, tests, and tooling that need direct page-level control.
// Swift 6: Thread-safe via internal DispatchQueue synchronization
public final class PageStore: @unchecked Sendable {
    public let fileURL: URL
    internal let fileHandle: FileHandle  // Made internal for PageStore+Overflow access
    internal let fd: Int32  // POSIX file descriptor for pread/pwrite (no shared seek state)
    internal let key: SymmetricKey  // ENCRYPTION KEY STORED - Made internal for PageStore+Overflow access
    internal let pageSize = 4096  // Made internal for DynamicCollection access

    // MARK: - Write-Ahead Log for crash safety
    internal private(set) var wal: WriteAheadLog?
    private let walEnabled: Bool
    public let walMode: WALMode

    // MARK: - Unified WAL (DurabilityManager)
    /// Non-nil when walMode == .unified and WAL is enabled.
    internal private(set) var durabilityManager: DurabilityManager?
    /// Batches unsynchronized unified-mode writes into one auto-transaction.
    private var pendingUnifiedAutoTransactionID: UUID?
    /// Encrypted page buffers staged for unified unsynchronized writes.
    /// A durable WAL commit moves them to `committedUnifiedWrites`.
    private var pendingUnifiedBufferedWrites: [(index: Int, buffer: Data)] = []
    /// Pages whose commit is in the unified WAL, but that are not in the main file yet.
    /// The WAL must not be emptied while a page is listed here.
    private var committedUnifiedWrites: [(index: Int, buffer: Data)] = []
    /// Committed images that are not known to be safe in the main file. Commit is durable
    /// once the WAL is synced; checkpoint/close/recovery apply these bytes.
    /// Always the newest image of a page. Reads use it before the main file, which can hold an older one.
    private var uncheckpointedPageImages: [Int: Data] = [:]
    /// Plaintext for those pages so reads succeed before the main file is updated.
    internal var uncheckpointedPlaintext: [Int: Data] = [:]
    /// Pages appended to the WAL but not yet covered by a synced commit record.
    private var stagedPageImages: [Int: Data] = [:]
    /// Pages of deleted MVCC records that the WAL marks as empty. Checkpoint leaves them alone,
    /// because an open snapshot may still read them. Only crash recovery empties them.
    private var pagesEmptiedInWALOnly: Set<Int> = []
    /// The catalog owner saves the catalog before the WAL is cleared, see `recoveredCommits`.
    private let catalogOwnsWAL: Bool
    /// Commits replayed on open that the catalog may not list yet. Their WAL is still in place.
    /// The owner brings the catalog up to date, saves it, and calls `checkpoint()`.
    internal private(set) var recoveredCommits: [[(pageIndex: Int, data: Data)]] = []
    /// Confirmed writes were missing from the WAL when this store opened it.
    internal private(set) var walWasIncomplete = false
    internal var stagedPlaintext: [Int: Data] = [:]
    /// Next page index, including pages that exist only in the WAL.
    private var logicalPageCount: Int = 0
    /// Main-file bytes were written and still need an fsync (overflow / non-WAL).
    internal var mainFileNeedsSync = false
    /// The last sync of the main file failed. See `_syncMainFileLocked()`.
    /// With a WAL, only a checkpoint syncs the main file again after that.
    private var mainFileSyncFailed = false
    /// The last checkpoint failed, so the WAL grows until one works.
    private var checkpointFailed = false
    /// How long the legacy WAL may get then, before writes are refused. A disk that never recovers must not go
    /// unnoticed, or fill the memory.
    nonisolated(unsafe) internal static var maxWALSizeAfterFailedCheckpoint = 64 * 1024 * 1024
    /// A failed sync of the legacy WAL cut the staged pages off it, so the next commit has to append them again.
    private var stagedPagesLeftWAL = false

    /// An encrypted page that a transaction keeps to itself until it commits, see `synchronize(committing:)`.
    internal struct TransactionPage {
        let index: Int
        let buffer: Data
        /// Nil for an overflow page. Only main pages are cached as plaintext.
        let plaintext: Data?
    }
    
    // MARK: - Concurrency Invariants
    // Process ownership (cross-process): exclusive flock on the main DB file descriptor.
    // In-process serialization: this concurrent queue + barrier for mutations.
    // These are different layers — the queue does not replace file ownership.
    // Invariants:
    // - All reads use pread() — no shared file offset, safe for concurrent readers
    // - All writes use pwrite() under barrier — no shared file offset
    // - Re-entrancy is guarded via dispatchPrecondition in DEBUG builds
    // - Internal helpers (_writePageLocked, _writePageLockedUnsynchronized) assume caller holds barrier or queue context
    internal let queue = DispatchQueue(label: "com.yourorg.blazedb.pagestore", attributes: .concurrent)  // Made internal for PageStore+Overflow access
    private let queueKey = DispatchSpecificKey<Void>()
    internal let pageCache = PageCache(maxSize: 1000)  // Made internal for DynamicCollection access
    internal let legacyOverflowPointerHeuristicCompatibilityMode: Bool
    private var isLocked: Bool = false  // Track lock state for cleanup
    private var closed: Bool = false

    /// Throws if this store has been closed (vacuum swap / client close).
    internal func ensureOpenLocked() throws {
        guard !closed else {
            throw BlazeDBError.invalidInput(
                reason: "PageStore is closed; refusing I/O after close/vacuum storage replacement"
            )
        }
    }
    // Compression is configured per PageStore instance.
    // Internal visibility is required for the same-module compression extension.
    internal let compressionStateLock = NSLock()
    internal var compressionEnabled = false

    /// Bridges to an `NSError` in the POSIX domain, so modules that cannot name this type can tell it is an I/O error.
    internal enum IOError: Error, LocalizedError, CustomNSError {
        case posix(
            operation: String,
            path: String,
            errnoValue: Int32,
            nonBlockingLock: Bool,
            ownerHint: String?,
            traceSummaryPath: String?
        )

        var errorDescription: String? {
            switch self {
            case let .posix(operation, path, errnoValue, nonBlockingLock, ownerHint, traceSummaryPath):
                var msg = "I/O operation failed"
                msg += " op=\(operation)"
                msg += " path=\(path)"
                msg += " errno=\(errnoValue) (\(String(cString: strerror(errnoValue))))"
                msg += " nonBlockingLock=\(nonBlockingLock)"
                if let ownerHint {
                    msg += " ownerHint=\(ownerHint)"
                }
                if let traceSummaryPath {
                    msg += " traceSummary=\(traceSummaryPath)"
                }
                return msg
            }
        }

        static var errorDomain: String { NSPOSIXErrorDomain }

        var errorCode: Int {
            switch self {
            case let .posix(_, _, errnoValue, _, _, _): return Int(errnoValue)
            }
        }

        // Without it, Foundation on Linux replaces errorDescription with the errno's own text.
        var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: errorDescription ?? ""] }
    }
    
    internal enum RecoveryError: Error, LocalizedError {
        case walReplayShortWrite(entryIndex: Int, pageIndex: Int, expected: Int, actual: Int)
        case walReplayInvalidEntrySize(entryIndex: Int, pageIndex: Int, size: Int, expected: Int)
        case walReplayFsyncFailed(underlying: Error)
        case walReplayInjectedFailure(entryIndex: Int)
        case closeFsyncFailed(underlying: Error)
        
        var errorDescription: String? {
            switch self {
            case .walReplayShortWrite(let entryIndex, let pageIndex, let expected, let actual):
                return "WAL replay short write at entry \(entryIndex), page \(pageIndex): expected \(expected), wrote \(actual)"
            case .walReplayInvalidEntrySize(let entryIndex, let pageIndex, let size, let expected):
                return "WAL replay invalid entry size at entry \(entryIndex), page \(pageIndex): got \(size), expected \(expected)"
            case .walReplayFsyncFailed(let underlying):
                return "WAL replay fsync failed: \(underlying.localizedDescription)"
            case .walReplayInjectedFailure(let entryIndex):
                return "WAL replay injected failure at entry \(entryIndex)"
            case .closeFsyncFailed(let underlying):
                return "Close fsync failed: \(underlying.localizedDescription)"
            }
        }
    }
    
    #if DEBUG
    private static let replayFaultLock = NSLock()
    nonisolated(unsafe) private static var replayFailAtEntryIndex: Int? = nil
    nonisolated(unsafe) private static var replayForceFsyncFailure: Bool = false
    nonisolated(unsafe) private static var synchronizeForceFailure: Bool = false
    nonisolated(unsafe) private static var checkpointForceFsyncFailure: Bool = false
    nonisolated(unsafe) private static var readErrno: Int32?
    
    internal static func _setReplayFailureForTests(entryIndex: Int?) {
        replayFaultLock.lock()
        replayFailAtEntryIndex = entryIndex
        replayFaultLock.unlock()
    }
    
    internal static func _setReplayFsyncFailureForTests(_ enabled: Bool) {
        replayFaultLock.lock()
        replayForceFsyncFailure = enabled
        replayFaultLock.unlock()
    }

    /// Test-only: force `synchronize()` to throw so batch paths can prove indexMap stays unpublished.
    internal static func _setSynchronizeFailureForTests(_ enabled: Bool) {
        replayFaultLock.lock()
        synchronizeForceFailure = enabled
        replayFaultLock.unlock()
    }

    /// Test-only: checkpoint applies pages, then fails before discarding the WAL.
    internal static func _setCheckpointFsyncFailureForTests(_ enabled: Bool) {
        replayFaultLock.lock()
        checkpointForceFsyncFailure = enabled
        replayFaultLock.unlock()
    }
    
    /// Test-only: reads of the data file fail with this errno.
    internal static func _setReadFailureForTests(_ code: Int32?) {
        replayFaultLock.lock()
        readErrno = code
        replayFaultLock.unlock()
    }

    private static func readFailureForTests() -> Int32? {
        replayFaultLock.lock()
        defer { replayFaultLock.unlock() }
        return readErrno
    }

    private static func replayFailureEntryIndexForTests() -> Int? {
        replayFaultLock.lock()
        defer { replayFaultLock.unlock() }
        return replayFailAtEntryIndex
    }
    
    private static func replayFsyncFailureEnabledForTests() -> Bool {
        replayFaultLock.lock()
        defer { replayFaultLock.unlock() }
        return replayForceFsyncFailure
    }

    private static func checkpointFsyncFailureEnabledForTests() -> Bool {
        replayFaultLock.lock()
        defer { replayFaultLock.unlock() }
        return checkpointForceFsyncFailure
    }

    private static func synchronizeFailureEnabledForTests() -> Bool {
        replayFaultLock.lock()
        defer { replayFaultLock.unlock() }
        return synchronizeForceFailure
    }
    #endif

    public convenience init(
        fileURL: URL,
        key: SymmetricKey,
        enableWAL: Bool = true,
        walMode: WALMode = .legacy,
        enableLegacyOverflowPointerHeuristicCompatibilityMode: Bool = false
    ) throws {
        try self.init(
            fileURL: fileURL,
            key: key,
            enableWAL: enableWAL,
            walMode: walMode,
            enableLegacyOverflowPointerHeuristicCompatibilityMode: enableLegacyOverflowPointerHeuristicCompatibilityMode,
            // The catalog next to the file may not list the latest records yet. Only the WAL knows them.
            catalogOwnsWAL: FileManager.default.fileExists(
                atPath: fileURL.deletingPathExtension().appendingPathExtension("meta").path
            )
        )
    }

    internal init(
        fileURL: URL,
        key: SymmetricKey,
        enableWAL: Bool = true,
        walMode: WALMode = .legacy,
        enableLegacyOverflowPointerHeuristicCompatibilityMode: Bool = false,
        catalogOwnsWAL: Bool
    ) throws {
        self.catalogOwnsWAL = catalogOwnsWAL
        self.fileURL = fileURL
        self.walEnabled = enableWAL
        self.walMode = walMode
        let envCompatEnabled = ProcessInfo.processInfo.environment["BLAZEDB_ENABLE_LEGACY_OVERFLOW_POINTER_HEURISTIC"] == "1"
        self.legacyOverflowPointerHeuristicCompatibilityMode = enableLegacyOverflowPointerHeuristicCompatibilityMode || envCompatEnabled
        queue.setSpecific(key: queueKey, value: ())
        IOTraceSink.record(operation: "open_begin", path: fileURL.path)

        // Validate key size for AES-GCM
        let bitCount = key.bitCount
        guard [128, 192, 256].contains(bitCount) else {
            throw NSError(domain: "PageStore", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid SymmetricKey bit count: \(bitCount). Expected 128, 192, or 256."
            ])
        }

        self.key = key  // ✅ STORE ENCRYPTION KEY

        // Create the file if it doesn't exist (owner-only on POSIX, #357).
        // Do not chmod existing databases — deployments may intentionally share them.
        let isNewFile = !FileManager.default.fileExists(atPath: fileURL.path)
        if isNewFile {
            _ = SecureFileAttributes.createOwnerOnlyFile(at: fileURL)
        }

        self.fileHandle = try FileHandle(forUpdating: fileURL)
        self.fd = fileHandle.fileDescriptor
        IOTraceSink.record(operation: "open_handle", path: fileURL.path, fd: self.fd, resultCode: 0)

        let walURL = fileURL.deletingPathExtension().appendingPathExtension("wal")
        self.wal = nil
        self.durabilityManager = nil

        // Single-owner process model: take exclusive ownership before WAL replay
        // writes into the main file. A second writer must fail rather than continue
        // with independent caches or a second recovery path.
        do {
            try acquireExclusiveLock()
            switch walMode {
            case _ where !enableWAL:
                BlazeLogger.debug("📜 WAL disabled")
            case .legacy:
                // With the lock, or another process can be closing the database. Before the log is opened, which
                // creates a missing one.
                let metaURL = fileURL.deletingPathExtension().appendingPathExtension("meta")
                let log = catalogOwnsWAL ? CatalogLog.read(from: metaURL) : nil
                if catalogOwnsWAL, !CatalogLog.isDamaged(in: metaURL) {
                    do {
                        try WriteAheadLog.requireFile(at: walURL, for: log)
                    } catch {
                        if isNewFile { try? FileManager.default.removeItem(at: fileURL) }
                        throw error
                    }
                }
                let wal = try WriteAheadLog(logURL: walURL)
                self.wal = wal
                if let log, log.state == .undone, wal.id == log.id { try wal.clearCompletely() }
                BlazeLogger.debug("📜 WAL enabled (legacy) at \(walURL.lastPathComponent)")
            case .unified:
                self.durabilityManager = try DurabilityManager(walURL: walURL)
                BlazeLogger.debug("📜 WAL enabled (unified) at \(walURL.lastPathComponent)")
            }
        } catch {
            closeHandlesLocked()
            throw error
        }

        // Replay WAL entries if any exist (crash recovery).
        // Fail closed: never clear WAL unless full replay + fsync succeeds.
        do {
            switch walMode {
            case .legacy:
                try _replayLegacyWAL()

            case .unified:
                try _replayUnifiedWAL()
            }
        } catch {
            // Recovery failed: preserve WAL for retry/forensics and fail closed.
            BlazeLogger.error("📜 WAL recovery failed; WAL preserved: \(error)")
            closeHandlesLocked()
            throw error
        }

        logicalPageCount = max(0, (try? fileSize()) ?? 0) / pageSize
        BlazeLogger.debug("🔐 PageStore initialized with \(bitCount)-bit encryption and exclusive file lock")
    }

    /// Make a synced commit visible to checkpoint. Unsynced pages stay staged.
    private func publishStagedWALPagesLocked() {
        for (index, image) in stagedPageImages {
            uncheckpointedPageImages[index] = image
            pagesEmptiedInWALOnly.remove(index)
        }
        for (index, plaintext) in stagedPlaintext {
            uncheckpointedPlaintext[index] = plaintext
        }
        stagedPageImages.removeAll()
        stagedPlaintext.removeAll()
    }

    /// The same for the pages of a transaction, which were never staged. Legacy WAL only.
    private func publishTransactionPagesLocked(_ pages: [TransactionPage]) {
        for page in pages {
            uncheckpointedPageImages[page.index] = page.buffer
            uncheckpointedPlaintext[page.index] = page.plaintext
            pagesEmptiedInWALOnly.remove(page.index)
            logicalPageCount = max(logicalPageCount, page.index + 1)
            if let plaintext = page.plaintext {
                pageCache.set(page.index, data: plaintext)
            } else {
                pageCache.remove(page.index)
            }
        }
    }

    /// Forget page records that were appended but not committed. The pages of an open `MVCCTransaction` are not among them.
    func abortUncommittedWALGroup() {
        queue.sync(flags: .barrier) {
            wal?.abortPendingGroup()
            for index in stagedPlaintext.keys {
                if let committed = uncheckpointedPlaintext[index] {
                    pageCache.set(index, data: committed)
                } else {
                    pageCache.remove(index)
                }
            }
            stagedPageImages.removeAll()
            stagedPlaintext.removeAll()
            stagedPagesLeftWAL = false
            // Without a commit record, recovery ignores what the unified WAL holds of them.
            pendingUnifiedAutoTransactionID = nil
            pendingUnifiedBufferedWrites.removeAll()
        }
    }

    /// Copy committed legacy WAL pages into the main file. Does not fsync or truncate.
    ///
    /// Only the newest version of each page: if this stops half way, a read must not find a version that was
    /// replaced or rolled back long ago. Leaves out what `_applyUncheckpointedPagesLocked()` writes next.
    private func _applyCommittedLegacyWALLocked() throws -> Int {
        guard let wal = wal else { return 0 }
        let entries = try wal.replay()
        guard wal.replayFoundEverythingConfirmed else {
            // Something outside damaged the end of the log. The newest version of every page is in memory or in the
            // data file. What is left of the log is older, and must not replace it.
            BlazeLogger.error("The end of the write-ahead log is damaged. Nothing is taken from it; the pages are written from memory.")
            return 0
        }
        var newest: [Int: Data] = [:]
        for entry in entries {
            if pagesEmptiedInWALOnly.contains(entry.pageIndex), entry.data.allSatisfy({ $0 == 0 }) { continue }
            guard entry.data.count == pageSize else {
                throw RecoveryError.walReplayInvalidEntrySize(
                    entryIndex: 0,
                    pageIndex: entry.pageIndex,
                    size: entry.data.count,
                    expected: pageSize
                )
            }
            newest[entry.pageIndex] = entry.data
        }
        for index in newest.keys.sorted() where uncheckpointedPageImages[index] == nil {
            guard let image = newest[index] else { continue }
            try atomicWrite(offset: off_t(index * pageSize), data: image)
            logicalPageCount = max(logicalPageCount, index + 1)
        }
        if !entries.isEmpty {
            mainFileNeedsSync = true
        }
        return entries.count
    }

    /// After the WAL is truncated, page records for an open transaction have to be appended again.
    private func _reappendStagedWALPagesLocked() throws {
        guard let wal = wal else { return }
        let indexes = stagedPageImages.keys.sorted()
        for index in indexes {
            guard let image = stagedPageImages[index] else { continue }
            try wal.appendDeferred(pageIndex: index, data: image)
        }
        stagedPagesLeftWAL = false
    }

    /// Call before anything is appended to the legacy WAL, so that its records stay in write order.
    private func _restoreStagedWALPagesLocked() throws {
        guard stagedPagesLeftWAL else { return }
        // An earlier try can have stopped half way.
        wal?.abortPendingGroup()
        try _reappendStagedWALPagesLocked()
    }

    /// Commits what was appended to the legacy WAL, and the pages of a transaction, with one sync.
    ///
    /// When that fails, the records are cut off the WAL again. The system may have dropped them, and a second
    /// sync would report success without them. A crash would then lose them and every commit after them.
    private func _commitWALGroupLocked(_ wal: WriteAheadLog, adding pages: [TransactionPage] = []) throws {
        do {
            for page in pages { try wal.appendDeferred(pageIndex: page.index, data: page.buffer) }
            // Without the pages of this commit, or a large batch would be refused for its own size.
            if checkpointFailed, wal.hasPendingGroup,
               Int(wal.getStats().logFileSize) - wal.pendingGroupSize > Self.maxWALSizeAfterFailedCheckpoint {
                throw NSError(domain: "PageStore", code: 4006, userInfo: [
                    NSLocalizedDescriptionKey: "The database file cannot be written, and the write-ahead log has grown too long. "
                        + "Nothing that was confirmed is lost. Check the disk, then call persist() or open the database again."
                ])
            }
            try wal.commitPendingGroup()
            try wal.sync()
        } catch {
            wal.abortPendingGroup()
            stagedPagesLeftWAL = !stagedPageImages.isEmpty
            throw error
        }
        // The commit covers every page that was appended before it.
        publishStagedWALPagesLocked()
        publishTransactionPagesLocked(pages)
    }

    /// Brings pages into the main file whose commit is in the legacy WAL.
    ///
    /// They are durable already, so nothing that fails here makes the write fail: the caller would take it for
    /// undone and use its pages again. Their images stay in memory, for reads and for the next checkpoint, until
    /// the main file has them for certain.
    private func _writeCommittedPagesLocked(_ pages: [(index: Int, buffer: Data)]) {
        for page in pages {
            pageCache.remove(page.index)
            uncheckpointedPlaintext.removeValue(forKey: page.index)
            uncheckpointedPageImages[page.index] = page.buffer
            logicalPageCount = max(logicalPageCount, page.index + 1)
            // From now on an empty page in the WAL can be a real delete, which a checkpoint has to write.
            pagesEmptiedInWALOnly.remove(page.index)
        }
        guard !mainFileSyncFailed else { return }
        do {
            for page in pages { try atomicWrite(offset: off_t(page.index * pageSize), data: page.buffer) }
            try _syncMainFileLocked()
            for page in pages { uncheckpointedPageImages.removeValue(forKey: page.index) }
        } catch {
            BlazeLogger.warn("📜 The main file could not be written. The WAL holds what was committed: \(error.localizedDescription)")
        }
    }

    /// Syncs the main file. The WAL may be emptied only after this returned.
    ///
    /// When a sync fails, the system may drop the pages it could not write, and report success the next time. So
    /// every page written since the last good sync stays in `uncheckpointedPageImages`. Reads use it, and the next
    /// checkpoint writes the pages again before it calls this. Nothing else calls it after a failure.
    private func _syncMainFileLocked() throws {
        guard hasWAL || !mainFileSyncFailed else {
            throw NSError(domain: "PageStore", code: 4005, userInfo: [
                NSLocalizedDescriptionKey: "An earlier sync of the database file failed. Without a write-ahead log "
                    + "the pages written before it cannot be written again. Open the database again and repeat them."
            ])
        }
        do {
            #if DEBUG
            try Self.mainFileSyncForTests?(fileURL)
            if Self.checkpointFsyncFailureEnabledForTests() {
                throw NSError(
                    domain: "PageStore.TestFault",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Forced checkpoint fsync failure for tests"]
                )
            }
            #endif
            try fileHandle.compatSynchronize()
        } catch {
            mainFileSyncFailed = true
            throw error
        }
        mainFileSyncFailed = false
        mainFileNeedsSync = false
        // The unified mode wrote all of them before this sync.
        if durabilityManager != nil { uncheckpointedPageImages.removeAll() }
    }

    /// Syncs the main file after a commit.
    ///
    /// With a WAL the commit is durable already, so a sync that fails here does not make it fail: the caller would
    /// take the write for undone and use its pages again. The WAL is kept until a later sync works.
    internal func _syncMainFileAfterCommitLocked() throws {
        // The next checkpoint writes the pages again and syncs them.
        if hasWAL, mainFileSyncFailed { return }
        do {
            try _syncMainFileLocked()
        } catch {
            guard hasWAL else { throw error }
            mainFileNeedsSync = true
            BlazeLogger.warn("📜 The main file could not be synced. The WAL holds what was committed: \(error.localizedDescription)")
        }
    }

    private var hasWAL: Bool { wal != nil || durabilityManager != nil }

    #if DEBUG
    /// Test-only: runs in place of every sync of a main file. It can change the file, as a failed sync does, and throw.
    nonisolated(unsafe) static var mainFileSyncForTests: ((URL) throws -> Void)?
    /// Test-only: runs before every page written to a main file, and fails that write when it throws.
    nonisolated(unsafe) static var mainFileWriteForTests: (() throws -> Void)?
    #endif

    /// Copy WAL-only pages into the main file. Does not fsync and does not discard the WAL.
    private func _applyUncheckpointedPagesLocked() throws {
        for index in uncheckpointedPageImages.keys.sorted() {
            guard let image = uncheckpointedPageImages[index] else { continue }
            let offset = off_t(index * pageSize)
            try atomicWrite(offset: offset, data: image)
            logicalPageCount = max(logicalPageCount, index + 1)
        }
    }

    /// Apply staged pages and fsync the main file. Leaves the WAL in place on failure.
    private func _makeUncheckpointedPagesDurableLocked() throws {
        let hadStagedPages = !uncheckpointedPageImages.isEmpty
        try _applyUncheckpointedPagesLocked()
        // Unified writers need not set mainFileNeedsSync: the log makes their commits durable until it is emptied.
        if walMode == .unified || hadStagedPages || mainFileNeedsSync {
            try _syncMainFileLocked()
            IOTraceSink.record(operation: "fsync_main", path: fileURL.path, fd: fd, resultCode: 0, context: ["phase": "checkpoint"])
            mainFileNeedsSync = false
            uncheckpointedPageImages.removeAll()
            uncheckpointedPlaintext.removeAll()
        }
    }

    // MARK: - Legacy WAL Recovery

    private func _replayLegacyWAL() throws {
        guard let wal = self.wal else { return }
        let commits = try wal.replayCommits()
        // Before anything is changed. Without a catalog, for example in a recovery, what is left is used.
        walWasIncomplete = wal.lostConfirmedWrites
        if catalogOwnsWAL, walWasIncomplete {
            throw BlazeDBError.incompleteLog(at: wal.logURL, "the write-ahead log is cut off or damaged before the end of what was confirmed")
        }
        let entries = commits.flatMap(\.pages)
        guard !entries.isEmpty else {
            // Nothing was committed. Drop a torn tail, or the next commit lands behind it and
            // the replay after that sees damage in the middle of the log.
            if wal.getStats().logFileSize > 0 { try wal.clear() }
            return
        }

        BlazeLogger.info("📜 Replaying \(entries.count) WAL entries from crash recovery (legacy)")
        for (entryIndex, entry) in entries.enumerated() {
            #if DEBUG
            if let failAt = Self.replayFailureEntryIndexForTests(), failAt == entryIndex {
                throw RecoveryError.walReplayInjectedFailure(entryIndex: entryIndex)
            }
            #endif

            guard entry.data.count == pageSize else {
                throw RecoveryError.walReplayInvalidEntrySize(
                    entryIndex: entryIndex,
                    pageIndex: entry.pageIndex,
                    size: entry.data.count,
                    expected: pageSize
                )
            }

            let offset = off_t(entry.pageIndex * pageSize)
            let actualWritten: Int = entry.data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return 0 }
                return pwrite(fd, base, entry.data.count, offset)
            }
            IOTraceSink.record(
                operation: "wal_replay_pwrite",
                path: fileURL.path,
                fd: fd,
                resultCode: Int32(actualWritten),
                errnoValue: actualWritten < 0 ? errno : nil,
                context: [
                    "entryIndex": "\(entryIndex)",
                    "pageIndex": "\(entry.pageIndex)"
                ]
            )

            guard actualWritten == entry.data.count else {
                throw RecoveryError.walReplayShortWrite(
                    entryIndex: entryIndex,
                    pageIndex: entry.pageIndex,
                    expected: entry.data.count,
                    actual: actualWritten
                )
            }
        }

        #if DEBUG
        if Self.replayFsyncFailureEnabledForTests() {
            throw RecoveryError.walReplayFsyncFailed(
                underlying: NSError(
                    domain: "PageStore",
                    code: 99001,
                    userInfo: [NSLocalizedDescriptionKey: "Injected replay fsync failure"]
                )
            )
        }
        #endif

        do {
            try fileHandle.compatSynchronize()
            IOTraceSink.record(operation: "fsync_main", path: fileURL.path, fd: fd, resultCode: 0)
        } catch {
            IOTraceSink.record(operation: "fsync_main", path: fileURL.path, fd: fd, resultCode: -1)
            throw RecoveryError.walReplayFsyncFailed(underlying: error)
        }

        recoveredCommits = commits.filter(\.logsDeletes).map(\.pages)
        // A store opened on its own has no catalog to wait for. A collection created on it can still
        // use the commits.
        if catalogOwnsWAL, !recoveredCommits.isEmpty {
            try wal.cutTornTail()
            return
        }
        try wal.clear()
        BlazeLogger.info("📜 WAL recovery complete, checkpoint cleared (legacy)")
    }

    // MARK: - Unified WAL Recovery

    private func _replayUnifiedWAL() throws {
        guard let dm = durabilityManager else { return }
        let log = try dm.readForRecovery()
        // What is left out can be a confirmed write, and only the log shows it.
        let keepsLog = log.bytesLeftOut > 0
        let committedWrites = try _applyCommittedUnifiedWALLocked(log.entries)
        guard committedWrites > 0 else {
            // Nothing was committed. Drop what a crash left, or the next commit lands behind it. It may never have
            // been synced, so the log must not count it as durable either.
            try dm.discardUncommittedEntries(keepingLog: keepsLog)
            return
        }

        #if DEBUG
        if Self.replayFsyncFailureEnabledForTests() {
            throw RecoveryError.walReplayFsyncFailed(
                underlying: NSError(
                    domain: "PageStore",
                    code: 99001,
                    userInfo: [NSLocalizedDescriptionKey: "Injected replay fsync failure"]
                )
            )
        }
        #endif

        do {
            try fileHandle.compatSynchronize()
            IOTraceSink.record(operation: "fsync_main", path: fileURL.path, fd: fd, resultCode: 0)
        } catch {
            IOTraceSink.record(operation: "fsync_main", path: fileURL.path, fd: fd, resultCode: -1)
            throw RecoveryError.walReplayFsyncFailed(underlying: error)
        }

        // Checkpoint: truncate WAL, or set it aside, now that all committed writes are durable in the main file
        try dm.checkpoint(keepingLog: keepsLog)
        BlazeLogger.info("📜 WAL recovery complete, checkpoint cleared (unified)")
    }

    /// Copy committed unified WAL pages into the main file, in commit order. Does not fsync or truncate.
    private func _applyCommittedUnifiedWALLocked(_ entries: [WALEntry]) throws -> Int {
        let result = RecoveryManager.processEntries(entries)
        guard !result.committedWrites.isEmpty else { return 0 }
        BlazeLogger.info("📜 Writing \(result.committedWrites.count) committed writes of the WAL to the main file (unified), \(result.uncommittedTransactions) uncommitted transactions left out")

        for (entryIndex, entry) in result.committedWrites.enumerated() {
            #if DEBUG
            if let failAt = Self.replayFailureEntryIndexForTests(), failAt == entryIndex {
                throw RecoveryError.walReplayInjectedFailure(entryIndex: entryIndex)
            }
            #endif

            let offset = off_t(Int(entry.pageIndex) * pageSize)

            // Unified WAL can contain committed delete records with empty payload.
            // Replaying delete means zeroing the target page in the main file.
            let bytesToWrite: Data
            switch entry.operation {
            case .write:
                guard entry.payload.count == pageSize else {
                    throw RecoveryError.walReplayInvalidEntrySize(
                        entryIndex: entryIndex,
                        pageIndex: Int(entry.pageIndex),
                        size: entry.payload.count,
                        expected: pageSize
                    )
                }
                bytesToWrite = entry.payload
            case .delete:
                bytesToWrite = Data(repeating: 0, count: pageSize)
            default:
                // RecoveryManager currently only returns committed write/delete entries.
                continue
            }

            let actualWritten: Int = bytesToWrite.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return 0 }
                return pwrite(fd, base, bytesToWrite.count, offset)
            }
            IOTraceSink.record(
                operation: "wal_replay_pwrite",
                path: fileURL.path,
                fd: fd,
                resultCode: Int32(actualWritten),
                errnoValue: actualWritten < 0 ? errno : nil,
                context: [
                    "entryIndex": "\(entryIndex)",
                    "pageIndex": "\(entry.pageIndex)"
                ]
            )

            guard actualWritten == bytesToWrite.count else {
                throw RecoveryError.walReplayShortWrite(
                    entryIndex: entryIndex,
                    pageIndex: Int(entry.pageIndex),
                    expected: bytesToWrite.count,
                    actual: actualWritten
                )
            }
        }

        return result.committedWrites.count
    }
    
    // MARK: - File Locking
    
    /// Acquire exclusive ownership of the database file via POSIX `flock`.
    ///
    /// Uses `LOCK_EX | LOCK_NB`: exclusive and non-blocking. A contended open fails
    /// immediately with `concurrentProcessAccessNotSupported` instead of waiting.
    /// On Darwin / Glibc / Android (Bionic via `import Android`) the lock is held on
    /// this process's main-file descriptor and is released by `releaseLock()`, by
    /// closing that descriptor, or automatically by the kernel if the process dies —
    /// no manual lock-file cleanup.
    ///
    /// Platforms without flock support fail closed: open throws rather than proceeding
    /// as an unlocked writer.
    ///
    /// - Throws: BlazeDBError.concurrentProcessAccessNotSupported on lock conflict or
    ///   when exclusive locking is unavailable on this platform
    /// - Throws: BlazeDBError.permissionDenied on non-conflict system errors
    /// - Precondition: `fileHandle` must already be open
    /// - Postcondition: on success, `isLocked` is true. After a throw the caller closes the handles.
    private func acquireExclusiveLock() throws {
        #if canImport(Darwin) || canImport(Glibc) || canImport(Android)
        let fd = fileHandle.fileDescriptor
        IOTraceSink.record(
            operation: "lock_attempt",
            path: fileURL.path,
            fd: fd,
            context: ["type": "LOCK_EX|LOCK_NB", "nonBlocking": "true"]
        )
        let result = flock(fd, LOCK_EX | LOCK_NB)
        
        if result != 0 {
            let errnoValue = errno
            IOTraceSink.record(
                operation: "lock_attempt",
                path: fileURL.path,
                fd: fd,
                resultCode: result,
                errnoValue: errnoValue,
                context: ["type": "LOCK_EX|LOCK_NB", "nonBlocking": "true"]
            )
            // Distinguish lock conflict from other errno values; only conflict maps to
            // concurrentProcessAccessNotSupported (portable: EWOULDBLOCK and EAGAIN).
            let isLockConflict = (errnoValue == EWOULDBLOCK) || (errnoValue == EAGAIN)
            
            guard isLockConflict else {
                throw BlazeDBError.permissionDenied(
                    operation: "acquire file lock",
                    path: fileURL.path
                )
            }
            
            throw BlazeDBError.concurrentProcessAccessNotSupported(
                operation: "open database",
                path: fileURL
            )
        }
        
        isLocked = true
        IOTraceSink.record(operation: "lock_acquired", path: fileURL.path, fd: fd, resultCode: result)
        BlazeLogger.debug("🔒 Acquired exclusive file lock on \(fileURL.lastPathComponent)")
        #else
        // Fail closed: never open as a writer without exclusive ownership enforcement.
        throw BlazeDBError.concurrentProcessAccessNotSupported(
            operation: "open database: exclusive file lock unavailable on this platform",
            path: fileURL
        )
        #endif
    }
    
    /// Explicit unlock for clean close. Kernel also drops the flock when the fd closes
    /// (including abrupt process death), which is what allows a later open to succeed.
    private func releaseLock() {
        guard isLocked else { return }
        
        #if canImport(Darwin) || canImport(Glibc) || canImport(Android)
        let fd = fileHandle.fileDescriptor
        let result = flock(fd, LOCK_UN)
        IOTraceSink.record(
            operation: "lock_released",
            path: fileURL.path,
            fd: fd,
            resultCode: result,
            errnoValue: result != 0 ? errno : nil
        )
        if result != 0 {
            // Log but don't throw - deinit cannot throw
            // Lock will be released by OS when file descriptor closes
            BlazeLogger.warn("⚠️ Failed to release file lock: \(String(cString: strerror(errno)))")
        }
        isLocked = false
        BlazeLogger.debug("🔓 Released file lock on \(fileURL.lastPathComponent)")
        #else
        // acquireExclusiveLock fails closed on platforms without flock, so isLocked
        // should never be true here. Keep the flag consistent if that invariant breaks.
        isLocked = false
        #endif
    }
    
    // MARK: - Stored pages

    /// The bytes of a page as committed: from memory while the main file may not have them yet.
    /// Nil when the page does not exist, short when the file ends within it. Call it on `queue`.
    internal func _storedPage(_ index: Int) throws -> Data? {
        if let image = uncheckpointedPageImages[index] { return image }
        let offset = off_t(index) * off_t(pageSize)
        guard offset < off_t(try fileSize()) else { return nil }
        // pread: atomic seek and read, safe for concurrent readers
        return try atomicRead(offset: offset, count: pageSize)
    }

    // MARK: - Atomic I/O (pread/pwrite)
    // These combine seek+read/write into a single atomic syscall.
    // No shared file offset — safe for concurrent readers without any lock.

    /// iOS refuses reads of a protected file while the device is locked.
    static func readFailure(_ operation: String, _ code: Int32, path: String) -> Error {
        if code == EPERM || code == EACCES {
            return BlazeDBError.permissionDenied(operation: "read the database", path: path)
        }
        return IOError.posix(
            operation: operation, path: path, errnoValue: code, nonBlockingLock: false, ownerHint: nil, traceSummaryPath: nil
        )
    }

    /// Read `count` bytes at `offset` using pread(). Thread-safe without locking.
    internal func atomicRead(offset: off_t, count: Int) throws -> Data {
        // The number of a closed descriptor can already belong to another file.
        try ensureOpenLocked()
        #if DEBUG
        if let code = Self.readFailureForTests() { throw Self.readFailure("pread", code, path: fileURL.path) }
        #endif
        var buffer = [UInt8](repeating: 0, count: count)
        let bytesRead = pread(fd, &buffer, count, offset)
        IOTraceSink.record(
            operation: "pread",
            path: fileURL.path,
            fd: fd,
            resultCode: Int32(bytesRead),
            errnoValue: bytesRead < 0 ? errno : nil,
            context: ["offset": "\(offset)", "count": "\(count)"]
        )
        if bytesRead < 0 {
            throw Self.readFailure("pread", errno, path: fileURL.path)
        }
        return Data(buffer.prefix(bytesRead))
    }

    /// Write `data` at `offset` using pwrite(). Caller must hold barrier.
    internal func atomicWrite(offset: off_t, data: Data) throws {
        try ensureOpenLocked()
        #if DEBUG
        try Self.mainFileWriteForTests?()
        #endif
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            let bytesWritten = pwrite(fd, baseAddress, data.count, offset)
            IOTraceSink.record(
                operation: "pwrite",
                path: fileURL.path,
                fd: fd,
                resultCode: Int32(bytesWritten),
                errnoValue: bytesWritten < 0 ? errno : nil,
                context: ["offset": "\(offset)", "count": "\(data.count)"]
            )
            if bytesWritten < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    let ownerHint = IOTraceSink.ownerHint(for: fileURL.path)
                    let summary = IOTraceSink.dumpTailSummary(
                        reason: "posix_eagain",
                        operation: "pwrite",
                        path: fileURL.path,
                        errnoValue: err
                    )
                    throw IOError.posix(
                        operation: "pwrite",
                        path: fileURL.path,
                        errnoValue: err,
                        nonBlockingLock: false,
                        ownerHint: ownerHint,
                        traceSummaryPath: summary?.path
                    )
                }
                throw NSError(domain: "PageStore", code: Int(err), userInfo: [
                    NSLocalizedDescriptionKey: "pwrite failed at offset \(offset): \(String(cString: strerror(err)))"
                ])
            }
            if bytesWritten != data.count {
                throw NSError(domain: "PageStore", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "pwrite short write: wrote \(bytesWritten) of \(data.count) bytes"
                ])
            }
        }
    }

    /// Get current file size using fstat(). No seek needed.
    internal func fileSize() throws -> Int {
        try ensureOpenLocked()
        var stat = stat()
        if fstat(fd, &stat) != 0 {
            throw Self.readFailure("fstat", errno, path: fileURL.path)
        }
        return Int(stat.st_size)
    }

    public func deletePage(index: Int) throws {
        try deletePages([index])
    }

    /// Empties a record's pages as one durable commit.
    internal func deletePages(_ indexes: [Int]) throws {
        guard !indexes.isEmpty else { return }
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(queue))
        #endif
        try queue.sync(flags: .barrier) {
            try ensureOpenLocked()
            let zeroed = Data(repeating: 0, count: pageSize)
            // The WAL may hold an older image of these pages. Checkpoint and replay would copy
            // it back, so the deleted record would return. Record the zeroed pages there too.
            if let wal, stagedPageImages.isEmpty {
                // Commit before anything else changes, here or in the main file. A crash then
                // leaves the whole record or none of it, and an error leaves the record in place.
                do {
                    for index in indexes { try wal.appendDeferred(pageIndex: index, data: zeroed) }
                } catch {
                    wal.abortPendingGroup()
                    throw error
                }
                try _commitWALGroupLocked(wal)
                _writeCommittedPagesLocked(indexes.map { (index: $0, buffer: zeroed) })
                BlazeLogger.trace("Pages \(indexes) deleted (zeroed)")
                return
            } else if let dm = durabilityManager {
                // Commits before the main file changes, or a crash would replay an older write of these pages.
                try _writeUnifiedPagesDurablyLocked(indexes.map { (index: $0, buffer: zeroed) }, dm: dm)
                BlazeLogger.trace("Pages \(indexes) deleted (zeroed)")
                return
            } else {
                // Part of a write that is still open; its caller commits both.
                for index in indexes { try _noteMainFilePageImageLocked(index: index, buffer: zeroed) }
            }
            for index in indexes {
                try atomicWrite(offset: off_t(index * pageSize), data: zeroed)
            }
            try _syncMainFileAfterCommitLocked()
            BlazeLogger.trace("Pages \(indexes) deleted (zeroed)")
        }
    }

    /// Whether the page holds nothing at all, in the log or in the file.
    internal func isEmptyPage(_ index: Int) throws -> Bool {
        func check() throws -> Bool {
            let page = try stagedPageImages[index] ?? uncheckpointedPageImages[index]
                ?? atomicRead(offset: off_t(index) * off_t(pageSize), count: pageSize)
            return page.count == pageSize && page.allSatisfy { $0 == 0 }
        }
        // While a large record is written, new pages are taken on this queue.
        return try DispatchQueue.getSpecific(key: queueKey) != nil ? check() : queue.sync(execute: check)
    }

    /// Records in the WAL that these pages no longer hold a record, without changing what
    /// readers see. The caller commits with `synchronize()`.
    internal func emptyPagesOnRecovery(_ indexes: [Int]) throws {
        try queue.sync(flags: .barrier) {
            try ensureOpenLocked()
            guard let wal else { return }
            for index in indexes {
                try wal.appendDeferred(pageIndex: index, data: Data(repeating: 0, count: pageSize))
                pagesEmptiedInWALOnly.insert(index)
            }
        }
    }

    // MARK: - Compatibility shims for tests (non-encrypted API names)
    @inline(__always)
    public func write(index: Int, data: Data) throws {
        try writePage(index: index, plaintext: data)
    }

    @inline(__always)
    public func read(index: Int) throws -> Data? {
        return try readPage(index: index)
    }
    
    // MARK: - Friendlier shims used by tests (append + unlabeled read)

    /// Appends a page to the end of the file and returns the assigned page index.
    @discardableResult
    public func write(_ data: Data) throws -> Int {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(queue))
        #endif
        return try queue.sync(flags: .barrier) {
            try ensureOpenLocked()
            // Pages that are only in the WAL count too. After a failed write or sync the file does not grow.
            let nextIndex = max(try self.fileSize() / pageSize, logicalPageCount)
            BlazeLogger.trace("Appending plaintext page at index \(nextIndex) with size \(data.count)")
            try _writePageLocked(index: nextIndex, plaintext: data)
            return nextIndex
        }
    }

    /// Unlabeled read overload for convenience.
    public func read(_ index: Int) throws -> Data? {
        return try read(index: index)
    }

    // Performs a write assuming the caller already holds the barrier on `queue`
    internal func _writePageLocked(index: Int, plaintext: Data) throws {
        BlazeLogger.trace("Writing encrypted page at index \(index) with size \(plaintext.count)")
        let buffer = try _encryptPageBuffer(plaintext: plaintext)
        try _writeEncryptedBufferDurablyLocked(index: index, buffer: buffer)
        BlazeLogger.trace("✅ Page \(index) encrypted and flushed to disk")
    }

    /// Encrypt plaintext into a full page-size buffer ready for WAL or pwrite.
    /// Does NOT write to disk or WAL — caller is responsible for both.
    /// Must be called under barrier on `queue`.
    internal func _encryptPageBuffer(plaintext: Data) throws -> Data {
        var buffer = Data()
        guard let magicBytes = "BZDB".data(using: .utf8) else {
            throw NSError(domain: "PageStore", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to encode page header magic"
            ])
        }
        buffer.append(magicBytes)

        #if BLAZEDB_BENCHMARK_NO_ENCRYPTION
        let totalSize = 9 + plaintext.count
        guard totalSize <= pageSize else {
            throw NSError(domain: "PageStore", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Page too large (max: \(pageSize - 9) bytes for plaintext benchmark mode)"
            ])
        }
        buffer.append(0x01)
        var length = UInt32(plaintext.count).bigEndian
        buffer.append(Data(bytes: &length, count: 4))
        buffer.append(contentsOf: plaintext)
        #else
        let nonce = AES.GCM.Nonce()
        let sealedBox = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
        let ciphertext = sealedBox.ciphertext
        let tag = sealedBox.tag

        let totalSize = 9 + 12 + 16 + ciphertext.count
        guard totalSize <= pageSize else {
            throw NSError(domain: "PageStore", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Page too large (max: \(pageSize - 37) bytes for encrypted data)"
            ])
        }
        buffer.append(0x02)
        var length = UInt32(plaintext.count).bigEndian
        buffer.append(Data(bytes: &length, count: 4))
        buffer.append(contentsOf: nonce)
        buffer.append(contentsOf: tag)
        buffer.append(contentsOf: ciphertext)
        #endif

        if buffer.count < pageSize {
            buffer.append(Data(repeating: 0, count: pageSize - buffer.count))
        }

        return buffer
    }

    /// pwrite an already-encrypted page buffer to the main file. No WAL, no fsync.
    /// Must be called under barrier on `queue`.
    internal func _writeEncryptedBuffer(index: Int, buffer: Data) throws {
        // A committed WAL image must not hide this write. Reads check those maps
        // before the file, and checkpoint would copy the older image back.
        pageCache.remove(index)
        stagedPageImages.removeValue(forKey: index)
        stagedPlaintext.removeValue(forKey: index)
        uncheckpointedPageImages.removeValue(forKey: index)
        uncheckpointedPlaintext.removeValue(forKey: index)
        let offset = off_t(index * pageSize)
        try atomicWrite(offset: offset, data: buffer)
    }

    /// Durability boundary: WAL (or unified commit) must be durable before the main-file
    /// page write. Crash between those steps recovers from WAL; the reverse order loses data.
    /// Must be called under barrier on `queue`.
    internal func _writeEncryptedBufferDurablyLocked(index: Int, buffer: Data) throws {
        if let dm = durabilityManager {
            return try _writeUnifiedPagesDurablyLocked([(index: index, buffer: buffer)], dm: dm)
        }

        if let wal = wal {
            try _restoreStagedWALPagesLocked()
            try wal.appendDeferred(pageIndex: index, data: buffer)
            try _commitWALGroupLocked(wal)
            _writeCommittedPagesLocked([(index: index, buffer: buffer)])
            return
        }
        try _writeEncryptedBuffer(index: index, buffer: buffer)
        try _syncMainFileAfterCommitLocked()
    }

    /// Commits the pages to the unified WAL as one transaction, then writes them to the main file.
    /// Must be called under barrier on `queue`.
    private func _writeUnifiedPagesDurablyLocked(_ pages: [(index: Int, buffer: Data)], dm: DurabilityManager) throws {
        try _logUnifiedPagesLocked(pages, dm: dm)
        try _writeCommittedUnifiedPagesLocked(adding: pages)
        try _syncMainFileAfterCommitLocked()
    }

    /// Commits the pages to the unified WAL as one transaction. The caller writes them to the main file.
    /// Must be called under barrier on `queue`.
    private func _logUnifiedPagesLocked(_ pages: [(index: Int, buffer: Data)], dm: DurabilityManager) throws {
        // Flush any staged unified batch before an immediate synchronized write so
        // commit ordering stays one writer timeline.
        try _commitPendingUnifiedAutoTransactionIfNeededLocked()
        try _writeCommittedUnifiedPagesLocked()

        let txID = UUID()
        try dm.appendBegin(transactionID: txID)
        for page in pages {
            guard page.index >= 0, page.index <= Int(UInt32.max) else {
                throw NSError(domain: "PageStore", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "Page index \(page.index) out of UInt32 range for WAL entry"
                ])
            }
            try dm.appendWrite(transactionID: txID, pageIndex: UInt32(page.index), data: page.buffer)
        }
        try dm.appendCommit(transactionID: txID)
    }

    /// Must be called under barrier on `queue`.
    internal func _commitPendingUnifiedAutoTransactionIfNeededLocked() throws {
        guard let dm = durabilityManager,
              pendingUnifiedAutoTransactionID != nil || !pendingUnifiedBufferedWrites.isEmpty else { return }
        let txID = try _unifiedAutoTransactionLocked(dm)
        // If this fails, the WAL does not hold the pages any more, and the next try has to append them again.
        pendingUnifiedAutoTransactionID = nil
        try dm.appendCommit(transactionID: txID)
        committedUnifiedWrites += pendingUnifiedBufferedWrites
        pendingUnifiedBufferedWrites.removeAll(keepingCapacity: false)
    }

    /// Call before a unified transaction whose commit failed is reported as rolled back.
    internal func makeUnifiedCutDurable() throws {
        try queue.sync(flags: .barrier) {
            do {
                try durabilityManager?.makeCutDurable()
            } catch {
                // The WAL does not hold the pages that wait for a commit any more. The next try appends them again.
                pendingUnifiedAutoTransactionID = nil
                throw error
            }
        }
    }

    /// The transaction that `writePageUnsynchronized` adds to. Begins it if there is none, with the pages that
    /// still wait for a commit.
    private func _unifiedAutoTransactionLocked(_ dm: DurabilityManager) throws -> UUID {
        if let existing = pendingUnifiedAutoTransactionID { return existing }
        let created = UUID()
        try dm.appendBegin(transactionID: created)
        for page in pendingUnifiedBufferedWrites {
            try dm.appendWrite(transactionID: created, pageIndex: UInt32(page.index), data: page.buffer)
        }
        pendingUnifiedAutoTransactionID = created
        return created
    }

    /// Writes committed pages to the main file, in commit order. If one fails, all stay listed for the next try.
    /// Must be called under barrier on `queue`.
    internal func _writeCommittedUnifiedPagesLocked(adding pages: [(index: Int, buffer: Data)] = []) throws {
        committedUnifiedWrites += pages
        guard committedUnifiedWrites.isEmpty == false else { return }
        // The WAL holds these pages, so their indexes are taken even if a write below fails.
        for entry in committedUnifiedWrites {
            logicalPageCount = max(logicalPageCount, entry.index + 1)
            pageCache.remove(entry.index)
            // Several pages show up together, so a write that fails below cannot leave a transaction half visible.
            // A single page that cannot be written keeps its old content until the next try.
            if committedUnifiedWrites.count > 1 { uncheckpointedPageImages[entry.index] = entry.buffer }
        }
        for entry in committedUnifiedWrites {
            try atomicWrite(offset: off_t(entry.index * pageSize), data: entry.buffer)
        }
        // Kept until the main file is synced.
        for entry in committedUnifiedWrites { uncheckpointedPageImages[entry.index] = entry.buffer }
        committedUnifiedWrites.removeAll(keepingCapacity: false)
    }

    /// Remember a raw page image that was just written to the main file.
    ///
    /// Overflow pages are not BZDB records, but they occupy page indexes that may
    /// already have an older WAL image. Checkpoint replays those images onto the
    /// main file. Without a newer image, that replay restores the previous record
    /// over the overflow page and the chain cannot be read.
    internal func _noteMainFilePageImageLocked(index: Int, buffer: Data) throws {
        guard buffer.count == pageSize else {
            throw NSError(domain: "PageStore", code: 4004, userInfo: [
                NSLocalizedDescriptionKey: "Page image for index \(index) is \(buffer.count) bytes, expected \(pageSize)"
            ])
        }
        pageCache.remove(index)
        stagedPlaintext.removeValue(forKey: index)
        uncheckpointedPlaintext.removeValue(forKey: index)

        if let wal = wal {
            try _restoreStagedWALPagesLocked()
            try wal.appendDeferred(pageIndex: index, data: buffer)
            stagedPageImages[index] = buffer
            // Replace a previously published image now. Checkpoint applies this map
            // after WAL replay, so an older image must not survive there.
            uncheckpointedPageImages[index] = buffer
            logicalPageCount = max(logicalPageCount, index + 1)
        } else if let dm = durabilityManager {
            let txID = try _unifiedAutoTransactionLocked(dm)
            guard index >= 0, index <= Int(UInt32.max) else {
                throw NSError(domain: "PageStore", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "Page index \(index) out of UInt32 range for WAL entry"
                ])
            }
            try dm.appendWrite(transactionID: txID, pageIndex: UInt32(index), data: buffer)
            pendingUnifiedBufferedWrites.append((index: index, buffer: buffer))
            logicalPageCount = max(logicalPageCount, index + 1)
        }
    }

    // Write without fsyncing (for batch operations)
    internal func _writePageLockedUnsynchronized(index: Int, plaintext: Data) throws {
        pageCache.remove(index)
        BlazeLogger.trace("Writing encrypted page at index \(index) with size \(plaintext.count)")

        let buffer = try WriteProfileCollector.measure("encrypt") {
            try _encryptPageBuffer(plaintext: plaintext)
        }

        // 📜 WAL: Append to Write-Ahead Log. The main file is updated at checkpoint,
        // close, or recovery — not on this commit path.
        if let wal = wal {
            try _restoreStagedWALPagesLocked()
            try wal.appendDeferred(pageIndex: index, data: buffer)
            stagedPageImages[index] = buffer
            stagedPlaintext[index] = plaintext
            logicalPageCount = max(logicalPageCount, index + 1)
            pageCache.set(index, data: plaintext)
            return
        } else if let dm = durabilityManager {
            // Unified mode: group unsynchronized writes in a single auto-transaction.
            // IMPORTANT: We stage main-file writes in memory and flush only after
            // a durable commit to preserve crash atomicity boundaries.
            let txID = try _unifiedAutoTransactionLocked(dm)
            guard index >= 0, index <= Int(UInt32.max) else {
                throw NSError(domain: "PageStore", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "Page index \(index) out of UInt32 range for WAL entry"
                ])
            }
            try dm.appendWrite(transactionID: txID, pageIndex: UInt32(index), data: buffer)
            pendingUnifiedBufferedWrites.append((index: index, buffer: buffer))
            return
        }

        let offset = off_t(index * pageSize)
        BlazeLogger.trace("Writing page at byte offset \(offset)")
        try WriteProfileCollector.measure("page.write") {
            try atomicWrite(offset: offset, data: buffer)
            WriteProfileCollector.addBytes(buffer.count)
            WriteProfileCollector.addSyscall(kind: .write)
        }
        mainFileNeedsSync = true
        logicalPageCount = max(logicalPageCount, index + 1)
    }

    public func writePage(index: Int, plaintext: Data) throws {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(queue))
        #endif
        try queue.sync(flags: .barrier) {
            try ensureOpenLocked()
            try _writePageLocked(index: index, plaintext: plaintext)
        }
    }
    
    /// Write a page without synchronizing to disk (for batch operations)
    /// ⚠️ Must call `synchronize()` after batch is complete!
    public func writePageUnsynchronized(index: Int, plaintext: Data) throws {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(queue))
        #endif
        try queue.sync(flags: .barrier) {
            try ensureOpenLocked()
            try _writePageLockedUnsynchronized(index: index, plaintext: plaintext)
        }
    }
    
    /// Flush all pending writes to disk
    public func synchronize() throws {
        try synchronize(committing: [])
    }

    /// Flushes all pending writes, and commits the pages of a transaction.
    ///
    /// If this throws, neither the log nor the store has kept the pages. The transaction can try again or drop them.
    /// Without a log there is no way back: some may be in the main file already.
    internal func synchronize(committing pages: [TransactionPage]) throws {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(queue))
        if Self.synchronizeFailureEnabledForTests() {
            throw NSError(
                domain: "PageStore.TestFault",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Forced synchronize() failure for tests"]
            )
        }
        #endif
        try queue.sync(flags: .barrier) {
            try ensureOpenLocked()
            if let dm = durabilityManager, !pages.isEmpty {
                let images = pages.map { (index: $0.index, buffer: $0.buffer) }
                try _logUnifiedPagesLocked(images, dm: dm)
                // The log has them now, so nothing that fails from here on makes the commit fail. Reads find the images.
                for page in images { uncheckpointedPageImages[page.index] = page.buffer }
                do {
                    try _writeCommittedUnifiedPagesLocked(adding: images)
                } catch {
                    BlazeLogger.warn("📜 The main file could not be written. The WAL holds what was committed: \(error.localizedDescription)")
                    return
                }
            } else {
                try _commitPendingUnifiedAutoTransactionIfNeededLocked()
                try _writeCommittedUnifiedPagesLocked()
            }
            // One flush covers the page records and the commit record.
            if let wal {
                try _restoreStagedWALPagesLocked()
                try _commitWALGroupLocked(wal, adding: pages)
            } else if durabilityManager == nil {
                for page in pages {
                    mainFileNeedsSync = true
                    try _writeEncryptedBuffer(index: page.index, buffer: page.buffer)
                }
            }
            if mainFileNeedsSync {
                try WriteProfileCollector.measure("page.fsync") {
                    try _syncMainFileAfterCommitLocked()
                    WriteProfileCollector.addSyscall(kind: .fsync)
                }
            }
        }
    }

    // MARK: - Back-compatibility shim for tests
    @inlinable
    public func writePage(index: Int, data: Data) throws {
        try writePage(index: index, plaintext: data)
    }

    public func readPage(index: Int) throws -> Data? {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(queue))
        #endif
        return try queue.sync { () throws -> Data? in
            try ensureOpenLocked()
            // Check cache first (MASSIVE speedup for repeated reads!)
            // Note: Cache stores decrypted data for maximum performance
            if let cached = pageCache.get(index) {
                return cached
            }
            if let staged = stagedPlaintext[index] {
                pageCache.set(index, data: staged)
                return staged
            }
            if let pending = uncheckpointedPlaintext[index] {
                pageCache.set(index, data: pending)
                return pending
            }

            guard var page = try _storedPage(index) else {
                BlazeLogger.warn("Offset out of range for page \(index) — returning nil")
                return nil
            }
            if page.count < pageSize {
                let padding = Data(repeating: 0, count: pageSize - page.count)
                page.append(padding)
            }

            if page.allSatisfy({ $0 == 0 }) {
                BlazeLogger.warn("Page \(index) empty after delete/rollback — returning nil")
                return nil
            }

            guard page.count >= 9 else {
                BlazeLogger.error("Throwing read error for page \(index) (too short for header+length)")
                throw NSError(domain: "PageStore", code: 2001, userInfo: [NSLocalizedDescriptionKey: "Invalid or empty page at index \(index)"])
            }

            // Validate header magic bytes
            let isValidHeader = page[0] == 0x42 && page[1] == 0x5A && page[2] == 0x44 && page[3] == 0x42
            if !isValidHeader {
                BlazeLogger.warn("Invalid header for page \(index) — returning nil")
                return nil
            }
            
            // Check version to determine format
            let version = page[4]
            
            // VERSION 0x01: Plaintext (backward compatibility)
            if version == 0x01 {
                // Read payload length from bytes 5-8 (UInt32, big-endian)
                let lengthBytes = page.subdata(in: 5..<9)
                let payloadLength = lengthBytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
                
                BlazeLogger.trace("Page \(index) plaintext, payload length: \(payloadLength) bytes")
                
                if payloadLength == 0 {
                    let empty = Data()
                    pageCache.set(index, data: empty)  // Cache empty result
                    return empty
                }
                
                guard payloadLength <= page.count - 9 else {
                    throw NSError(domain: "PageStore", code: 2002, userInfo: [NSLocalizedDescriptionKey: "Corrupt page length at index \(index)"])
                }
                
                let payload = page.subdata(in: 9..<(9 + Int(payloadLength)))
                pageCache.set(index, data: payload)  // Cache decrypted payload
                return payload
            }
            
            // VERSION 0x02: Encrypted (AES-GCM)
            else if version == 0x02 {
                // ✅ DECRYPT DATA
                // Read original plaintext length
                let lengthBytes = page.subdata(in: 5..<9)
                let plaintextLength = Int(lengthBytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
                
                // Extract nonce (12 bytes at offset 9)
                guard page.count >= 37 else {
                    throw NSError(domain: "PageStore", code: 3, userInfo: [NSLocalizedDescriptionKey: "Page too short for encrypted format"])
                }
                
                let nonceData = page.subdata(in: 9..<21)
                guard let nonce = try? AES.GCM.Nonce(data: nonceData) else {
                    throw NSError(domain: "PageStore", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid nonce for page \(index)"])
                }
                
                // Extract tag (16 bytes at offset 21)
                let tagData = page.subdata(in: 21..<37)
                
                // Extract ciphertext (starts at offset 37)
                // ✅ FIX: AES-GCM ciphertext is exactly plaintextLength (no padding needed)
                let ciphertextLength = plaintextLength
                let ciphertextEnd = min(37 + ciphertextLength, page.count)
                let ciphertext = page.subdata(in: 37..<ciphertextEnd)
                
                // Reconstruct sealed box
                guard let sealedBox = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tagData) else {
                    throw NSError(domain: "PageStore", code: 4, userInfo: [NSLocalizedDescriptionKey: "Corrupted encryption data for page \(index)"])
                }
                
                // Decrypt and authenticate
                let decrypted = try AES.GCM.open(sealedBox, using: key)
                
                // Cache the decrypted data for future reads (instant return!)
                pageCache.set(index, data: decrypted)
                
                BlazeLogger.trace("✅ Page \(index) decrypted: \(decrypted.count) bytes")
                return decrypted
            }
            
            // VERSION 0x03: Compressed page marker.
            // Compression APIs are conditionally compiled, so on unsupported platforms
            // this must fail with an explicit portability message.
            else if version == 0x03 {
                #if canImport(Compression)
                let decompressed = try _decodeCompressedPageV03(storedPage: page, index: index)
                pageCache.set(index, data: decompressed)
                return decompressed
                #else
                throw NSError(domain: "PageStore", code: 6, userInfo: [
                    NSLocalizedDescriptionKey: "Page \(index) uses compression (version 0x03) that is not available on this platform"
                ])
                #endif
            }
            
            // Unknown version
            else {
                BlazeLogger.error("Unsupported page version \(version) for page \(index)")
                throw NSError(domain: "PageStore", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unsupported page version: \(version)"])
            }
        }
    }

    // Returns (totalPages, orphanedPages, estimatedSize)
    public func getStorageStats() throws -> (totalPages: Int, orphanedPages: Int, estimatedSize: Int) {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(queue))
        #endif
        return try queue.sync {
            let currentFileSize = try self.fileSize()
            let totalPages = max(0, currentFileSize / pageSize)

            var orphanedPages = 0
            let magic = "BZDB".data(using: .utf8) ?? Data()
            // Match read() page versions: 0x01 plaintext, 0x02 encrypted, 0x03 compressed+encrypted.
            let validHeaders: [Data] = [0x01, 0x02, 0x03].map { magic + Data([$0]) }
            for i in 0..<totalPages {
                let header = try atomicRead(offset: off_t(i * pageSize), count: 5)
                if !validHeaders.contains(header) {
                    orphanedPages += 1
                }
            }
            return (totalPages, orphanedPages, currentFileSize)
        }
    }

    // MARK: - Compatibility aliases for tests
    public var url: URL { fileURL }

    /// Delete a page by zeroing it out (marks as deleted, can be reused)
    /// This is a safe operation that doesn't require exclusive access
    // MARK: - MVCC Support
    
    /// Get the next available page index for MVCC
    /// This calculates based on current file size
    public func nextAvailablePageIndex() throws -> Int {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(queue))
        #endif
        return try queue.sync {
            let filePages = max(0, (try self.fileSize()) / pageSize)
            return max(filePages, logicalPageCount)
        }
    }

    /// Takes the next page index, so that nobody else gets it. It stays taken when the page is never written.
    internal func reservePageIndex() throws -> Int {
        func take() throws -> Int {
            let index = max(try fileSize() / pageSize, logicalPageCount)
            logicalPageCount = index + 1
            return index
        }
        // While a large record is split, its overflow pages are taken on this queue, under the barrier.
        return try DispatchQueue.getSpecific(key: queueKey) != nil ? take() : queue.sync(flags: .barrier, execute: take)
    }
    
    // MARK: - The WAL in the catalog

    /// Call it once the catalog was read, before anything is written.
    /// - Parameters:
    ///   - afterRollback: The files are those of a savepoint, and the transaction goes on.
    ///   - makeRoom: saves the catalog on disk again, unchanged, see `CatalogLog`.
    internal func attachCatalog(at url: URL, afterRollback: Bool, makeRoom: @escaping () throws -> Void) throws {
        try queue.sync(flags: .barrier) {
            guard let wal else { return }
            // `init` checked this for a catalog in its usual place.
            if let log = CatalogLog.read(from: url), log.isNeeded, wal.id != log.id {
                throw BlazeDBError.incompleteLog(at: wal.logURL, "the write-ahead log is not the one the catalog needs")
            }
            wal.attach(toCatalog: url, afterRollback: afterRollback, makeRoom: makeRoom)
        }
    }

    /// Call it before the files are replaced. Something can keep this store for longer, for example a lazy query, and it
    /// must not change the new catalog when it closes.
    internal func detachFromCatalog() {
        queue.sync(flags: .barrier) { wal?.detachFromCatalog() }
    }

    /// Call it at the end of a transaction. See `undoneID` in the WAL.
    internal func forgetUndoneWAL() {
        queue.sync(flags: .barrier) { wal?.undoneID = nil }
    }

    /// Before the first record, which does this itself otherwise.
    internal func giveWALAnID() throws {
        try queue.sync(flags: .barrier) { try wal?.enterInCatalog() }
    }

    /// After a checkpoint, or on open: has the catalog note that it needs no WAL, and empties the WAL with its start. The
    /// other files are then a complete copy, until the next write. Does nothing while the WAL has records.
    internal func finishWAL(catalog url: URL) {
        queue.sync(flags: .barrier) {
            // Pages of an open MVCC transaction are in the WAL again after a checkpoint.
            guard !closed, let wal, wal.getStats().logFileSize == 0, stagedPageImages.isEmpty, recoveredCommits.isEmpty,
                  _noteWALUnusedLocked(catalog: url) else { return }
            do {
                try wal.clearCompletely()
            } catch {
                BlazeLogger.warn("The WAL is empty, but not its file: \(error.localizedDescription)")
            }
        }
    }

    /// Call it only when the catalog is saved, and everything in the WAL is in the main file and synced.
    /// - Returns: Whether the WAL may be emptied with its start. Otherwise the start has to stay, and nothing is lost.
    private func _noteWALUnusedLocked(catalog url: URL) -> Bool {
        // Or it says so already, and a kill or an error came before the log was emptied.
        guard let wal, let id = wal.id, CatalogLog.read(from: url) == (wal.isInCatalog ? .needed(id) : .unused(id)) else { return false }
        do {
            // Or a power loss could bring back an earlier catalog, which still needs the WAL.
            try BlazeAuthoritativeFileOps.syncFolder(of: url)
            try BlazeAuthoritativeFileOps.syncInOrder(fd)
            try CatalogLog.unused(id).write(to: url, makeRoom: {})
            return true
        } catch {
            if error is CatalogLog.NotSynced { wal.noteIsUncertain() }
            BlazeLogger.warn("The catalog still needs the WAL, whose start stays: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - WAL Checkpoint
    
    /// Checkpoint the WAL - sync main file and clear WAL
    /// Call this periodically or after batches of writes to limit WAL size
    public func checkpoint() throws {
        try queue.sync(flags: .barrier) {
            checkpointFailed = true
            try _commitPendingUnifiedAutoTransactionIfNeededLocked()
            try _writeCommittedUnifiedPagesLocked()
            if walMode == .legacy {
                _ = try _applyCommittedLegacyWALLocked()
            }
            try _makeUncheckpointedPagesDurableLocked()

            switch walMode {
            case .legacy:
                guard let wal = wal else { return }
                try wal.clear()
                pagesEmptiedInWALOnly.removeAll()
                recoveredCommits.removeAll()
                stagedPagesLeftWAL = !stagedPageImages.isEmpty
                try _restoreStagedWALPagesLocked()
            case .unified:
                guard let dm = durabilityManager else { return }
                try dm.checkpoint()
            }
            checkpointFailed = false
            BlazeLogger.debug("📜 WAL checkpoint complete")
        }
    }
    
    /// Get WAL statistics
    public func walStats() -> WALStats? {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return wal?.getStats() }
        return queue.sync { wal?.getStats() }
    }

    #if DEBUG
    /// Drop the process without checkpointing. The WAL is left for the next open.
    internal func simulateCrashForTests() {
        queue.sync(flags: .barrier) {
            guard !closed else { return }
            closeHandlesLocked()
        }
    }
    #endif

    /// Closes without saving. A normal close from `deinit` could replay or clear a log that another store owns, or that recovery just failed on.
    private func closeHandlesLocked() {
        wal?.close()
        try? durabilityManager?.close()
        releaseLock()
        fileHandle.compatClose()
        closed = true
    }

    public func close() {
        close(keepingWAL: false)
    }

    /// - Parameters:
    ///   - keepingWAL: True when the catalog could not be saved. The WAL is then the only
    ///     record of the latest changes, and the next open replays it.
    ///   - catalog: The saved catalog of this WAL. It notes that it needs the WAL no more.
    internal func close(keepingWAL: Bool, catalog: URL? = nil) {
        queue.sync(flags: .barrier) {
            guard !closed else { return }
            // An open that failed before it saved the recovered catalog ends here too.
            let keepingWAL = keepingWAL || (catalogOwnsWAL && !recoveredCommits.isEmpty)

            switch walMode {
            case .legacy:
                if let wal = wal {
                    var mainSyncSucceeded = false
                    do {
                        // The log may stay unreadable, so save what is in memory before reporting that.
                        let replayed = Result { try _applyCommittedLegacyWALLocked() }
                        try _makeUncheckpointedPagesDurableLocked()
                        try _syncMainFileLocked()
                        IOTraceSink.record(operation: "fsync_main", path: fileURL.path, fd: fd, resultCode: 0, context: ["phase": "close"])
                        _ = try replayed.get()
                        mainSyncSucceeded = true
                    } catch {
                        IOTraceSink.record(operation: "fsync_main", path: fileURL.path, fd: fd, resultCode: -1, errnoValue: errno, context: ["phase": "close"])
                        BlazeLogger.error("📜 Close fsync failed; preserving WAL: \(RecoveryError.closeFsyncFailed(underlying: error).localizedDescription)")
                    }

                    if keepingWAL {
                        BlazeLogger.warn("📜 WAL preserved because the catalog was not saved")
                    } else if mainSyncSucceeded {
                        do {
                            if let catalog, _noteWALUnusedLocked(catalog: catalog) { try wal.clearCompletely() } else { try wal.clear() }
                        } catch {
                            BlazeLogger.error("📜 WAL clear failed during close: \(error.localizedDescription)")
                        }
                    } else {
                        BlazeLogger.warn("📜 WAL preserved because close fsync did not succeed")
                    }
                    wal.close()
                }

            case .unified:
                if let dm = durabilityManager {
                    do {
                        try _commitPendingUnifiedAutoTransactionIfNeededLocked()
                    } catch {
                        BlazeLogger.error("📜 Failed to commit pending unified auto-transaction during close: \(error.localizedDescription)")
                    }
                    var mainSyncSucceeded = false
                    do {
                        try _writeCommittedUnifiedPagesLocked()
                        try _applyUncheckpointedPagesLocked()
                        try _syncMainFileLocked()
                        IOTraceSink.record(operation: "fsync_main", path: fileURL.path, fd: fd, resultCode: 0, context: ["phase": "close"])
                        mainSyncSucceeded = true
                    } catch {
                        IOTraceSink.record(operation: "fsync_main", path: fileURL.path, fd: fd, resultCode: -1, errnoValue: errno, context: ["phase": "close"])
                        BlazeLogger.error("📜 Close could not write or sync the main file; preserving WAL: \(error.localizedDescription)")
                    }

                    if mainSyncSucceeded {
                        do {
                            try dm.checkpoint()
                        } catch {
                            BlazeLogger.error("📜 WAL checkpoint failed during close: \(error.localizedDescription)")
                        }
                    } else {
                        BlazeLogger.warn("📜 WAL preserved because the main file is not up to date")
                    }
                    try? dm.close()
                }
            }

            // Keep ownership until final fsync so a racing reopen cannot observe a
            // half-closed writer; then release flock and close the descriptor.
            try? fileHandle.compatSynchronize()
            IOTraceSink.record(operation: "fsync_main", path: fileURL.path, fd: fd, resultCode: 0, context: ["phase": "close_final"])

            releaseLock()
            fileHandle.compatClose()
            IOTraceSink.record(operation: "close_handle", path: fileURL.path, fd: fd, resultCode: 0)
            closed = true
        }
    }
    
    deinit {
        close()
    }
}
