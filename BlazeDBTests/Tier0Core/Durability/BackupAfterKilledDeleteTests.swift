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

    /// A database that still lists `count` deleted records. Its index has them too.
    private func databaseWithLeftovers(_ name: String, count: Int, size: Int = 10) throws -> (db: BlazeDBClient, kept: [UUID], deleted: [UUID]) {
        let db = try BlazeDBClient(name: "app", fileURL: dir.appendingPathComponent("\(name).blazedb"), password: "Killed-Delete-2026!")
        try db.createIndex(on: "tag")
        let ids = try (0..<count + 4).map { try db.insert(BlazeDataRecord(["n": .int($0), "tag": .string("old"), "text": .string(String(repeating: "x", count: size))])) }
        try db.persist()
        for id in ids.suffix(count) {
            for page in try XCTUnwrap(db.collection.indexMap[id]) { try db.collection.store.deletePage(index: page) }
            db.collection.recordCache.remove(id: id)
        }
        // 2.8.2 emptied them in the data file. Nothing in the log says so.
        try db.collection.store.checkpoint()
        return (db, Array(ids.prefix(4)), Array(ids.suffix(count)))
    }

    /// A rollback lists the deleted records again. If the backup had given their pages away, they would hold records of
    /// the transaction by then, and stay in the file under the deleted ids.
    func testABackupInATransactionLeavesNoTraceAfterARollback() throws {
        let (db, _, _) = try databaseWithLeftovers("transaction", count: 3)
        try db.beginTransaction()
        _ = try db.backup(to: dir.appendingPathComponent("inside.blazedb"))
        for n in 100..<120 { _ = try db.insert(BlazeDataRecord(["n": .int(n)])) }
        try db.rollbackTransaction()
        XCTAssertEqual(try numbers(db), [0, 1, 2, 3])

        let copy = dir.appendingPathComponent("after.blazedb")
        XCTAssertEqual(try db.backup(to: copy).recordCount, 4)
        try db.restore(from: copy)
        XCTAssertNoThrow(try db.vacuum())
        XCTAssertEqual(try numbers(db), [0, 1, 2, 3])
        try db.close()
    }

    /// The deleted id can be used again. Nothing tells under which index keys the deleted record was, so its id has to go
    /// from all of them. Otherwise the new record would be found under the old value.
    func testTheDeletedIdCanBeUsedAgain() throws {
        for mvcc in [false, true] {
            let (db, kept, deleted) = try databaseWithLeftovers("again-\(mvcc)", count: 3)
            defer { try? db.close() }
            db.setMVCCEnabled(mvcc)
            _ = try db.backup(to: dir.appendingPathComponent("copy-\(mvcc).blazedb"))
            for id in deleted { XCTAssertNil(try db.fetch(id: id), "MVCC \(mvcc)") }
            XCTAssertEqual(try db.collection.versionManager.getAllVisibleRecordIDs(snapshot: .max).count, mvcc ? 4 : 0)
            try db.insert(BlazeDataRecord(["n": .int(50), "tag": .string("new")]), id: deleted[0])
            XCTAssertEqual(try numbers(db), [0, 1, 2, 3, 50], "MVCC \(mvcc)")
            XCTAssertEqual(Set(try db.collection.fetch(byIndexedField: "tag", value: "old").compactMap { $0.storage["id"]?.uuidValue }), Set(kept), "MVCC \(mvcc)")
            XCTAssertEqual(try db.collection.fetch(byIndexedField: "tag", value: "new").count, 1, "MVCC \(mvcc)")
        }
    }

    /// The pages are given to new records at once. When the process dies before the catalog is saved, the catalog still
    /// lists the deleted record. The log has to say that it is gone, or it would list the page of a live record.
    func testAKillBeforeTheCatalogIsSavedDoesNotBringThemBack() throws {
        let (db, kept, deleted) = try databaseWithLeftovers("killed", count: 1, size: 9_000)
        let pages = try XCTUnwrap(db.collection.indexMap[deleted[0]])
        XCTAssertGreaterThan(pages.count, 2)
        try db.collection.removeLeftoversOfDeletes()
        // With MVCC on, any of the free pages can be the next one.
        db.collection.cachedDeletedPages = [pages[1]]
        let new = try db.insert(BlazeDataRecord(["n": .int(60), "tag": .string("new")]))
        XCTAssertEqual(db.collection.indexMap[new], [pages[1]])
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            let again = try BlazeDBClient(name: "app", fileURL: dir.appendingPathComponent("killed.blazedb"), password: "Killed-Delete-2026!")
            XCTAssertEqual(Set(again.collection.indexMap.keys), Set(kept + [new]))
            XCTAssertEqual(try numbers(again), [0, 1, 2, 3, 60])
            XCTAssertNoThrow(try again.vacuum())
            try again.close()
        }
    }

    func testABackupOfAClosedDatabaseSaysSo() throws {
        let (db, _, _) = try databaseWithLeftovers("closed", count: 1)
        try db.close()
        XCTAssertThrowsError(try db.backup(to: dir.appendingPathComponent("copy.blazedb"))) {
            guard case BlazeDBError.invalidInput = $0 else { return XCTFail("\($0)") }
        }
    }
}
