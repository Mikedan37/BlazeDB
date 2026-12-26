//
//  WriteAheadLog.swift
//  BlazeDB
//
//  Write-Ahead Log providing crash-safety for page writes.
//
//  V1.5 rewrite: framed entries with CRC32, fsync on every append, replay on open.
//
//  Page record:
//    [magic 4B "WALE"] [pageIndex UInt32 LE] [dataLen UInt32 LE] [crc32 UInt32 LE] [data …]
//  Commit record (20 bytes), written after the page records it covers:
//    [magic 4B "WALC"] [txnId UInt32 LE] [pageCount UInt32 LE] [chainCRC UInt32 LE] [recordCRC UInt32 LE]
//  chainCRC is the CRC32 of those page records' on-disk bytes, in order.
//  recordCRC is the CRC32 of the first 16 bytes of the commit record.
//  Recovery applies a group only when its commit record is complete and matches.
//
//  A log that belongs to a catalog begins with two blocks of 4096 bytes, and its records follow them:
//    Block 0, written once: a page record that cannot be one (page 0xFFFFFFFF, 32 bytes of data):
//      [log id 16B] [format version UInt32 LE] [zeros 12B]
//    Block 1, written again after every synced commit:
//      [magic 4B "WALM"] [log id 16B] [confirmed UInt64 LE] [crc32 of the 28 bytes before it, UInt32 LE]
//  `confirmed` is the offset up to which every write was confirmed. See `CatalogLog` for what they are for.
//  Versions 2.7.1 to 2.8.2 refuse such a log, because of the length of the record in block 0, and change nothing.
//
//  Created by Michael Danylchuk.
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

// MARK: - WAL Entry Format

/// On-disk WAL entry header (16 bytes)
///
/// Layout:
///   [0..3]   magic    "WALE" (0x57414C45)
///   [4..7]   pageIndex  UInt32 little-endian
///   [8..11]  dataLen    UInt32 little-endian
///   [12..15] crc32      UInt32 little-endian (CRC of the *data* bytes only)
private let walEntryMagic: UInt32 = 0x57414C45  // "WALE" in ASCII (big-endian reading)
private let walCommitMagic: UInt32 = 0x57414C43  // "WALC" in ASCII (big-endian reading)
private let walMarkMagic: UInt32 = 0x57414C4D  // "WALM" in ASCII (big-endian reading)
private let walEntryHeaderSize = 16
private let walCommitRecordSize = 20
/// File systems write whole blocks. Larger ones are multiples of this. A page has the same size.
private let walBlockSize = 4096

// MARK: - WriteAheadLog

/// Synchronous, crash-safe Write-Ahead Log.
///
/// Design:
///  - `append()` writes a framed entry and fsyncs (immediate durability).
///  - `appendDeferred()` + `sync()` batch multiple entries with one fsync (caller must sync before commit returns).
///  - On open, `replay()` reads all valid entries and returns them for the caller
///    to apply to the PageStore.
///  - After the caller confirms all entries are applied (and the main file is fsynced),
///    call `clear()` to truncate the WAL. Clearing earlier can hide recoverable commits.
///  - NOT an actor: all callers must serialize externally (PageStore's barrier queue).
///  - This type does not take the DB file flock; PageStore owns process exclusivity.
internal final class WriteAheadLog: @unchecked Sendable {
    let logURL: URL
    private var fd: Int32 = -1
    private var currentOffset: off_t = 0  // tracks append position
    private var needsFsync = false
    /// On-disk bytes of page records not yet covered by a commit record.
    private var openGroupRaw: [Data] = []
    private var nextTransactionID: UInt32 = 1
    /// End of the last commit that was synced. A failed or abandoned group is cut off here.
    private var durableOffset: off_t = 0
    /// A group whose sync failed could not be cut off. Nothing may be added, confirmed or read behind it.
    private var hasFailedTail = false
    /// A commit record was written, and no sync since then has worked. It can be on the disk nevertheless.
    private var hasUncertainCommit = false
    /// End of the last complete commit that `replayCommits` found.
    private var committedEnd: off_t = 0

    /// Set in the transaction id of commits written by versions that also log deletes. Older
    /// versions ignore the id, and their commits lack this bit: a WAL of theirs can hold a record
    /// that was deleted later, so it cannot be used to extend the catalog.
    private static let logsDeletes: UInt32 = 0x8000_0000

    /// Fixed size of a commit record. Tests use this to locate records.
    internal static let commitRecordSize = 20

    /// Length of the two blocks in front of the records of a log that belongs to a catalog.
    static let startSize = 2 * walBlockSize

    /// Block 0 and 1, see the top of this file.
    private struct Start {
        let id: UUID
        /// Nil when block 1 cannot be read. Writing it can be interrupted, and that must not cost the whole log.
        var confirmed: off_t?
    }
    private var start: Start?
    /// Where the first record is.
    private var firstRecord: off_t { start == nil ? 0 : off_t(Self.startSize) }
    /// The id of this log, when it belongs to a catalog.
    var id: UUID? { start?.id }

    /// The catalog this log belongs to. `makeRoom` saves the catalog of an older version again, see `CatalogLog`.
    private var catalog: (url: URL, makeRoom: () throws -> Void)?
    /// Whether the catalog on disk says that it needs this log.
    private(set) var isInCatalog = false
    /// The catalog on disk may say so, because only the sync of the note failed.
    private var mayBeInCatalog = false
    /// The id for the log after a rollback to a savepoint. It goes on for the one that was removed, because the copy that
    /// takes back the whole transaction names that one. Nil after the transaction: the writes in later logs are not undone.
    var undoneID: UUID?

    /// Open (or create) the WAL file.
    init(logURL: URL) throws {
        self.logURL = logURL
        IOTraceSink.record(operation: "wal_open_begin", path: logURL.path)

        // Open with O_CREAT | O_RDWR so we can both replay (read) and append (write).
        // Owner-only mode on create (#357); existing files keep prior mode.
        let flags: Int32 = O_RDWR | O_CREAT
        let mode: mode_t = 0o600
        let opened = logURL.path.withCString { path in
            #if canImport(Darwin)
            Darwin.open(path, flags, mode)
            #elseif canImport(Glibc)
            Glibc.open(path, flags, mode)
            #else
            open(path, flags, mode)
            #endif
        }
        guard opened >= 0 else {
            let err = errno
            IOTraceSink.record(operation: "wal_open", path: logURL.path, resultCode: opened, errnoValue: err)
            throw NSError(domain: "WriteAheadLog", code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "Failed to open WAL at \(logURL.path): \(String(cString: strerror(err)))"
            ])
        }
        self.fd = opened
        IOTraceSink.record(operation: "wal_open", path: logURL.path, fd: fd, resultCode: 0)

        // Seek to end so appends go to the right place
        self.currentOffset = lseek(fd, 0, SEEK_END)
        self.durableOffset = currentOffset
        self.start = Self.readStart(fd, fileSize: currentOffset)
        if let start, start.confirmed == nil {
            BlazeLogger.warn("WAL: how far it was confirmed cannot be read. If its end is missing, that goes unnoticed.")
        }
    }

    // MARK: - Start of a log that belongs to a catalog

    /// Block 0 names the log. When it was damaged, the name in block 1 does as well.
    private static func readStart(_ fd: Int32, fileSize: off_t) -> Start? {
        guard fileSize >= off_t(startSize) else { return nil }
        var bytes = [UInt8](repeating: 0, count: startSize)
        guard pread(fd, &bytes, startSize, 0) == startSize else { return nil }
        return readStart(bytes)
    }

    /// Where the first record of a log file is, for code that reads such a file on its own.
    static func firstRecord(in file: Data) -> Int {
        file.count >= startSize && readStart([UInt8](file.prefix(startSize))) != nil ? startSize : 0
    }

    private static func readStart(_ bytes: [UInt8]) -> Start? {
        let name = idInBlock0(bytes)
        let mark = bytes[walBlockSize..<(walBlockSize + 32)]
        var markID: UUID?, confirmed: off_t?
        if word(bytes, walBlockSize) == walMarkMagic, checksum(mark.prefix(28)) == word(bytes, walBlockSize + 28) {
            markID = uuid(bytes, walBlockSize + 4)
            confirmed = off_t(word(bytes, walBlockSize + 20)) | off_t(word(bytes, walBlockSize + 24)) << 32
        }
        guard let id = name ?? markID else { return nil }
        return Start(id: id, confirmed: markID == id ? confirmed : nil)
    }

    private static func idInBlock0(_ bytes: [UInt8]) -> UUID? {
        guard bytes.count >= walEntryHeaderSize + 32, word(bytes, 0) == walEntryMagic, word(bytes, 4) == .max, word(bytes, 8) == 32,
              checksum(bytes[walEntryHeaderSize..<(walEntryHeaderSize + 32)]) == word(bytes, 12) else { return nil }
        return uuid(bytes, walEntryHeaderSize)
    }

    private static func word(_ bytes: [UInt8], _ position: Int) -> UInt32 {
        bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: position, as: UInt32.self).littleEndian }
    }

    private static func uuid(_ bytes: [UInt8], _ position: Int) -> UUID {
        bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: position, as: uuid_t.self)) }
    }

    private static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        BlazeBinaryEncoder.calculateCRC32(Data(bytes))
    }

    private static func bytes(of id: UUID) -> Data { withUnsafeBytes(of: id.uuid) { Data($0) } }
    private static func bytes(of number: UInt32) -> Data { withUnsafeBytes(of: number.littleEndian) { Data($0) } }

    private static func block0(id: UUID) -> Data {
        let content = bytes(of: id) + bytes(of: 1) + Data(count: 12)
        return bytes(of: walEntryMagic) + bytes(of: .max) + bytes(of: 32) + bytes(of: checksum(ArraySlice(content))) + content
    }

    private static func mark(id: UUID, confirmed: off_t) -> Data {
        var mark = bytes(of: walMarkMagic) + bytes(of: id)
        mark += bytes(of: UInt32(truncatingIfNeeded: confirmed)) + bytes(of: UInt32(truncatingIfNeeded: confirmed >> 32))
        return mark + bytes(of: checksum(ArraySlice(mark)))
    }

    private func overwrite(_ data: Data, at offset: off_t) throws {
        let written = data.withUnsafeBytes { bytes -> Int in
            guard let base = bytes.baseAddress else { return 0 }
            return pwrite(fd, base, data.count, offset)
        }
        guard written == data.count else { throw systemError("Could not write the start of the WAL", written < 0 ? errno : EIO) }
    }

    private func systemError(_ what: String, _ code: Int32) -> NSError {
        NSError(domain: "WriteAheadLog", code: Int(code), userInfo: [
            NSLocalizedDescriptionKey: "\(what): \(String(cString: strerror(code)))"
        ])
    }

    /// Before the first record: gives the log its id, and has the catalog say that it needs the log.
    ///
    /// The id is on the disk first, so the catalog never needs a log that is not there. When the catalog cannot be
    /// changed (a locked iPhone), the log goes on without an id, as in a database without a catalog.
    func enterInCatalog() throws {
        guard let catalog, !isInCatalog, currentOffset == firstRecord else { return }
        let id = start?.id ?? undoneID ?? UUID()
        do {
            if start == nil {
                var blocks = Self.block0(id: id)
                blocks += Data(count: walBlockSize - blocks.count) + Self.mark(id: id, confirmed: off_t(Self.startSize))
                blocks += Data(count: Self.startSize - blocks.count)
                try overwrite(blocks, at: 0)
                try BlazeAuthoritativeFileOps.syncInOrder(fd)
                // The file can be new, and must not be gone after a power loss when the catalog needs it.
                try BlazeAuthoritativeFileOps.syncFolder(of: logURL)
            }
            try CatalogLog.needed(id).write(to: catalog.url, makeRoom: catalog.makeRoom)
            start = start ?? Start(id: id, confirmed: off_t(Self.startSize))
            isInCatalog = true
            mayBeInCatalog = false
        } catch {
            if error is CatalogLog.NotSynced { mayBeInCatalog = true }
            if mayBeInCatalog {
                // The start has to stay, and no write may go on before the note is certain. The next one tries again.
                start = start ?? Start(id: id, confirmed: off_t(Self.startSize))
                currentOffset = firstRecord
                durableOffset = firstRecord
                throw error
            }
            BlazeLogger.warn("The catalog could not be told about the WAL, will retry when it is empty again: \(error)")
            // The catalog on disk does not know this id. The records that follow would look like those of another database.
            #if DEBUG
            if Self.cutFailsForTests { throw systemError("Could not remove the start of the WAL", EIO) }
            #endif
            guard ftruncate(fd, 0) == 0 else { throw systemError("Could not remove the start of the WAL", errno) }
            start = nil
            currentOffset = 0
            durableOffset = 0
            guard fsync(fd) == 0 else { throw systemError("Could not remove the start of the WAL", errno) }
            return
        }
        currentOffset = firstRecord
        durableOffset = firstRecord
    }

    /// From now on, the first record has the catalog note that it needs this log. Often it does already, because the last
    /// session was killed.
    func attach(toCatalog url: URL, afterRollback: Bool, makeRoom: @escaping () throws -> Void) {
        let note = CatalogLog.read(from: url)
        catalog = (url, makeRoom)
        mayBeInCatalog = false
        isInCatalog = id.map { note == .needed($0) } ?? false
        undoneID = afterRollback && note?.state == .undone ? note?.id : nil
    }

    /// The note was changed, and its sync failed. The next record has it written again, and waits until it is certain.
    func noteIsUncertain() {
        isInCatalog = false
        mayBeInCatalog = true
    }

    /// The files next to this log are about to be replaced, and it must not change the note in the new ones.
    func detachFromCatalog() {
        catalog = nil
        isInCatalog = false
    }

    /// Notes how far everything is confirmed. Not synced: the next commit does that, so after a power loss the note can
    /// be old. It is never ahead of the records, because it is only written after a sync that keeps the order: a log
    /// that is shorter than its note looks cut off, and the database would not open. A process that is killed leaves
    /// it exact.
    private func noteConfirmed() {
        guard let start, start.confirmed != durableOffset else { return }
        do {
            try overwrite(Self.mark(id: start.id, confirmed: durableOffset), at: off_t(walBlockSize))
            self.start?.confirmed = durableOffset
        } catch {
            BlazeLogger.warn("Could not note how far the WAL is confirmed: \(error.localizedDescription)")
        }
    }

    /// Whether the last replay did not find everything that this log noted as confirmed: its end was cut off or damaged.
    var lostConfirmedWrites: Bool { start?.confirmed.map { committedEnd < $0 } ?? false }

    /// How many bytes of records a log file has.
    static func recordBytes(at url: URL) -> Int64 {
        let handle = try? FileHandle(forReadingFrom: url)
        defer { handle?.compatClose() }
        guard let fd = handle?.fileDescriptor else {
            return ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        let size = max(0, lseek(fd, 0, SEEK_END))
        return Int64(size) - (readStart(fd, fileSize: size) == nil ? 0 : Int64(startSize))
    }

    /// Whether the records in a log must not be written over the files with this catalog: they belong to other files, or
    /// they were undone. Without a catalog, or with a note that cannot be read, nobody can tell.
    static func isForeign(at url: URL, to catalog: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: catalog.path), !CatalogLog.isDamaged(in: catalog),
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { handle.compatClose() }
        let size = lseek(handle.fileDescriptor, 0, SEEK_END)
        guard size > off_t(startSize), let start = readStart(handle.fileDescriptor, fileSize: size) else { return false }
        let note = CatalogLog.read(from: catalog)
        return note?.id != start.id || note?.state == .undone
    }

    /// Refuses a log that is not the one the catalog needs. Only reads. Call it with the lock on the database, before
    /// anything opens the log, because that creates a missing one.
    /// - Parameter log: Nil when the catalog says nothing about a log. A log with an id has records only once its catalog
    ///   says so, and then belongs to other files.
    ///
    /// Not noticed: a log from an earlier moment of the same session. Every session, and every `persist()`, begins a log
    /// with an id of its own.
    static func requireFile(at url: URL, for log: CatalogLog?) throws {
        let isNeeded = log?.isNeeded ?? false
        guard FileManager.default.fileExists(atPath: url.path) else {
            if isNeeded { throw BlazeDBError.incompleteLog(at: url, "the write-ahead log is missing") }
            return
        }
        // When it cannot be read, opening it reports why.
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { handle.compatClose() }
        let size = lseek(handle.fileDescriptor, 0, SEEK_END)
        guard let start = readStart(handle.fileDescriptor, fileSize: size) else {
            guard isNeeded else { return }
            throw BlazeDBError.incompleteLog(at: url, size == 0 ? "the write-ahead log is empty" : "the write-ahead log was cut off or damaged at its start")
        }
        if start.id != log?.id, isNeeded || size > off_t(startSize) {
            throw BlazeDBError.incompleteLog(at: url, "the write-ahead log belongs to other files", isComplete: !isNeeded)
        }
    }

    // MARK: - Append

    /// Append a page write to the WAL without fsync. Call `sync()` before treating the write as durable.
    func appendDeferred(pageIndex: Int, data: Data) throws {
        try removeFailedTail()
        try enterInCatalog()
        try WriteProfileCollector.measure("wal.append") {
            let raw = try appendEntry(pageIndex: pageIndex, data: data)
            openGroupRaw.append(raw)
            // Header (16) + payload — approximate bytes leaving the process.
            WriteProfileCollector.addBytes(walEntryHeaderSize + data.count)
            WriteProfileCollector.addSyscall(kind: .write)
        }
        needsFsync = true
    }

    /// Whether pages were appended that no commit record covers yet.
    var hasPendingGroup: Bool { !openGroupRaw.isEmpty }
    /// How many bytes of the file those pages take.
    var pendingGroupSize: Int { openGroupRaw.reduce(0) { $0 + $1.count } }

    /// Drop page records that were appended but not committed.
    /// Also undoes a commit whose sync failed, so an operation that threw does not take effect later.
    func abortPendingGroup() {
        openGroupRaw.removeAll()
        guard fd >= 0, currentOffset > durableOffset else { return }
        #if DEBUG
        let cut = Self.cutFailsForTests ? -1 : ftruncate(fd, durableOffset)
        #else
        let cut = ftruncate(fd, durableOffset)
        #endif
        guard cut == 0 else {
            BlazeLogger.error("Could not cut an abandoned group off the WAL: \(String(cString: strerror(errno)))")
            hasFailedTail = true
            return
        }
        hasFailedTail = false
        currentOffset = durableOffset
        needsFsync = true
        guard hasUncertainCommit else { return }
        // The records and their commit can be on the disk although the sync reported an error. The cut has to get there
        // too, or a power loss brings back an operation that threw.
        do {
            try BlazeAuthoritativeFileOps.syncInOrder(fd)
            hasUncertainCommit = false
        } catch {
            // The next commit syncs the cut with itself, or throws as well.
            BlazeLogger.error("A failed write was cut off the WAL, but that is not synced yet: \(error.localizedDescription)")
        }
    }

    /// Tries again to cut off a group that `abortPendingGroup` had to leave.
    private func removeFailedTail() throws {
        guard hasFailedTail else { return }
        abortPendingGroup()
        if hasFailedTail {
            throw NSError(domain: "WriteAheadLog", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "A write failed, and what it left in the WAL could not be removed"
            ])
        }
    }

    /// Append a commit record for the current page group. Does not fsync.
    func commitPendingGroup() throws {
        guard !openGroupRaw.isEmpty else { return }
        let pageCount = openGroupRaw.count
        guard pageCount <= Int(UInt32.max) else {
            throw NSError(domain: "WriteAheadLog", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "WAL transaction page count exceeds UInt32"
            ])
        }
        var chainInput = Data()
        for raw in openGroupRaw {
            chainInput.append(raw)
        }
        let chainCRC = crc32Checksum(chainInput)
        let txnID = nextTransactionID | Self.logsDeletes

        var record = Data(capacity: walCommitRecordSize)
        var magic = walCommitMagic.littleEndian
        record.append(Data(bytes: &magic, count: 4))
        var txn = txnID.littleEndian
        record.append(Data(bytes: &txn, count: 4))
        var count = UInt32(pageCount).littleEndian
        record.append(Data(bytes: &count, count: 4))
        var chain = chainCRC.littleEndian
        record.append(Data(bytes: &chain, count: 4))
        let recordCRC = crc32Checksum(record)
        var crc = recordCRC.littleEndian
        record.append(Data(bytes: &crc, count: 4))

        try WriteProfileCollector.measure("wal.commit") {
            try pwriteAll(record)
            WriteProfileCollector.addBytes(record.count)
            WriteProfileCollector.addSyscall(kind: .write)
        }
        openGroupRaw.removeAll()
        nextTransactionID &+= 1
        needsFsync = true
        hasUncertainCommit = true
    }

    /// Fsync pending WAL appends from `appendDeferred`.
    func sync() throws {
        try removeFailedTail()
        try removePartialWrite()
        guard fd >= 0, needsFsync else { return }
        try WriteProfileCollector.measure("wal.fsync") {
            #if DEBUG
            if Self.syncsToFailForTests > 0 {
                Self.syncsToFailForTests -= 1
                throw NSError(domain: "WriteAheadLog", code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "Injected"])
            }
            if Self.emptiedLogSyncsToFail > 0, currentOffset <= firstRecord {
                Self.emptiedLogSyncsToFail -= 1
                throw NSError(domain: "WriteAheadLog", code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "Injected"])
            }
            #endif
            // Not a plain `fsync`: the file got longer, and on Apple's systems that would stay in memory. A power loss would
            // take every commit since the file system last saved it. Now it can only take what the drive has not written
            // from its own cache, and only the newest commits.
            let isInOrder: Bool
            do {
                isInOrder = try BlazeAuthoritativeFileOps.syncInOrder(fd, orCompletely: false)
            } catch let error as NSError {
                IOTraceSink.record(operation: "wal_fsync", path: logURL.path, fd: fd, resultCode: -1, errnoValue: Int32(error.code))
                throw NSError(domain: "WriteAheadLog", code: error.code, userInfo: [
                    NSLocalizedDescriptionKey: "WAL fsync failed: \(String(cString: strerror(Int32(error.code))))"
                ])
            }
            IOTraceSink.record(operation: "wal_fsync", path: logURL.path, fd: fd, resultCode: 0)
            WriteProfileCollector.addSyscall(kind: .fsync)
            needsFsync = false
            hasUncertainCommit = false
            if openGroupRaw.isEmpty {
                durableOffset = currentOffset
                // Otherwise the note could be ahead after a power loss. The log then opens, and a cut goes unnoticed.
                if isInOrder { noteConfirmed() }
            }
        }
    }

    #if DEBUG
    /// Test-only: how many of the next calls of `sync()` fail.
    nonisolated(unsafe) static var syncsToFailForTests = 0
    /// Test-only: an abandoned group cannot be cut off.
    nonisolated(unsafe) static var cutFailsForTests = false
    #endif

    /// Append a page write to the WAL. Fsyncs before returning.
    ///
    /// - Parameters:
    ///   - pageIndex: The page index being written
    ///   - data: The encrypted page data (already encrypted by PageStore)
    func append(pageIndex: Int, data: Data) throws {
        try appendDeferred(pageIndex: pageIndex, data: data)
        try commitPendingGroup()
        try sync()
    }

    @discardableResult
    private func appendEntry(pageIndex: Int, data: Data) throws -> Data {
        guard fd >= 0 else {
            throw NSError(domain: "WriteAheadLog", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "WAL file not open"
            ])
        }
        guard pageIndex >= 0, pageIndex <= Int(UInt32.max) else {
            throw NSError(domain: "WriteAheadLog", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Page index \(pageIndex) out of UInt32 range"
            ])
        }

        // Build header
        var header = Data(capacity: walEntryHeaderSize)

        // Magic bytes "WALE"
        var magic = walEntryMagic.littleEndian
        header.append(Data(bytes: &magic, count: 4))

        // Page index
        var idx = UInt32(pageIndex).littleEndian
        header.append(Data(bytes: &idx, count: 4))

        // Data length
        var len = UInt32(data.count).littleEndian
        header.append(Data(bytes: &len, count: 4))

        // CRC32 of data
        let checksum = crc32Checksum(data)
        var crc = checksum.littleEndian
        header.append(Data(bytes: &crc, count: 4))

        // Write header + data as a single pwrite for atomicity
        var combined = header
        combined.append(data)
        try pwriteAll(combined)
        return combined
    }

    /// A write stopped part way, for example on a full disk, and its first bytes may still be behind `currentOffset`.
    /// A commit record written over them would leave the rest behind it, and open would take that for damage.
    private var hasPartialWrite = false

    private func removePartialWrite() throws {
        guard hasPartialWrite else { return }
        guard ftruncate(fd, currentOffset) == 0 else {
            throw NSError(domain: "WriteAheadLog", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "A write stopped part way, and what it left in the WAL could not be removed"
            ])
        }
        hasPartialWrite = false
        needsFsync = true
    }

    private func pwriteAll(_ bytes: Data) throws {
        try removePartialWrite()
        try bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else {
                throw NSError(domain: "WriteAheadLog", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "WAL pwrite source buffer was empty"
                ])
            }
            let written = pwrite(fd, base, bytes.count, currentOffset)
            IOTraceSink.record(
                operation: "wal_pwrite",
                path: logURL.path,
                fd: fd,
                resultCode: Int32(written),
                errnoValue: written < 0 ? errno : nil,
                context: ["offset": "\(currentOffset)", "count": "\(bytes.count)"]
            )
            if written < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    let ownerHint = IOTraceSink.ownerHint(for: logURL.path)
                    let summary = IOTraceSink.dumpTailSummary(
                        reason: "posix_eagain",
                        operation: "wal_pwrite",
                        path: logURL.path,
                        errnoValue: err
                    )
                    throw PageStore.IOError.posix(
                        operation: "wal_pwrite",
                        path: logURL.path,
                        errnoValue: err,
                        nonBlockingLock: false,
                        ownerHint: ownerHint,
                        traceSummaryPath: summary?.path
                    )
                }
                throw NSError(domain: "WriteAheadLog", code: Int(err), userInfo: [
                    NSLocalizedDescriptionKey: "WAL pwrite failed: \(String(cString: strerror(err)))"
                ])
            }
            if written != bytes.count {
                hasPartialWrite = true
                // When this fails, the next write or sync tries again before it does anything else.
                do { try removePartialWrite() } catch { BlazeLogger.error(error.localizedDescription) }
                throw NSError(domain: "WriteAheadLog", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "WAL short write: \(written)/\(bytes.count)"
                ])
            }
        }
        currentOffset += off_t(bytes.count)
    }

    // MARK: - Replay

    /// Replay page records whose transaction has a complete, matching commit record.
    ///
    /// A torn tail, a corrupt commit record, or page records with no commit record
    /// are not recovered. A CRC or magic failure with another page record after it
    /// is mid-log corruption: throw `WALError.midLogCorruption` so the caller does
    /// not apply a prefix and then `clear()` the unread tail. A failed read throws
    /// for the same reason: what could not be read may be acknowledged writes.
    func replay() throws -> [(pageIndex: Int, data: Data)] {
        try replayCommits().flatMap(\.pages)
    }

    struct Commit {
        let pages: [(pageIndex: Int, data: Data)]
        /// Whether the version that wrote this commit logs deletes, see `logsDeletes`.
        let logsDeletes: Bool
    }

    /// The same records, one element per commit, in commit order.
    func replayCommits() throws -> [Commit] {
        try removeFailedTail()
        committedEnd = firstRecord
        guard fd >= 0 else { return [] }

        var st = stat()
        guard Self.readCall("wal_fstat", { Int(fstat(fd, &st)) }) == 0 else {
            throw PageStore.readFailure("wal_fstat", errno, path: logURL.path)
        }
        let fileSize = Int(st.st_size)
        guard fileSize > committedEnd else { return [] }
        if start == nil, fileSize < Self.startSize {
            // A power loss interrupted the writing of block 0 and 1. No record comes before they are synced.
            let blocks = try readExact(count: min(fileSize, 48), at: 0, operation: "wal_pread_magic")
            if Self.idInBlock0([UInt8](blocks)) != nil { return [] }
        }

        struct PendingPage {
            let pageIndex: Int
            let data: Data
            let raw: Data
        }

        var committed: [Commit] = []
        var pending: [PendingPage] = []
        var offset = Int(committedEnd)

        while offset + 4 <= fileSize {
            let magicBytes = try readExact(count: 4, at: off_t(offset), operation: "wal_pread_magic")
            let magic = magicBytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }

            if magic == walCommitMagic.littleEndian {
                guard offset + walCommitRecordSize <= fileSize else {
                    BlazeLogger.warn("WAL replay: torn commit record at offset \(offset), discarding open group")
                    break
                }
                let record = try readExact(count: walCommitRecordSize, at: off_t(offset), operation: "wal_pread_commit")
                let recordCRC = record.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self).littleEndian }
                let computedRecordCRC = crc32Checksum(Data(record.prefix(16)))
                let nextOffset = offset + walCommitRecordSize
                guard computedRecordCRC == recordCRC else {
                    try stopOrThrowMidLog(fileSize: fileSize, failedAt: offset, next: nextOffset, reason: "commit CRC mismatch at offset \(offset)")
                    break
                }
                let pageCount = Int(record.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian })
                let chainCRC = record.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian }
                guard pageCount > 0, pageCount <= pending.count else {
                    try stopOrThrowMidLog(fileSize: fileSize, failedAt: offset, next: nextOffset, reason: "commit page count \(pageCount) does not match \(pending.count) open records")
                    break
                }
                let group = pending.suffix(pageCount)
                var chainInput = Data()
                for page in group {
                    chainInput.append(page.raw)
                }
                guard crc32Checksum(chainInput) == chainCRC else {
                    try stopOrThrowMidLog(fileSize: fileSize, failedAt: offset, next: nextOffset, reason: "commit chain CRC mismatch at offset \(offset)")
                    break
                }
                let txnID = record.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian }
                committed.append(Commit(
                    pages: group.map { (pageIndex: $0.pageIndex, data: $0.data) },
                    logsDeletes: txnID & Self.logsDeletes != 0
                ))
                pending.removeAll()
                offset = nextOffset
                committedEnd = off_t(nextOffset)
                continue
            }

            guard magic == walEntryMagic.littleEndian else {
                let remaining = fileSize - offset
                if remaining > walEntryHeaderSize, try !isUnfinishedWrite(fileSize: fileSize) {
                    BlazeLogger.error("WAL replay: invalid magic at offset \(offset) with \(remaining) bytes remaining")
                    throw WALError.midLogCorruption
                }
                BlazeLogger.warn("WAL replay: invalid magic at offset \(offset), stopping")
                break
            }

            guard offset + walEntryHeaderSize <= fileSize else {
                BlazeLogger.warn("WAL replay: torn page header at offset \(offset), discarding open group")
                break
            }
            let header = try readExact(count: walEntryHeaderSize, at: off_t(offset), operation: "wal_pread_header")
            let pageIndex = Int(header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian })
            let dataLen = Int(header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian })
            let storedCRC = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian }
            let entryEnd = offset + walEntryHeaderSize + dataLen
            guard entryEnd <= fileSize else {
                // A crash cuts the last record short. A damaged length field looks the same.
                try stopOrThrowMidLog(fileSize: fileSize, failedAt: offset, next: entryEnd, reason: "entry at offset \(offset) truncated")
                break
            }
            let entryData = try readExact(count: dataLen, at: off_t(offset + walEntryHeaderSize), operation: "wal_pread_data")
            guard crc32Checksum(entryData) == storedCRC else {
                try stopOrThrowMidLog(fileSize: fileSize, failedAt: offset, next: entryEnd, reason: "CRC mismatch at offset \(offset)")
                break
            }
            var raw = header
            raw.append(entryData)
            pending.append(PendingPage(pageIndex: pageIndex, data: entryData, raw: raw))
            offset = entryEnd
        }

        if !committed.isEmpty {
            BlazeLogger.info("WAL replay: recovered \(committed.count) commits")
        }
        return committed
    }

    /// Whether everything behind the last complete commit can be one write that a power loss interrupted before its
    /// sync returned, so nothing in it was confirmed.
    ///
    /// The disk can take the blocks of such a write in any order, and the new length of the file before any of them.
    /// What did not arrive reads as zeros. The next write only starts after the sync, so nothing follows this one:
    /// its page records come first and its only commit record is the end of the file. Every record has to be intact
    /// or missing. An intact log has no missing record, apart from the image of an emptied page.
    ///
    /// Confirmed writes that the disk loses again look the same if they fit this shape. That is always so for the
    /// last one. Several have a commit record each, which gives the file a length that one write cannot have. Two
    /// exceptions: the file ends where a block ends, or their commit records are as long as whole page records (1028
    /// of them, or a multiple).
    private func isUnfinishedWrite(fileSize: Int) throws -> Bool {
        let start = Int(committedEnd)
        let tail = try readExact(count: fileSize - start, at: committedEnd, operation: "wal_pread_magic")
        return tail.withUnsafeBytes { bytes in
            func word(_ position: Int) -> UInt32 {
                bytes.loadUnaligned(fromByteOffset: position, as: UInt32.self).littleEndian
            }
            /// Whether the record is zero in one of its blocks, up to the end of that block or of the file. It can
            /// begin within a block that was written before the record was added.
            func isMissing(_ record: Range<Int>) -> Bool {
                let blocks = (start + record.lowerBound) / walBlockSize...(start + record.upperBound - 1) / walBlockSize
                return blocks.contains { block in
                    let from = max(record.lowerBound, block * walBlockSize - start)
                    return bytes[from..<min(bytes.count, (block + 1) * walBlockSize - start)].allSatisfy { $0 == 0 }
                }
            }
            func isIntactCommit(_ position: Int) -> Bool {
                position + walCommitRecordSize <= bytes.count && word(position) == walCommitMagic
                    && crc32Checksum(Data(bytes[position..<(position + 16)])) == word(position + 16)
            }
            let recordSize = walEntryHeaderSize + walBlockSize
            var position = 0
            while bytes.count - position >= recordSize {
                let record = position..<(position + recordSize)
                let isIntact = word(position) == walEntryMagic && Int(word(position + 8)) == walBlockSize
                    && crc32Checksum(Data(bytes[(position + walEntryHeaderSize)..<record.upperBound])) == word(position + 12)
                guard isIntact || isMissing(record) else { return false }
                position = record.upperBound
            }
            // What is left is shorter than a page record.
            let rest = position..<bytes.count
            guard !rest.isEmpty else { return true }
            // The start of another page record. A commit in it that is not the end of the file was followed by
            // something, so it was confirmed.
            if rest.count >= 4, word(position) == walEntryMagic { return !rest.contains(where: isIntactCommit) }
            if rest.count == walCommitRecordSize { return isIntactCommit(position) || isMissing(rest) }
            if fileSize % walBlockSize != 0, isLengthOfSeveralWrites(bytes.count) { return false }
            return rest.count < walCommitRecordSize || isMissing(rest)
        }
    }

    /// Whether two or more complete writes can be this long: a commit record each, and at least one page record each.
    private func isLengthOfSeveralWrites(_ length: Int) -> Bool {
        let recordSize = walEntryHeaderSize + walBlockSize
        guard length / recordSize >= 2 else { return false }
        return (2...length / recordSize).contains { commits in
            let pages = length - commits * walCommitRecordSize
            return pages >= commits * recordSize && pages % recordSize == 0
        }
    }

    /// Whether the last replay found every commit that this log synced or found when it was opened. A store that is
    /// open has nothing unfinished in front of this point, so a commit that is missing there was damaged.
    var replayFoundEverythingConfirmed: Bool { committedEnd >= durableOffset }

    /// Cuts off what a crash left behind the last complete commit. Call it after a replay that did not throw,
    /// before anything is appended: a commit behind a torn record would make it look like damage in the middle.
    func cutTornTail() throws {
        guard fd >= 0, currentOffset > committedEnd else { return }
        let failure = "Could not cut the torn end off the WAL"
        guard ftruncate(fd, committedEnd) == 0 else { throw systemError(failure, errno) }
        do {
            try BlazeAuthoritativeFileOps.syncInOrder(fd)
        } catch let error as NSError {
            throw systemError(failure, Int32(error.code))
        }
        currentOffset = committedEnd
        durableOffset = committedEnd
    }

    /// A failure is a torn tail when no later page record exists, or when it is part of an unfinished write.
    /// Any other later page record means the failure is in the middle of the log: `offset` is the record that
    /// failed, `next` is where the following one starts if its length is right.
    private func stopOrThrowMidLog(fileSize: Int, failedAt offset: Int, next: Int, reason: String) throws {
        if try !isUnfinishedWrite(fileSize: fileSize),
           try containsIntactRecord(fileSize: fileSize, from: offset) || containsLaterPageRecord(fileSize: fileSize, from: next) {
            BlazeLogger.error("WAL replay: \(reason) with later page records")
            throw WALError.midLogCorruption
        }
        BlazeLogger.warn("WAL replay: \(reason), stopping")
    }

    private func containsLaterPageRecord(fileSize: Int, from offset: Int) throws -> Bool {
        var cursor = offset
        while cursor + 4 <= fileSize {
            let magicBytes = try readExact(count: 4, at: off_t(cursor), operation: "wal_pread_magic")
            let magic = magicBytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            if magic == walCommitMagic.littleEndian {
                guard cursor + walCommitRecordSize <= fileSize else { return false }
                cursor += walCommitRecordSize
                continue
            }
            if magic == walEntryMagic.littleEndian {
                return true
            }
            return false
        }
        return false
    }

    /// Searches every position, because a damaged length field hides where the next record starts.
    /// Finds a page record whose checksum matches, or a commit record that another page record follows.
    private func containsIntactRecord(fileSize: Int, from offset: Int) throws -> Bool {
        let rest = try readExact(count: fileSize - offset, at: off_t(offset), operation: "wal_pread_magic")
        return rest.withUnsafeBytes { bytes in
            func word(_ position: Int) -> UInt32 {
                bytes.loadUnaligned(fromByteOffset: position, as: UInt32.self).littleEndian
            }
            func checksum(_ start: Int, _ count: Int) -> UInt32 {
                crc32Checksum(Data(bytes[start..<(start + count)]))
            }
            for start in 0..<max(0, bytes.count - walEntryHeaderSize) {
                if word(start) == walEntryMagic {
                    let data = start + walEntryHeaderSize
                    let length = Int(word(start + 8))
                    // The limit only keeps a crafted log from making this slow. Pages have 4096 bytes.
                    if length <= min(bytes.count - data, 1 << 16), checksum(data, length) == word(start + 12) { return true }
                } else if word(start) == walCommitMagic {
                    let next = start + walCommitRecordSize
                    if next + 4 <= bytes.count, word(next) == walEntryMagic, checksum(start, 16) == word(start + 16) { return true }
                }
            }
            return false
        }
    }

    /// Callers ask only for bytes inside the file size, so a short read is a failure and not the end of the log.
    private func readExact(count: Int, at offset: off_t, operation: String) throws -> Data {
        guard count > 0 else { return Data() }
        var buffer = [UInt8](repeating: 0, count: count)
        let readCount = Self.readCall(operation) { pread(fd, &buffer, count, offset) }
        let code = readCount < 0 ? errno : EIO
        IOTraceSink.record(
            operation: operation,
            path: logURL.path,
            fd: fd,
            resultCode: Int32(readCount),
            errnoValue: readCount < 0 ? code : nil,
            context: ["offset": "\(offset)", "count": "\(count)"]
        )
        guard readCount == count else { throw PageStore.readFailure(operation, code, path: logURL.path) }
        return Data(buffer)
    }

    /// Runs one system call that replay reads the log with. A test can replace its result.
    private static func readCall(_ operation: String, _ call: () -> Int) -> Int {
        #if DEBUG
        if let failure = readFailureLock.withLock({ readFailure })?(operation) {
            errno = failure.errno
            return failure.result
        }
        #endif
        return call()
    }

    #if DEBUG
    private static let readFailureLock = NSLock()
    nonisolated(unsafe) private static var readFailure: ((String) -> (result: Int, errno: Int32)?)?

    /// Test-only: called with the operation of every read during replay. What it returns replaces the
    /// result of that read; nil lets the read happen.
    static func _setReadFailureForTests(_ failure: ((String) -> (result: Int, errno: Int32)?)?) {
        readFailureLock.withLock { readFailure = failure }
    }
    #endif

    // MARK: - Clear

    /// Drop every record after a successful checkpoint. Only the blocks in front of them stay.
    func clear() throws {
        guard fd >= 0 else { return }
        let end = firstRecord
        if let start, start.confirmed != end {
            // First, and in this order: a log that is shorter than its mark looks cut off. After a kill right here, a log
            // that then also loses its end is not noticed. The catalog and the main file have everything by now, but
            // replaying only a part of the log puts older versions of some pages back.
            try overwrite(Self.mark(id: start.id, confirmed: end), at: off_t(walBlockSize))
            try BlazeAuthoritativeFileOps.syncInOrder(fd)
            // Not before the sync: when it fails, the next try has to do all of this again.
            self.start?.confirmed = end
        }
        try cut(to: end)
    }

    /// Empties the file, also of its id. Call it when the catalog on disk does not need this log any more.
    func clearCompletely() throws {
        guard fd >= 0 else { return }
        // Before the cut, whose sync would note again how far the log is confirmed.
        let kept = start
        start = nil
        isInCatalog = false
        do {
            #if DEBUG
            if Self.cutFailsForTests { throw systemError("Injected", EIO) }
            #endif
            try cut(to: 0)
            // The note was written and synced before this, so whatever was uncertain about it is over.
            mayBeInCatalog = false
        } catch {
            // The blocks are still there. Without them here, the next record would not be noted in the catalog.
            start = kept
            throw error
        }
    }

    private func cut(to length: off_t) throws {
        if ftruncate(fd, length) != 0 {
            let err = errno
            IOTraceSink.record(operation: "wal_truncate", path: logURL.path, fd: fd, resultCode: -1, errnoValue: err)
            throw NSError(domain: "WriteAheadLog", code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "WAL ftruncate failed: \(String(cString: strerror(err)))"
            ])
        }
        IOTraceSink.record(operation: "wal_truncate", path: logURL.path, fd: fd, resultCode: 0)
        // No record is left, so the next one goes to where the first belongs, also when the sync fails.
        currentOffset = length
        durableOffset = length
        hasFailedTail = false
        openGroupRaw.removeAll()
        needsFsync = true
        do {
            try sync()
        } catch {
            // Nothing is lost: the main file has what the log held. Until the next commit syncs the truncate,
            // a power loss can bring the old log back, and replaying it again changes nothing. Who replaces the
            // main file has to call `sync()` first, or the old log would be replayed over the new file.
            BlazeLogger.warn("The WAL is empty, but that is not synced yet: \(error.localizedDescription)")
        }
    }

    #if DEBUG
    /// Test-only: how many syncs of the emptied log fail.
    nonisolated(unsafe) static var emptiedLogSyncsToFail = 0
    #endif

    // MARK: - Stats

    func getStats() -> WALStats {
        var st = stat()
        let size: Int64 = (fstat(fd, &st) == 0) ? Int64(st.st_size) : 0
        return WALStats(
            pendingWrites: 0,  // No in-memory buffering — everything is fsynced
            lastCheckpoint: Date(),
            logFileSize: max(0, size - Int64(firstRecord))
        )
    }

    // MARK: - Lifecycle

    func close() {
        guard fd >= 0 else { return }
        IOTraceSink.record(operation: "wal_close_begin", path: logURL.path, fd: fd)
        #if canImport(Darwin)
        Darwin.close(fd)
        #elseif canImport(Glibc)
        Glibc.close(fd)
        #elseif canImport(Android)
        Android.close(fd)
        #else
        _ = Foundation.close(fd)
        #endif
        IOTraceSink.record(operation: "wal_close_end", path: logURL.path, fd: fd, resultCode: 0)
        fd = -1
        catalog = nil  // It has the password.
    }

    deinit {
        close()
    }

    // MARK: - CRC32

    private func crc32Checksum(_ data: Data) -> UInt32 {
        // Must match zlib CRC32 / BlazeBinary paths; use shared implementation so Linux CI builds without Swift `zlib` module.
        BlazeBinaryEncoder.calculateCRC32(data)
    }
}

/// WAL statistics (public — used by observability layer)
public struct WALStats: Sendable, Codable {
    public let pendingWrites: Int
    public let lastCheckpoint: Date
    /// Bytes of records. The id and the mark at the start of the file do not count.
    public let logFileSize: Int64
}
