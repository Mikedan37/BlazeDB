import Foundation
import XCTest
@testable import BlazeDBCore

/// `StorageManager.performCleanup()` took every record for garbage, because it looked for ids stored as text.
final class StorageCleanupTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cleanup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        try? FileManager.default.removeItem(at: dir)
    }

    func testCleanupRemovesOnlyWhatADeleteLeftBehind() throws {
        for mvcc in [false, true] {
            let url = dir.appendingPathComponent("app-\(mvcc).blazedb")
            func open() throws -> BlazeDBClient { try BlazeDBClient(name: "app", fileURL: url, password: "Cleanup-2026!") }
            var db = try open()
            db.setMVCCEnabled(mvcc)
            let ids = try (0..<8).map { try db.insert(BlazeDataRecord(["n": .int($0)])) }
            try db.persist()
            // A kill between emptying the page of a deleted record and saving the catalog, and a damaged record.
            try db.collection.store.deletePage(index: XCTUnwrap(db.collection.indexMap[ids[6]]?.first))
            try db.collection.store.writePage(index: XCTUnwrap(db.collection.indexMap[ids[7]]?.first), plaintext: Data("damaged".utf8))
            db.collection.recordCache.clear()

            try StorageManager(collection: db.collection, fileURL: url).performCleanup()

            XCTAssertEqual(Set(try db.fetchAll().compactMap { $0.storage["id"]?.uuidValue }), Set(ids.prefix(6)), "MVCC \(mvcc)")
            XCTAssertNil(db.collection.indexMap[ids[6]], "the leftover is still listed, MVCC \(mvcc)")
            XCTAssertNotNil(db.collection.indexMap[ids[7]], "a damaged record was given up, MVCC \(mvcc)")
            try db.close()
            db = try open()
            XCTAssertEqual(try db.fetchAll().count, 6, "opened again, MVCC \(mvcc)")
            XCTAssertEqual(try db.readAll().unreadable.map(\.id), [ids[7]], "opened again, MVCC \(mvcc)")
            try db.close()
        }
    }
}
