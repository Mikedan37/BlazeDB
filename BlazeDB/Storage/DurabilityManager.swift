import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

/// Owns WAL file I/O, monotonic LSN allocation, and checkpoint metadata.
///
/// Replay policy:
/// - Uncommitted transaction on recovery → discarded (no .commit record)
/// - Committed transaction after crash before page flush → replayed by RecoveryManager
/// - Unreadable end of the WAL, with no intact entry behind it → ignored if one unfinished write can be that long
/// - A longer one can have held confirmed writes → hard failure (BlazeDBError.corruptedData)
/// - Unreadable entry with an intact one behind it → hard failure (WALError.midLogCorruption)
/// - No committed write in the WAL → PageStore empties it on open
/// - Anything ignored at the end of the WAL → PageStore keeps that WAL under another name on open, and starts a new one
public final class DurabilityManager: @unchecked Sendable {

    // MARK: - State

    private var _currentLSN: UInt64 = 0
    private var _lastCheckpointLSN: UInt64 = 0
    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private let walURL: URL

    /// Minimum entry size: header (37) + trailer (4) = 41 bytes, with zero-length payload.
    private static let minEntrySize: Int = WALEntry.headerSize + WALEntry.trailerSize
    /// The size of a page, and of a block of the disk.
    private static let blockSize: Int = 4096

    // MARK: - Checkpoint thresholds

    public var checkpointEntryThreshold: Int = 10_000
    public var checkpointSizeThreshold: Int64 = 64 * 1024 * 1024
    private var entriesSinceCheckpoint: Int = 0
    /// End of the last entry that a sync covered. A sync that fails cuts the WAL off here.
    private var durableOffset: off_t = 0
    /// Entries were cut off the WAL, but no sync has made that durable yet.
    private var cutNeedsSync = false

    // MARK: - Init

    /// Create or open a WAL file. Scans existing entries to recover LSN state.
    /// Also reads the sibling `.wal-meta` file to recover `lastCheckpointLSN`.
    public init(walURL: URL) throws {
        self.walURL = walURL

        fileHandle = try openFile()

        // Recover lastCheckpointLSN from .wal-meta sibling file
        let metaURL = Self.metaURL(for: walURL)
        if let metaData = try? Data(contentsOf: metaURL), metaData.count >= 8 {
            _lastCheckpointLSN = metaData.withUnsafeBytes { buf in
                buf.loadUnaligned(fromByteOffset: 0, as: UInt64.self).littleEndian
            }
            _currentLSN = _lastCheckpointLSN
        }

        // Scan existing WAL entries to find the highest LSN
        let entries = try Self.scanEntries(from: walURL)
        if let lastEntry = entries.last {
            _currentLSN = lastEntry.lsn
        }
        entriesSinceCheckpoint = entries.count
    }

    /// Opens the file at `walURL`, and creates it if it does not exist.
    private func openFile() throws -> FileHandle {
        // Create file if it doesn't exist (owner-only on POSIX, #357).
        // Do not chmod existing WALs — preserve prior deployment modes.
        if !FileManager.default.fileExists(atPath: walURL.path) {
            _ = SecureFileAttributes.createOwnerOnlyFile(at: walURL)
        }

        let handle = try FileHandle(forUpdating: walURL)
        durableOffset = lseek(handle.fileDescriptor, 0, SEEK_END)
        return handle
    }

    // MARK: - Append methods

    /// Append a `.begin` entry. No fsync (buffered to kernel).
    @discardableResult
    public func appendBegin(transactionID: UUID) throws -> UInt64 {
        try appendEntry(operation: .begin, transactionID: transactionID, pageIndex: 0, payload: Data())
    }

    /// Append a `.write` entry. No fsync (buffered to kernel).
    @discardableResult
    public func appendWrite(transactionID: UUID, pageIndex: UInt32, data: Data) throws -> UInt64 {
        try appendEntry(operation: .write, transactionID: transactionID, pageIndex: pageIndex, payload: data)
    }

    /// Append a `.delete` entry. No fsync (buffered to kernel).
    @discardableResult
    public func appendDelete(transactionID: UUID, pageIndex: UInt32) throws -> UInt64 {
        try appendEntry(operation: .delete, transactionID: transactionID, pageIndex: pageIndex, payload: Data())
    }

    /// Append a `.commit` entry. FSYNC HERE — this is the durability guarantee.
    ///
    /// If the sync fails, every entry since the last good sync is cut off the WAL. To try again, append the
    /// writes of the transaction again too.
    @discardableResult
    public func appendCommit(transactionID: UUID) throws -> UInt64 {
        try appendEntry(operation: .commit, transactionID: transactionID, pageIndex: 0, payload: Data())
    }

    /// Append an `.abort` entry. No fsync: recovery leaves out a transaction without a `.commit` entry anyway.
    /// A failed fsync here would cut off entries of other transactions that still wait for their commit.
    @discardableResult
    public func appendAbort(transactionID: UUID) throws -> UInt64 {
        try appendEntry(operation: .abort, transactionID: transactionID, pageIndex: 0, payload: Data())
    }

    /// Call before a transaction whose commit failed is reported as rolled back. Its commit entry can have reached
    /// the disk although the sync failed, and until the cut is synced, a power loss brings it back.
    internal func makeCutDurable() throws {
        lock.lock()
        defer { lock.unlock() }
        guard cutNeedsSync else { return }
        guard let fh = fileHandle else {
            throw WALError.recoveryFailed(
                "The WAL could not be cut off after a failed commit. It is not known whether the transaction counts until the store is opened again"
            )
        }
        do {
            try Self.synchronize(fh)
        } catch {
            // The system may have dropped entries that still wait for their commit, and the sync of that commit would
            // report success without them. Cut them off, so that they have to be appended again.
            takeBackEntry(at: durableOffset, in: fh)
            throw error
        }
        cutNeedsSync = false
    }

    // MARK: - Core append

    /// Central append path. Locks, increments LSN, serializes, writes, and optionally fsyncs.
    ///
    /// Fsync is performed ONLY for `.commit` and `.checkpoint` operations.
    /// Begin/write/delete go to kernel buffers without fsync. If a crash happens
    /// mid-transaction, the incomplete transaction has no .commit record and recovery
    /// discards it. This is the batch commit optimization.
    private func appendEntry(
        operation: WALOperation,
        transactionID: UUID,
        pageIndex: UInt32,
        payload: Data
    ) throws -> UInt64 {
        lock.lock()
        defer { lock.unlock() }

        guard let fh = fileHandle else {
            throw WALError.recoveryFailed("WAL file handle is closed")
        }

        // Increment LSN — strictly monotonically increasing
        _currentLSN += 1
        let newLSN = _currentLSN

        let entry = WALEntry(
            lsn: newLSN,
            transactionID: transactionID,
            operation: operation,
            pageIndex: pageIndex,
            payload: payload
        )

        let data = entry.serialize()

        // Append with positional write to avoid mutating shared file offset state.
        let fd = fh.fileDescriptor
        var st = stat()
        if fstat(fd, &st) != 0 {
            throw WALError.recoveryFailed("fstat failed while appending WAL entry")
        }
        let appendOffset = off_t(st.st_size)

        let written = data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return -1 }
            return pwrite(fd, base, data.count, appendOffset)
        }
        guard written == data.count else {
            // Recovery cannot read past a piece of an entry.
            takeBackEntry(at: appendOffset, in: fh)
            throw WALError.recoveryFailed("pwrite failed while appending WAL entry")
        }

        // Fsync only on commit or checkpoint
        if operation == .commit || operation == .checkpoint {
            do {
                try Self.synchronize(fh)
            } catch {
                // The caller will report a failure, so recovery must not find the record either. The system may
                // have dropped the entries before it too, and a second sync would report success without them.
                takeBackEntry(at: durableOffset, in: fh)
                cutNeedsSync = true
                throw error
            }
            durableOffset = appendOffset + off_t(data.count)
            cutNeedsSync = false
        }

        entriesSinceCheckpoint += 1

        return newLSN
    }

    /// Cuts the WAL off at `offset`. Caller must hold `lock`.
    private func takeBackEntry(at offset: off_t, in fh: FileHandle) {
        #if DEBUG
        let cut = Self.cutFailsForTests ? -1 : ftruncate(fh.fileDescriptor, offset)
        #else
        let cut = ftruncate(fh.fileDescriptor, offset)
        #endif
        // If it cannot be taken back, stop using this WAL: the outcome is open until the next recovery.
        if cut != 0 {
            fileHandle = nil
            try? fh.close()
        }
    }

    // MARK: - Read

    /// Read all valid entries from the WAL file.
    public func readAllEntries() throws -> [WALEntry] {
        try Self.scanEntries(from: walURL)
    }

    /// Reads the WAL for a recovery. Call it on open, with the lock on the database file.
    ///
    /// It opens the file again, so it does not matter whether `init` ran before that lock. Until the lock, another
    /// process can have renamed the file that `init` opened, and what is written there would be lost.
    internal func readForRecovery() throws -> WALScan {
        lock.lock()
        defer { lock.unlock() }
        fileHandle?.compatClose()
        fileHandle = nil
        fileHandle = try openFile()
        return try Self.scan(walURL)
    }

    // MARK: - Scanner

    /// The intact entries of a WAL, and the number of bytes behind them that were left out.
    internal struct WALScan {
        var entries: [WALEntry] = []
        var bytesLeftOut = 0
    }

    /// Static scanner that reads WAL file data and parses entries sequentially.
    ///
    /// Handles:
    /// - Empty file → return `[]`
    /// - Valid entries → collect in array
    /// - An entry fails, and fewer than 2 * minEntrySize bytes are left → stop, return what we have
    /// - An entry fails, and an intact one lies at or behind its position → throw `WALError.midLogCorruption`.
    ///   An entry whose LSN does not increase is intact, so it is refused here too.
    /// - An entry fails, no intact one follows, and the rest is longer than one write → throw `BlazeDBError.corruptedData`
    /// - An entry fails, and no intact one follows → the unfinished end of a crash: stop, return what we have
    /// - A log of the legacy mode → throw `WALError.midLogCorruption`
    ///
    /// If the disk loses the last confirmed write, or cuts the log short, that looks like an unfinished end, and what is
    /// missing is left out, however many confirmed writes it held. A log that is cut off exactly between two entries
    /// shows no damage at all.
    public static func scanEntries(from url: URL) throws -> [WALEntry] {
        try scan(url).entries
    }

    /// `scanEntries(from:)`, and how much it left out.
    private static func scan(_ url: URL) throws -> WALScan {
        let data = try Data(contentsOf: url)
        if data.isEmpty { return WALScan() }

        var entries: [WALEntry] = []
        var offset = data.startIndex
        var lastLSN: UInt64 = 0

        while offset < data.endIndex {
            do {
                let (entry, nextOffset) = try WALEntry.readNext(from: data, at: offset)

                // Verify LSN monotonicity
                if entry.lsn <= lastLSN && lastLSN > 0 {
                    throw WALError.midLogCorruption
                }
                lastLSN = entry.lsn

                entries.append(entry)
                offset = nextOffset
            } catch {
                // How much data remains after this failed parse?
                let remaining = data.endIndex - offset
                if remaining < 2 * minEntrySize {
                    // Torn trailing entry — tolerate it
                    break
                }
                // A log of the legacy mode has no entry of this format, but it can hold confirmed writes.
                if WriteAheadLog.isLog(data) || containsIntactEntry(in: data, from: offset) {
                    throw WALError.midLogCorruption
                }
                let isInTransaction = entries.last.map { $0.operation != .commit } ?? false
                // The disk can note the length of an unfinished write up to the end of any block, so a length like that
                // says nothing. Lost confirmed writes are then left out too.
                if data.count % blockSize != 0, isLongerThanOneWrite(remaining, isInTransaction: isInTransaction) {
                    throw BlazeDBError.corruptedData(
                        location: url.path,
                        reason: "The log cannot be read from byte \(offset) on (\(remaining) bytes). That is more than one unfinished write, so confirmed writes may be missing. The log was not changed. It can also hold confirmed writes in front of that byte that the data file does not have. If you move the log away, the store opens without them, so keep it"
                    )
                }
                BlazeLogger.warn("WAL scan: unfinished end at offset \(offset), \(remaining) bytes left out")
                break
            }
        }

        return WALScan(entries: entries, bytesLeftOut: data.endIndex - offset)
    }

    /// Whether an unreadable end of the log is longer than one unfinished write can be.
    ///
    /// Only the number of short entries (all but page entries) tells. Nothing is appended behind a commit before its
    /// sync returned, so an unfinished write has a BEGIN, any number of pages and at most one COMMIT. Two confirmed
    /// writes have at least four short entries. Three can be an unfinished write behind the BEGIN and pages of one that
    /// `abortUncommittedWALGroup()` gave up, so they are not refused, although the last confirmed write and a waiting
    /// page look the same.
    ///
    /// The length is not always right:
    /// - 4,137 short entries are as long as 41 page entries, so for example 2,069 or 2,070 lost writes look
    ///   like one.
    /// - Two or more writes that were given up can be refused together with an unfinished one behind them, if all of
    ///   them are unreadable. So are a few lengths that end within a page entry.
    /// - DELETE and ABORT entries are short too. Only `BlazeTransaction` writes them, and no code of the library uses it.
    ///
    /// - Parameter isInTransaction: The last intact entry is not a COMMIT, so a BEGIN in front of the end belongs to it.
    private static func isLongerThanOneWrite(_ length: Int, isInTransaction: Bool) -> Bool {
        let pageEntrySize = minEntrySize + blockSize
        for pages in stride(from: length / pageEntrySize, through: 1, by: -1) {
            let rest = length - pages * pageEntrySize
            guard rest % minEntrySize == 0 else { continue }
            let shortEntries = rest / minEntrySize
            return shortEntries + (isInTransaction ? 1 : 0) >= 4 && shortEntries <= 2 * pages + 2
        }
        return false
    }

    /// Searches every position, because a damaged length field hides where the next entry starts.
    private static func containsIntactEntry(in data: Data, from offset: Int) -> Bool {
        let magic = Data(WALEntry.magic)
        var position = offset
        while let found = data.range(of: magic, in: position..<data.endIndex) {
            if (try? WALEntry.readNext(from: data, at: found.lowerBound)) != nil { return true }
            position = found.lowerBound + 1
        }
        return false
    }

    // MARK: - Checkpoint

    /// Persist `_currentLSN` to a sibling `.wal-meta` file, then truncate the WAL to 0.
    ///
    /// The checkpoint does NOT write a checkpoint record into the WAL being truncated —
    /// it would be immediately destroyed. The LSN is persisted to a sibling `.wal-meta` file instead.
    public func checkpoint() throws {
        try checkpoint(keepingLog: false)
    }

    /// - Parameter keepingLog: Rename the WAL and start a new one, instead of truncating it.
    internal func checkpoint(keepingLog: Bool) throws {
        lock.lock()
        defer { lock.unlock() }

        guard let fh = fileHandle else {
            throw WALError.recoveryFailed("WAL file handle is closed")
        }

        let checkpointLSN = _currentLSN

        // Persist checkpoint LSN to .wal-meta (8 bytes, UInt64 LE)
        var lsnLE = checkpointLSN.littleEndian
        let metaData = Data(bytes: &lsnLE, count: 8)
        let metaURL = Self.metaURL(for: walURL)
        try metaData.write(to: metaURL, options: .atomic)
        if let metaFH = FileHandle(forWritingAtPath: metaURL.path) {
            do {
                try metaFH.synchronize()
                try metaFH.close()
            } catch {
                BlazeLogger.warn("DurabilityManager.checkpoint: could not fsync/close wal-meta handle at \(metaURL.path): \(error.localizedDescription)")
            }
        }
        try Self.fsyncDirectory(at: metaURL.deletingLastPathComponent())

        try keepingLog ? startNewLog(keeping: fh) : truncateToZero(fh)

        _lastCheckpointLSN = checkpointLSN
    }

    /// Empties a WAL without a committed write. Call it on open, with the lock on the database file.
    ///
    /// The next commit would land behind what a crash left, and a scan could not read past an unfinished entry.
    /// Unlike `checkpoint()`, this writes no `.wal-meta`, so it also works on a full disk.
    ///
    /// - Parameter keepingLog: Rename the WAL and start a new one, instead of truncating it.
    internal func discardUncommittedEntries(keepingLog: Bool) throws {
        lock.lock()
        defer { lock.unlock() }

        guard let fh = fileHandle else {
            throw WALError.recoveryFailed("WAL file handle is closed")
        }
        guard lseek(fh.fileDescriptor, 0, SEEK_END) != 0 else { return }
        try keepingLog ? startNewLog(keeping: fh) : truncateToZero(fh)
    }

    /// Renames the WAL to the first free `<name>.wal-kept-<n>` and starts an empty one. Caller must hold `lock`, and
    /// the lock on the database file.
    ///
    /// It is not a copy, because a full disk has no room for one. The library never deletes a kept file. If the
    /// rename or a later step throws, the WAL cannot be used until the store is opened again. That works with and
    /// without a file at `walURL`.
    private func startNewLog(keeping fh: FileHandle) throws {
        try Self.synchronize(fh)
        var old = stat()
        guard fstat(fh.fileDescriptor, &old) == 0 else {
            throw WALError.recoveryFailed("fstat failed while setting the damaged WAL aside")
        }
        let base = walURL.deletingPathExtension()
        var number = 1
        while FileManager.default.fileExists(atPath: base.appendingPathExtension("wal-kept-\(number)").path) { number += 1 }
        let kept = base.appendingPathExtension("wal-kept-\(number)")

        fileHandle = nil
        fh.compatClose()
        durableOffset = 0
        cutNeedsSync = false
        entriesSinceCheckpoint = 0
        #if DEBUG
        let renamed = Self.renameFailsForTests ? -1 : rename(walURL.path, kept.path)
        #else
        let renamed = rename(walURL.path, kept.path)
        #endif
        guard renamed == 0 else {
            throw WALError.recoveryFailed("could not set the damaged WAL aside: \(String(cString: strerror(errno))) (\(walURL.path))")
        }
        BlazeLogger.warn("The end of the WAL could not be read and is left out. Confirmed writes can be missing. The WAL is kept as \(kept.path)")

        let new = try openFile()
        guard fchmod(new.fileDescriptor, old.st_mode & 0o777) == 0 else {
            throw WALError.recoveryFailed("could not set the permissions of the new WAL: \(String(cString: strerror(errno)))")
        }
        try Self.fsyncDirectory(at: walURL.deletingLastPathComponent())
        fileHandle = new
    }

    /// Caller must hold `lock`.
    private func truncateToZero(_ fh: FileHandle) throws {
        guard ftruncate(fh.fileDescriptor, 0) == 0 else {
            throw WALError.recoveryFailed("could not truncate the WAL: \(String(cString: strerror(errno)))")
        }
        durableOffset = 0
        try Self.synchronize(fh)
        cutNeedsSync = false
        entriesSinceCheckpoint = 0
    }

    // MARK: - Properties

    /// True if entry count or file size exceeds checkpoint thresholds.
    public var shouldCheckpoint: Bool {
        lock.lock()
        defer { lock.unlock() }

        if entriesSinceCheckpoint >= checkpointEntryThreshold {
            return true
        }

        if let fh = fileHandle {
            var st = stat()
            if fstat(fh.fileDescriptor, &st) == 0 {
                let size = Int64(st.st_size)
                if size >= checkpointSizeThreshold {
                    return true
                }
            }
        }

        return false
    }

    /// Thread-safe current LSN getter.
    public var currentLSN: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _currentLSN
    }

    /// Thread-safe last checkpoint LSN getter.
    public var lastCheckpointLSN: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _lastCheckpointLSN
    }

    // MARK: - Sync

    /// Force fsync on the WAL file.
    /// Used by PageStore for standalone writes (outside a transaction) where
    /// there is no commit record to trigger the fsync.
    public func sync() {
        lock.lock()
        defer { lock.unlock() }
        guard let fileHandle else { return }
        do {
            try Self.synchronize(fileHandle)
            durableOffset = lseek(fileHandle.fileDescriptor, 0, SEEK_END)
        } catch {
            BlazeLogger.error("DurabilityManager.sync failed, the WAL may not be durable: \(error)")
        }
    }

    // MARK: - Close

    /// Close the WAL file handle.
    public func close() throws {
        lock.lock()
        defer { lock.unlock() }
        if let fh = fileHandle {
            if #available(iOS 13.4, macOS 10.15.4, *) {
                try fh.close()
            } else {
                fh.closeFile()
            }
        }
        fileHandle = nil
    }

    // MARK: - Helpers

    private static func synchronize(_ handle: FileHandle) throws {
        #if DEBUG
        if syncFailureLock.withLock({ syncFailureForTests }) {
            throw WALError.recoveryFailed("fsync failed (injected)")
        }
        #endif
        try handle.compatSynchronize()
    }

    #if DEBUG
    private static let syncFailureLock = NSLock()
    nonisolated(unsafe) private static var syncFailureForTests = false
    /// Test-only: entries cannot be cut off the WAL.
    nonisolated(unsafe) static var cutFailsForTests = false
    /// Test-only: a damaged WAL cannot be renamed.
    nonisolated(unsafe) static var renameFailsForTests = false

    /// Test-only: every WAL fsync fails.
    static func _setSyncFailureForTests(_ enabled: Bool) {
        syncFailureLock.withLock { syncFailureForTests = enabled }
    }
    #endif

    private static func metaURL(for walURL: URL) -> URL {
        walURL.deletingPathExtension().appendingPathExtension("wal-meta")
    }

    static func fsyncDirectory(at url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw WALError.recoveryFailed("Failed to open directory for fsync")
        }
        defer {
            #if canImport(Darwin)
            _ = Darwin.close(fd)
            #elseif canImport(Glibc)
            _ = Glibc.close(fd)
            #elseif canImport(Android)
            _ = Android.close(fd)
            #endif
        }
        if fsync(fd) != 0 {
            throw WALError.recoveryFailed("Directory fsync failed for WAL metadata")
        }
    }
}
