import Foundation
import XCTest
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
@testable import BlazeDBCore

/// The power goes while a write is saved to the write-ahead log. The disk takes its blocks in any order, and the new
/// length of the file before any of them. What did not arrive reads as zeros. The write was not confirmed, so the
/// database has to open with everything before it.
final class UnfinishedLogWriteTests: XCTestCase {
    private var tempDir: URL!
    private var file: URL { tempDir.appendingPathComponent("app.blazedb") }
    private var log: URL { tempDir.appendingPathComponent("app.wal") }
    private let block = 4096

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("unfinished-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    /// Every combination of blocks that did not arrive, for a last write of one, two and three pages, behind logs of
    /// different lengths, so that the blocks cut the records in different places.
    func testEveryPartOfTheLastWriteCanBeMissing() throws {
        let key = SymmetricKey(size: .bits256)
        for confirmedPages in [0, 1, 3] {
            for lastPages in 1...3 {
                let (files, start) = try pageLog(confirmed: confirmedPages, last: lastPages, key: key)
                let full = try XCTUnwrap(files["app.wal"])
                let blocks = Array(start / block...(full.count - 1) / block)
                for missing in 1..<(1 << blocks.count) {
                    var damaged = full
                    for (n, number) in blocks.enumerated() where missing & (1 << n) != 0 {
                        let range = max(start, number * block)..<min(full.count, (number + 1) * block)
                        damaged.replaceSubrange(range, with: Data(count: range.count))
                    }
                    let what = "\(confirmedPages) confirmed, \(lastPages) in the last write, missing \(String(missing, radix: 2))"
                    try place(files, log: damaged)
                    let store: PageStore
                    do { store = try PageStore(fileURL: file, key: key) } catch { XCTFail("\(what): \(error)"); continue }
                    for page in 0..<confirmedPages {
                        XCTAssertEqual(try store.readPage(index: page), Data("confirmed \(page)".utf8), what)
                    }
                    // All of the last write or nothing, and it can be written again.
                    for page in 0..<lastPages { XCTAssertNil(try store.readPage(index: confirmedPages + page), what) }
                    try store.writePage(index: confirmedPages, plaintext: Data("again".utf8))
                    store.simulateCrashForTests()
                    let reopened = try PageStore(fileURL: file, key: key)
                    XCTAssertEqual(try reopened.readPage(index: confirmedPages), Data("again".utf8), what)
                    reopened.close()
                }
            }
        }
    }

    /// The log ends anywhere, also within a record or a commit, with a missing block in front of the end or without.
    func testTheLastWriteCanBeCutOffAnywhere() throws {
        let key = SymmetricKey(size: .bits256)
        let (files, start) = try pageLog(confirmed: 2, last: 2, key: key)
        let full = try XCTUnwrap(files["app.wal"])
        let commit = full.count - WriteAheadLog.commitRecordSize
        let blocks = (start..<commit).filter { $0 % block == 0 }
        // The disk took a part of a write: 100 bytes are as long as five commit records, but these need five pages.
        let parts = [40, 100, 4_000, 16 + block, 16 + block + 40, 16 + block + 100].map { start + $0 }
        for end in blocks + parts + Array(commit..<full.count) + Array(stride(from: start, to: full.count, by: 61)) {
            var logs = [("complete up to there", Data(full.prefix(end))), ("nothing arrived", full.prefix(end).replacing(start..<end))]
            let lastBlock = (end - 1) / block * block
            if lastBlock > start {
                logs.append(("the block before the last is missing", full.prefix(end).replacing(max(start, lastBlock - block)..<lastBlock)))
            }
            for (kind, log) in logs {
                try place(files, log: log)
                try assertOnlyTheLastWriteIsMissing(key: key, "\(end - start) bytes, \(kind)")
            }
        }
    }

    /// The system can write a block out before the next record is added to it. That record is missing then, but the
    /// block is not empty.
    func testARecordCanBeMissingFromABlockThatArrived() throws {
        let key = SymmetricKey(size: .bits256)
        // Encrypted pages end with zeros when the record is short. These are full.
        let (files, start) = try pageLog(confirmed: 2, last: 3, key: key, full: true)
        let full = try XCTUnwrap(files["app.wal"])
        for position in [start + 16 + block, start + 2 * (16 + block), full.count - WriteAheadLog.commitRecordSize] {
            XCTAssertFalse(full[position / block * block..<position].allSatisfy { $0 == 0 }, "the block must not be empty")
            let missing = position..<min(full.count, (position / block + 1) * block)
            for (kind, log) in [("the rest arrived", full.replacing(missing)), ("nothing behind it", full.replacing(position..<full.count))] {
                try place(files, log: log)
                try assertOnlyTheLastWriteIsMissing(key: key, "record at \(position - start), \(kind)")
            }
        }
    }

    private func assertOnlyTheLastWriteIsMissing(key: SymmetricKey, _ what: String) throws {
        do {
            let store = try PageStore(fileURL: file, key: key)
            defer { store.close() }
            XCTAssertNotNil(try store.readPage(index: 1), what)
            XCTAssertNil(try store.readPage(index: 2), what)
        } catch { XCTFail("\(what): \(error)") }
    }

    /// Everything behind the first write is zeros, but the length shows that it was more than one write. All but the
    /// last of them were confirmed, so this is no unfinished write.
    func testSeveralMissingWritesAreStillRefused() throws {
        let key = SymmetricKey(size: .bits256)
        // 206 commit records are longer than a page record.
        for writes in Array(3...6) + [206, 207, 208, 300, 412] {
            let (files, start) = try pageLog(confirmed: writes - 1, last: 1, key: key)
            let full = try XCTUnwrap(files["app.wal"])
            let first = start / (writes - 1)
            let damaged = full.replacing(first..<full.count)
            try place(files, log: damaged)
            XCTAssertThrowsError(try PageStore(fileURL: file, key: key), "\(writes) writes") { error in
                guard case WALError.midLogCorruption = error else { return XCTFail("\(writes) writes: \(error)") }
            }
            XCTAssertEqual(try Data(contentsOf: log), damaged, "the refused open changed the log")
        }
    }

    /// The file has the length that the disk noted last, which can be the end of any block. Behind these batches that is
    /// 20 bytes into a page record, as long as a commit record, or 40, as long as two.
    func testAnUnfinishedBatchCanEndWhereABlockEnds() throws {
        let key = SymmetricKey(size: .bits256)
        for (batches, left) in [([83, 83, 83], 20), ([125, 124], 40)] {
            for url in [file, log] { try? FileManager.default.removeItem(at: url) }
            let store = try PageStore(fileURL: file, key: key)
            var page = 0, start = 0
            for batch in batches + [4] {
                start = try Data(contentsOf: log).count
                for _ in 0..<batch {
                    try store.writePageUnsynchronized(index: page, plaintext: Data("page \(page)".utf8))
                    page += 1
                }
                try store.synchronize()
            }
            let files = try contents()
            store.simulateCrashForTests()
            let end = start + 2 * (16 + block) + left
            XCTAssertEqual(end % block, 0)
            let cut = try XCTUnwrap(files["app.wal"]).prefix(end)
            for (kind, log) in [("complete", Data(cut)), ("first block missing", cut.replacing(start..<(start / block + 1) * block)),
                                ("nothing arrived", cut.replacing(start..<end))] {
                try place(files, log: log)
                do {
                    let reopened = try PageStore(fileURL: file, key: key)
                    defer { reopened.close() }
                    XCTAssertEqual(try reopened.readPage(index: page - 5), Data("page \(page - 5)".utf8), kind)
                    XCTAssertNil(try reopened.readPage(index: page - 4), kind)
                } catch { XCTFail("\(left) bytes of a record, \(kind): \(error)") }
            }
        }
    }

    /// A block of zeros in front of a later commit is damage to confirmed writes. It must not cost them without an error.
    func testAMissingBlockBeforeALaterCommitIsStillRefused() throws {
        let key = SymmetricKey(size: .bits256)
        let (files, start) = try pageLog(confirmed: 4, last: 2, key: key)
        let full = try XCTUnwrap(files["app.wal"])
        for number in 0..<(start / block) {
            var damaged = full
            damaged.replaceSubrange(number * block..<(number + 1) * block, with: Data(count: block))
            try place(files, log: damaged)
            XCTAssertThrowsError(try PageStore(fileURL: file, key: key), "block \(number)") { error in
                guard case WALError.midLogCorruption = error else { return XCTFail("block \(number): \(error)") }
            }
            XCTAssertEqual(try Data(contentsOf: log), damaged, "the refused open changed the log")
        }
    }

    /// A changed byte in the last write is no missing block. It is handled as before: nothing wrong is ever read.
    func testAChangedByteInTheLastWriteIsNotTakenForAMissingBlock() throws {
        let key = SymmetricKey(size: .bits256)
        let (files, start) = try pageLog(confirmed: 1, last: 2, key: key)
        let full = try XCTUnwrap(files["app.wal"])
        for offset in stride(from: start, to: start + 16 + block, by: 37) {
            var damaged = full
            damaged[offset] ^= 0x40
            try place(files, log: damaged)
            XCTAssertThrowsError(try PageStore(fileURL: file, key: key), "byte \(offset - start)")
        }
    }

    /// Something else changes the log while the store is open. An older version of the page that is still in the log
    /// must not replace the confirmed one.
    func testACheckpointTakesNothingFromALogWhoseEndIsDamaged() throws {
        let key = SymmetricKey(size: .bits256)
        for cut in [false, true] {
            for direct in [false, true] {
                try place([:], log: Data())
                let what = "\(cut ? "cut" : "zeros"), \(direct ? "writePage" : "synchronize")"
                let store = try PageStore(fileURL: file, key: key)
                try store.writePageUnsynchronized(index: 0, plaintext: Data("old".utf8))
                try store.synchronize()
                let start = try Data(contentsOf: log).count
                if direct {
                    try store.writePage(index: 0, plaintext: Data("new".utf8))
                } else {
                    try store.writePageUnsynchronized(index: 0, plaintext: Data("new".utf8))
                    try store.synchronize()
                }
                let handle = try FileHandle(forUpdating: log)
                let size = Int(try handle.seekToEnd())
                XCTAssertGreaterThan(size, start)
                try handle.truncate(atOffset: UInt64(start))
                if !cut { try handle.truncate(atOffset: UInt64(size)) }
                try handle.close()

                try store.checkpoint()
                XCTAssertEqual(try store.readPage(index: 0), Data("new".utf8), what)
                store.simulateCrashForTests()
                let reopened = try PageStore(fileURL: file, key: key)
                XCTAssertEqual(try reopened.readPage(index: 0), Data("new".utf8), what)
                reopened.close()
            }
        }
    }

    /// Through the client: the second insert is not confirmed yet when the power goes.
    func testTheDatabaseOpensAfterAPowerLossDuringAnInsert() throws {
        for size in [10, 6_000] {
            for (name, arrived) in [("nothing arrived", 0), ("only the end arrived", 1)] {
                try FileManager.default.removeItem(at: tempDir)
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                func open() throws -> BlazeDBClient {
                    try BlazeDBClient(name: "app", fileURL: file, password: "Unfinished-Write-2026!")
                }
                let db = try open()
                _ = try db.insert(BlazeDataRecord(["value": .int(1)]))
                let confirmed = try Data(contentsOf: log), start = confirmed.count
                XCTAssertGreaterThan(start, WriteAheadLog.startSize)
                let text = String(repeating: "x", count: size)
                _ = try db.insert(BlazeDataRecord(["value": .int(2), "text": .string(text)]))
                var files = try contents()
                let full = try XCTUnwrap(files["app.wal"])
                try db.close()
                let lastBlock = max(start, (full.count - 1) / block * block)
                files["app.wal"] = confirmed + (arrived == 0
                    ? Data(count: full.count - start)
                    : Data(count: lastBlock - start) + full.suffix(full.count - lastBlock))
                try place(files, log: files["app.wal"]!)

                let reopened = try open()
                defer { try? reopened.close() }
                let what = "\(size) characters, \(name)"
                XCTAssertEqual(try reopened.fetchAll().compactMap { $0.storage["value"]?.intValue }, [1], what)
                _ = try reopened.insert(BlazeDataRecord(["value": .int(3)]))
                XCTAssertEqual(try reopened.fetchAll().count, 2, what)
            }
        }
    }

    /// The disk takes only the first part of a page. What was written before it is confirmed afterwards, and has to be
    /// there at the next open. The file size limit of the process makes the system stop the write for real.
    func testAWriteThatStopsPartWayDoesNotBlockTheNextOpen() throws {
        let key = SymmetricKey(size: .bits256)
        for confirmed in [0, 1, 2] {
            for room in [1, 15, 16, 20, 21, 1_000, 16 + block - 1] {
                for url in [file, log] { try? FileManager.default.removeItem(at: url) }
                let what = "\(confirmed) confirmed, room for \(room) bytes"
                let store = try PageStore(fileURL: file, key: key)
                for page in 0..<confirmed {
                    try store.writePageUnsynchronized(index: page, plaintext: Data("confirmed \(page)".utf8))
                    try store.synchronize()
                }
                try store.writePageUnsynchronized(index: 5, plaintext: Data("waiting".utf8))
                let size = try Data(contentsOf: log).count
                try withFileSizeLimit(size + room) {
                    XCTAssertThrowsError(try store.writePageUnsynchronized(index: 6, plaintext: Data("no room".utf8)), what) {
                        XCTAssertTrue($0.localizedDescription.contains("short write: \(room)/"), "\(what): \($0)")
                    }
                }
                try store.synchronize()
                store.simulateCrashForTests()

                let reopened: PageStore
                do { reopened = try PageStore(fileURL: file, key: key) } catch { XCTFail("\(what): \(error)"); continue }
                defer { reopened.close() }
                for page in 0..<confirmed {
                    XCTAssertEqual(try reopened.readPage(index: page), Data("confirmed \(page)".utf8), what)
                }
                XCTAssertEqual(try reopened.readPage(index: 5), Data("waiting".utf8), what)
                XCTAssertNil(try reopened.readPage(index: 6), what)
            }
        }
    }

    // MARK: - Helpers

    /// Files of this process cannot grow past `bytes` while `body` runs.
    private func withFileSizeLimit(_ bytes: Int, _ body: () throws -> Void) throws {
        #if canImport(Glibc)
        let resource = __rlimit_resource_t(RLIMIT_FSIZE.rawValue)
        #else
        let resource = RLIMIT_FSIZE
        #endif
        var original = rlimit()
        guard getrlimit(resource, &original) == 0 else { throw POSIXError(.EINVAL) }
        var lowered = rlimit(rlim_cur: rlim_t(bytes), rlim_max: original.rlim_max)
        // The default action of SIGXFSZ ends the process.
        let handler = signal(SIGXFSZ, SIG_IGN)
        defer {
            _ = setrlimit(resource, &original)
            _ = signal(SIGXFSZ, handler)
        }
        guard setrlimit(resource, &lowered) == 0 else { throw POSIXError(.EINVAL) }
        try body()
    }

    /// A log with one commit per confirmed page, then one commit with several pages. Returns where the last one starts.
    private func pageLog(confirmed: Int, last: Int, key: SymmetricKey, full: Bool = false) throws -> (files: [String: Data], start: Int) {
        for url in [file, log] { try? FileManager.default.removeItem(at: url) }
        let store = try PageStore(fileURL: file, key: key)
        for page in 0..<confirmed {
            try store.writePageUnsynchronized(index: page, plaintext: Data("confirmed \(page)".utf8))
            try store.synchronize()
        }
        let start = try Data(contentsOf: log).count
        for page in 0..<last {
            let text = full ? Data((0..<block - 37).map { UInt8($0 % 250 + 1) }) : Data("last \(page)".utf8)
            try store.writePageUnsynchronized(index: confirmed + page, plaintext: text)
        }
        try store.synchronize()
        let files = try contents()
        store.simulateCrashForTests()
        XCTAssertEqual(files["app.wal"]?.count, start + last * (16 + block) + WriteAheadLog.commitRecordSize)
        return (files, start)
    }

    private func contents() throws -> [String: Data] {
        try FileManager.default.contentsOfDirectory(atPath: tempDir.path).reduce(into: [:]) {
            $0[$1] = try Data(contentsOf: tempDir.appendingPathComponent($1))
        }
    }

    private func place(_ files: [String: Data], log: Data) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: tempDir.path) {
            try FileManager.default.removeItem(at: tempDir.appendingPathComponent(name))
        }
        for (name, data) in files { try (name == "app.wal" ? log : data).write(to: tempDir.appendingPathComponent(name)) }
    }
}

private extension Data {
    /// The same bytes with zeros in `range`.
    func replacing(_ range: Range<Int>) -> Data {
        var copy = Data(self)
        copy.replaceSubrange(range, with: Data(count: range.count))
        return copy
    }
}
