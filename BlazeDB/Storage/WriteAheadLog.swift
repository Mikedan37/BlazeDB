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
    /// End of the last complete commit that `replayCommits` found.
    private var committedEnd: off_t = 0

    /// Set in the transaction id of commits written by versions that also log deletes. Older
    /// versions ignore the id, and their commits lack this bit: a WAL of theirs can hold a record
    /// that was deleted later, so it cannot be used to extend the catalog.
    private static let logsDeletes: UInt32 = 0x8000_0000

    /// Fixed size of a commit record. Tests use this to locate records.
    internal static let commitRecordSize = 20

    /// Whether `data` begins with a page record, as every log of this format does.
    static func isLog(_ data: Data) -> Bool {
        data.count >= 4 && data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } == walEntryMagic.littleEndian
    }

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
    }

    // MARK: - Append

    /// Append a page write to the WAL without fsync. Call `sync()` before treating the write as durable.
    func appendDeferred(pageIndex: Int, data: Data) throws {
        try removeFailedTail()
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
            if Self.emptiedLogSyncsToFail > 0, currentOffset == 0 {
                Self.emptiedLogSyncsToFail -= 1
                throw NSError(domain: "WriteAheadLog", code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "Injected"])
            }
            #endif
            if fsync(fd) != 0 {
                let err = errno
                IOTraceSink.record(operation: "wal_fsync", path: logURL.path, fd: fd, resultCode: -1, errnoValue: err)
                throw NSError(domain: "WriteAheadLog", code: Int(err), userInfo: [
                    NSLocalizedDescriptionKey: "WAL fsync failed: \(String(cString: strerror(err)))"
                ])
            }
            IOTraceSink.record(operation: "wal_fsync", path: logURL.path, fd: fd, resultCode: 0)
            WriteProfileCollector.addSyscall(kind: .fsync)
            needsFsync = false
            if openGroupRaw.isEmpty { durableOffset = currentOffset }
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
        committedEnd = 0
        guard fd >= 0 else { return [] }

        var st = stat()
        guard Self.readCall("wal_fstat", { Int(fstat(fd, &st)) }) == 0 else {
            throw PageStore.readFailure("wal_fstat", errno, path: logURL.path)
        }
        let fileSize = Int(st.st_size)
        guard fileSize > 0 else { return [] }

        struct PendingPage {
            let pageIndex: Int
            let data: Data
            let raw: Data
        }

        var committed: [Commit] = []
        var pending: [PendingPage] = []
        var offset = 0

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
        guard ftruncate(fd, committedEnd) == 0, fsync(fd) == 0 else {
            let err = errno
            throw NSError(domain: "WriteAheadLog", code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "Could not cut the torn end off the WAL: \(String(cString: strerror(err)))"
            ])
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

    /// Truncate the WAL to zero after a successful checkpoint.
    func clear() throws {
        guard fd >= 0 else { return }
        if ftruncate(fd, 0) != 0 {
            let err = errno
            IOTraceSink.record(operation: "wal_truncate", path: logURL.path, fd: fd, resultCode: -1, errnoValue: err)
            throw NSError(domain: "WriteAheadLog", code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "WAL ftruncate failed: \(String(cString: strerror(err)))"
            ])
        }
        IOTraceSink.record(operation: "wal_truncate", path: logURL.path, fd: fd, resultCode: 0)
        // The file is empty now, so the next record goes to its start, also when the sync fails.
        currentOffset = 0
        durableOffset = 0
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
            logFileSize: size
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
    public let logFileSize: Int64
}
