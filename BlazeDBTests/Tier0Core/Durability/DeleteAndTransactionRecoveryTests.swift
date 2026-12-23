import Foundation
import XCTest
@testable import BlazeDBCore

/// Deleted data stays deleted, and an interrupted transaction leaves the data from before it.
final class DeleteAndTransactionRecoveryTests: XCTestCase {
    private let password = "DeleteTxnRecovery-2026!"
    private var tempDir: URL!
    private var url: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("delete-txn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        url = tempDir.appendingPathComponent("d.blazedb")
    }

    override func tearDown() {
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: tempDir)
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        super.tearDown()
    }

    private func open() throws -> BlazeDBClient {
        try BlazeDBClient(name: "DeleteTxn", fileURL: url, password: password)
    }

    private func record(_ value: Int, size: Int = 0) -> BlazeDataRecord {
        BlazeDataRecord(["value": .int(value), "text": .string(String(repeating: "t", count: size))])
    }

    func testCheckpointDoesNotRestoreADeletedPage() throws {
        let db = try open()
        defer { try? db.close() }
        let ids = try (0..<5).map { try db.insert(record($0, size: $0 == 2 ? 9_000 : 10)) }
        let pages = try XCTUnwrap(db.collection.indexMap[ids[2]])
        XCTAssertGreaterThan(pages.count, 1)
        try db.delete(id: ids[2])
        try db.persist()
        try db.collection.store.checkpoint()
        let bytes = try Data(contentsOf: url)
        for page in pages {
            XCTAssertTrue(bytes[page * 4096..<(page + 1) * 4096].allSatisfy { $0 == 0 }, "deleted page \(page) came back")
        }
        XCTAssertEqual(try db.fetchAll().count, 4)
    }

    #if DEBUG
    /// The process dies inside a transaction that deleted, replaced and added records.
    func testCrashInsideTransactionRestoresEveryRecordFromBeforeIt() throws {
        let db = try open()
        var before: [UUID: Int] = [:]
        for i in 0..<12 { before[try db.insert(record(i, size: i % 3 == 0 ? 9_000 : 20))] = i }
        let ids = before.keys.sorted { before[$0]! < before[$1]! }

        try db.beginTransaction()
        for id in ids.prefix(6) { try db.delete(id: id) }
        _ = try db.insertMany((100..<108).map { record($0, size: 5_000) })
        try db.update(id: ids[8], with: record(999, size: 12_000))
        try db.collection.store.synchronize()
        db.collection.store.simulateCrashForTests()

        try withExtendedLifetime(db) {
            let reopened = try open()
            defer { try? reopened.close() }
            XCTAssertEqual(try reopened.fetchAll().count, 12)
            for (id, value) in before {
                XCTAssertEqual(try reopened.fetch(id: id)?.storage["value"]?.intValue, value, "record \(value)")
            }
        }
    }

    /// The process dies while the backup is still being copied, before the state file exists.
    func testHalfWrittenBackupIsNotRestored() throws {
        let db = try open()
        let ids = try (0..<10).map { try db.insert(record($0)) }
        try db.persist()
        try db.collection.store.checkpoint()
        let backup = db.transactionBackupURL
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            try Data(contentsOf: url).prefix(4096).write(to: backup)
            let reopened = try open()
            defer { try? reopened.close() }
            XCTAssertEqual(try reopened.fetchAll().count, 10)
            XCTAssertNotNil(try reopened.fetch(id: ids[9]))
            XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        }
    }
    #endif
}
