import Foundation
import XCTest
@testable import BlazeDBCore

/// 2.8.2 emptied the page of a deleted record at once and saved the catalog later. When the app was killed in between, the
/// catalog still listed the record. `restore(from:)` cannot tell that from a copy whose content is missing, and refused
/// the backup of such a database, after `backup(to:)` had reported success.
final class BackupAfterKilledDeleteTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("killed-delete-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        try? FileManager.default.removeItem(at: dir)
    }

    private func numbers(_ db: BlazeDBClient) throws -> [Int] {
        try db.fetchAll().compactMap { $0.storage["n"]?.intValue }.sorted()
    }

    func testTheBackupCanBeRestored() throws {
        for mvcc in [false, true] {
            let url = dir.appendingPathComponent("app-\(mvcc).blazedb"), copy = dir.appendingPathComponent("copy-\(mvcc).blazedb")
            func open() throws -> BlazeDBClient { try BlazeDBClient(name: "app", fileURL: url, password: "Killed-Delete-2026!") }
            var db = try open()
            db.setMVCCEnabled(mvcc)
            let large = String(repeating: "x", count: 9_000)
            let ids = try (0..<8).map { try db.insert(BlazeDataRecord(["n": .int($0), "text": .string($0 % 2 == 0 ? "small" : large)])) }
            try db.persist()
            for id in ids.suffix(2) {
                for page in try XCTUnwrap(db.collection.indexMap[id]) { try db.collection.store.deletePage(index: page) }
            }
            // Only in the log until the backup. It must not count as empty.
            _ = try db.insert(BlazeDataRecord(["n": .int(8), "text": .string(large)]))

            XCTAssertEqual(try db.backup(to: copy).recordCount, 7, "MVCC \(mvcc)")
            XCTAssertEqual(try numbers(db), [0, 1, 2, 3, 4, 5, 8], "MVCC \(mvcc)")
            XCTAssertEqual(try db.readAll().unreadable.count, 0, "MVCC \(mvcc)")

            _ = try db.insert(BlazeDataRecord(["n": .int(99)]))
            try db.restore(from: copy)
            XCTAssertEqual(try numbers(db), [0, 1, 2, 3, 4, 5, 8], "restored, MVCC \(mvcc)")
            try db.close()
            db = try open()
            XCTAssertEqual(try numbers(db), [0, 1, 2, 3, 4, 5, 8], "opened again, MVCC \(mvcc)")
            try db.close()
        }
    }

    /// A record that is damaged, not deleted, still makes restore refuse the backup.
    func testADamagedRecordIsNotTakenForADeletedOne() throws {
        let db = try BlazeDBClient(name: "app", fileURL: dir.appendingPathComponent("app.blazedb"), password: "Killed-Delete-2026!")
        defer { try? db.close() }
        let ids = try (0..<4).map { try db.insert(BlazeDataRecord(["n": .int($0)])) }
        try db.persist()
        try db.collection.store.writePage(index: XCTUnwrap(db.collection.indexMap[ids[3]]?.first), plaintext: Data("damaged".utf8))
        db.collection.recordCache.clear()
        let copy = dir.appendingPathComponent("copy.blazedb")
        _ = try db.backup(to: copy)
        XCTAssertNotNil(db.collection.indexMap[ids[3]])
        XCTAssertThrowsError(try db.restore(from: copy))
        XCTAssertEqual(try db.readAll().unreadable.map(\.id), [ids[3]])
    }
}
