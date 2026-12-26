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

/// 2.8.2 does not know commit records. It applies the pages of the first commit in a log and then empties the log, so
/// the rest is lost. It refuses a log with a start (`MissingWriteAheadLogTests`), but the log has none while the
/// catalog cannot be saved. The log must stay short for that, and for the memory and the time of the next open.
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
    private func applyFirstCommitAndEmptyTheLog(key: SymmetricKey) throws {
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
        // It drops what it does not know from the catalog.
        let meta = url.deletingPathExtension().appendingPathExtension("meta")
        let layout = try StorageLayout.loadSecure(from: meta, signingKey: key)
        try FileManager.default.removeItem(at: meta)
        try layout.saveSecure(to: meta, signingKey: key)
    }

    /// How many rows are missing, outdated or back after 2.8.2 opened what a crash left.
    private func changesLost(mvcc: Bool, _ write: (BlazeDBClient) throws -> Void) throws -> Int {
        let db = try open()
        db.setMVCCEnabled(mvcc)
        try write(db)
        let expected = Set(try db.fetchAll().compactMap { $0.storage["n"]?.intValue })
        db.collection.store.simulateCrashForTests()
        return try withExtendedLifetime(db) {
            try applyFirstCommitAndEmptyTheLog(key: db.encryptionKey)
            let reopened = try open()
            defer { try? reopened.close() }
            let kept = Set(try reopened.readAll().records.compactMap { $0.storage["n"]?.intValue })
            return max(expected.subtracting(kept).count, kept.subtracting(expected).count)
        }
    }

    func testAtMostAboutOneHundredChangesAreLost() throws {
        func rows(_ range: Range<Int>) -> [BlazeDataRecord] { range.map(row) }
        let writes: [(name: String, write: (BlazeDBClient) throws -> Void)] = [
            ("single inserts", { db in for n in 0..<950 { try db.insert(self.row(n)) } }),
            ("small batches", { db in for start in stride(from: 0, to: 940, by: 20) { try db.insertMany(rows(start..<(start + 20))) } }),
            // A batch saves the catalog, which must not restart the count while the log is kept.
            ("a batch between single inserts", { db in
                for n in 0..<90 { try db.insert(self.row(n)) }
                try db.insertMany(rows(90..<91))
                for n in 91..<190 { try db.insert(self.row(n)) }
            }),
            ("a batch between updates", { db in
                let ids = try db.insertMany(rows(0..<300))
                for n in 0..<90 { try db.updateFields(id: ids[n], fields: ["n": .int(1_000 + n)]) }
                try db.insertMany(rows(300..<301))
                for n in 90..<189 { try db.updateFields(id: ids[n], fields: ["n": .int(1_000 + n)]) }
            }),
            ("small batches of deletes", { db in
                let ids = try db.insertMany(rows(0..<300))
                for start in stride(from: 0, to: 190, by: 10) { _ = try db.deleteMany(ids: Array(ids[start..<(start + 10)])) }
            })
        ]
        for mvcc in [false, true] {
            for (name, write) in writes {
                XCTAssertLessThanOrEqual(try changesLost(mvcc: mvcc, write), 100, "\(name), mvcc=\(mvcc)")
                tearDown()
                try setUpWithError()
            }
        }
    }
}
