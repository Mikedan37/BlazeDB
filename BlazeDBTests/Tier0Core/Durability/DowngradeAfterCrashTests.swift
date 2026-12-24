import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// 2.8.2 does not know commit records. When it opens a database that crashed, it applies the pages of the
/// first commit in the log and then empties the log. The rest is lost, so the log must stay short.
final class DowngradeAfterCrashTests: XCTestCase {
    private let password = "Downgrade-2026-Strong!"
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("app.blazedb") }
    private var walURL: URL { dir.appendingPathComponent("app.wal") }

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        BlazeDBClient.clearCachedKey()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("downgrade-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: dir)
    }

    private func open() throws -> BlazeDBClient { try BlazeDBClient(name: "app", fileURL: url, password: password) }
    private func row(_ n: Int) -> BlazeDataRecord { BlazeDataRecord(["n": .int(n)]) }

    /// What opening with 2.8.2 does to the files.
    private func applyFirstCommitAndEmptyTheLog() throws {
        let wal = try WriteAheadLog(logURL: walURL)
        let first = try wal.replayCommits().first?.pages ?? []
        wal.close()
        let file = try FileHandle(forUpdating: url)
        for page in first {
            try file.seek(toOffset: UInt64(page.pageIndex * page.data.count))
            file.write(page.data)
        }
        try file.close()
        try Data().write(to: walURL)
    }

    private func readableAfterDowngrade(mvcc: Bool, _ write: (BlazeDBClient) throws -> Void) throws -> Int {
        let db = try open()
        db.setMVCCEnabled(mvcc)
        try write(db)
        db.collection.store.simulateCrashForTests()
        return try withExtendedLifetime(db) {
            try applyFirstCommitAndEmptyTheLog()
            let reopened = try open()
            defer { try? reopened.close() }
            return try reopened.readAll().records.count
        }
    }

    func testAtMostAboutOneHundredChangesAreLost() throws {
        let writes: [(name: String, count: Int, write: (BlazeDBClient) throws -> Void)] = [
            ("single inserts", 950, { db in for n in 0..<950 { try db.insert(self.row(n)) } }),
            ("small batches", 940, { db in for start in stride(from: 0, to: 940, by: 20) { try db.insertMany((start..<(start + 20)).map(self.row)) } })
        ]
        for mvcc in [false, true] {
            for (name, count, write) in writes {
                let readable = try readableAfterDowngrade(mvcc: mvcc, write)
                XCTAssertGreaterThanOrEqual(readable, count - 100, "\(name), mvcc=\(mvcc)")
                tearDown()
                try setUpWithError()
            }
        }
    }
}
