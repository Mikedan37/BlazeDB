import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// A log that cannot be read right now may hold acknowledged writes. Open must throw and keep it.
final class UnreadableWALTests: XCTestCase {
    private let password = "UnreadableWAL-2026!"
    private let operations: Set = ["wal_fstat", "wal_pread_magic", "wal_pread_header", "wal_pread_data", "wal_pread_commit"]
    private let pages = [Data(repeating: 0xA1, count: 4096), Data(repeating: 0xA2, count: 4096), Data(repeating: 0xA3, count: 4096)]
    /// One page record and its commit record.
    private let stride = 16 + 4096 + WriteAheadLog.commitRecordSize
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("app.blazedb") }
    private var walURL: URL { dir.appendingPathComponent("app.wal") }

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        BlazeDBClient.clearCachedKey()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("unreadable-wal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        WriteAheadLog._setReadFailureForTests(nil)
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Every read of the log

    func testAnyFailedReadOfACompleteLogKeepsIt() throws {
        let log = try makeLog()
        try assertEveryFailedReadKeeps(log)
        try assertOpenApplies(log, pages: 3)
    }

    func testAnyFailedReadOfALogWithATornTailKeepsIt() throws {
        let log = try makeLog().prefix(2 * stride + 100)
        try assertEveryFailedReadKeeps(log)
        try assertOpenApplies(log, pages: 2)
    }

    /// Damage in the middle is found by reading on after it, and those reads can fail too.
    func testAnyFailedReadOfADamagedLogIsNotTakenForATornTail() throws {
        var log = try makeLog()
        log[stride + 16] ^= 0xFF
        let reads = try assertEveryFailedReadKeeps(log)
        XCTAssertEqual(reads.suffix(3), ["wal_pread_data", "wal_pread_magic", "wal_pread_magic"], "the test needs reads after the damage")
        try write(log)
        XCTAssertThrowsError(try openStore()) { error in
            guard case WALError.midLogCorruption = error else { return XCTFail("unexpected error: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: walURL), log)
    }

    /// The end of the file is no failed read, wherever a crash cut the last commit off.
    func testIncompleteLastCommitIsStillDropped() throws {
        let log = try makeLog()
        for tail in [1, 4, 15, 16, 100, 16 + 4096, 16 + 4096 + 4, stride - 1] {
            try assertOpenApplies(log.prefix(2 * stride + tail), pages: 2, "\(tail) bytes of the last commit")
        }
    }

    /// The search for page records after the damage must stop at the end of the file too.
    func testDamagedLastCommitWithStrayBytesIsStillDropped() throws {
        var log = try makeLog()
        log[2 * stride + 16] ^= 0xFF
        for stray in 1...3 {
            try assertOpenApplies(log + Data(repeating: 0, count: stray), pages: 2, "\(stray) stray bytes")
        }
    }

    // MARK: - Through the client

    func testWritesAreBackOnceTheLogCanBeReadAgain() throws {
        try assertClientKeepsWrites(whenReadsFailWith: EIO) { _ in }
    }

    /// iOS refuses reads of a protected file while the device is locked.
    func testLogThatMayNotBeReadIsPermissionDenied() throws {
        try assertClientKeepsWrites(whenReadsFailWith: EPERM) { error in
            guard case BlazeDBError.permissionDenied = error else { return XCTFail("unexpected error: \(error)") }
        }
    }

    // MARK: - Closing

    /// The log may stay unreadable. A checkpoint that fails keeps the pages in memory, and close saves them.
    func testCloseSavesPagesFromMemoryAndKeepsAnUnreadableLog() throws {
        let key = SymmetricKey(size: .bits256)
        let store = try PageStore(fileURL: url, key: key)
        try store.writePageUnsynchronized(index: 0, plaintext: Data("saved".utf8))
        try store.synchronize()
        let log = try Data(contentsOf: walURL)
        XCTAssertGreaterThan(log.count, 0, "the test needs a log")
        XCTAssertEqual(try Data(contentsOf: url).count, 0, "the page must be in memory and in the log only")

        WriteAheadLog._setReadFailureForTests { _ in (result: -1, errno: EIO) }
        XCTAssertThrowsError(try store.checkpoint())
        XCTAssertEqual(try Data(contentsOf: walURL), log, "the failed checkpoint changed the log")
        store.close()
        WriteAheadLog._setReadFailureForTests(nil)
        XCTAssertEqual(try Data(contentsOf: walURL), log)

        let withoutLog = try PageStore(fileURL: url, key: key, enableWAL: false)
        defer { withoutLog.close() }
        XCTAssertEqual(try withoutLog.readPage(index: 0), Data("saved".utf8))
    }

    // MARK: - Helpers

    /// Three commits of one page each.
    private func makeLog() throws -> Data {
        let wal = try WriteAheadLog(logURL: walURL)
        for (index, page) in pages.enumerated() { try wal.append(pageIndex: index, data: page) }
        wal.close()
        let log = try Data(contentsOf: walURL)
        XCTAssertEqual(log.count, 3 * stride)
        return log
    }

    /// The files a crash leaves when nothing was copied into the data file yet.
    private func write(_ log: Data) throws {
        try Data().write(to: url)
        try log.write(to: walURL)
    }

    /// Closes the store again, so an open that should have failed does not block the next one.
    private func openStore() throws {
        try PageStore(fileURL: url, key: SymmetricKey(size: .bits256)).close()
    }

    private func assertOpenApplies(
        _ log: Data, pages count: Int, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
    ) throws {
        try write(log)
        try openStore()
        XCTAssertEqual(try Data(contentsOf: url), Data(pages.prefix(count).joined()), message, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: walURL).count, 0, message, file: file, line: line)
    }

    /// Opens the store once for every read of `log` and every fault, with only that read failing.
    /// Returns the operations of those reads.
    @discardableResult
    private func assertEveryFailedReadKeeps(_ log: Data, file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        try write(log)
        var reads: [String] = []
        WriteAheadLog._setReadFailureForTests { reads.append($0); return nil }
        defer { WriteAheadLog._setReadFailureForTests(nil) }
        let wal = try WriteAheadLog(logURL: walURL)
        _ = try? wal.replay()
        wal.close()
        XCTAssertEqual(Set(reads), operations, file: file, line: line)

        for (index, operation) in reads.enumerated() {
            // One byte is fewer than any read asks for. A short read has no errno and is reported as EIO.
            let faults: [(result: Int, errno: Int32)] = operation == "wal_fstat" ? [(-1, ENXIO)] : [(-1, ENXIO), (1, 0)]
            for fault in faults {
                let name = "read \(index) (\(operation)) returning \(fault.result)"
                try write(log)
                var next = 0
                WriteAheadLog._setReadFailureForTests { _ in
                    defer { next += 1 }
                    return next == index ? fault : nil
                }
                XCTAssertThrowsError(try openStore(), name, file: file, line: line) { error in
                    guard case PageStore.IOError.posix(let failed, _, let code, _, _, _) = error else {
                        return XCTFail("\(name): unexpected error: \(error)", file: file, line: line)
                    }
                    XCTAssertEqual(failed, operation, name, file: file, line: line)
                    XCTAssertEqual(code, fault.result < 0 ? ENXIO : EIO, name, file: file, line: line)
                }
                XCTAssertTrue(try Data(contentsOf: walURL) == log, "\(name) changed the log", file: file, line: line)
            }
        }
        return reads
    }

    private func assertClientKeepsWrites(
        whenReadsFailWith code: Int32, file: StaticString = #filePath, line: UInt = #line, _ check: (Error) -> Void
    ) throws {
        func open() throws -> BlazeDBClient { try BlazeDBClient.open(at: url, password: password) }
        let db = try open()
        let first = try db.insert(BlazeDataRecord(["value": .int(1)]))
        try db.persist()
        let second = try db.insert(BlazeDataRecord(["value": .int(2)]))
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            let log = try Data(contentsOf: walURL)
            XCTAssertGreaterThan(log.count, 0, "the test needs a log to replay", file: file, line: line)
            WriteAheadLog._setReadFailureForTests { $0 == "wal_fstat" ? nil : (result: -1, errno: code) }
            XCTAssertThrowsError(try open().close(), file: file, line: line, check)
            WriteAheadLog._setReadFailureForTests(nil)
            XCTAssertTrue(try Data(contentsOf: walURL) == log, "the failed open changed the log", file: file, line: line)

            let reopened = try open()
            XCTAssertEqual(try reopened.fetch(id: first)?.storage["value"]?.intValue, 1, file: file, line: line)
            XCTAssertEqual(try reopened.fetch(id: second)?.storage["value"]?.intValue, 2, file: file, line: line)
            try reopened.close()
        }
    }
}
