//
//  MVCCDeleteIndexTests.swift
//  BlazeDB_Tier0 — a deleted id must leave the indexes, or a record that reuses the id is
//  found under the deleted record's values. A delete that fails must leave the record as it
//  was: readable, and with its pages in use.
//

import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class MVCCDeleteIndexTests: XCTestCase {
    private typealias Indexes = [String: [CompoundIndexKey: Set<UUID>]]

    private var dir: URL!
    private let password = "MVCCDeleteIndex-Pass_123!"
    private var savedPBKDF2IterationsOverride: Int?

    override func setUpWithError() throws {
        try super.setUpWithError()
        // These tests cover index contents, not key derivation; keep each open cheap.
        savedPBKDF2IterationsOverride = KeyManager.currentTestPBKDF2IterationsOverride()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MVCCDeleteIndex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
        KeyManager.setTestPBKDF2IterationsOverride(savedPBKDF2IterationsOverride)
        try super.tearDownWithError()
    }

    /// The mode is not saved with the database, so every open sets it.
    private func openDB(mvcc: Bool) throws -> BlazeDBClient {
        let url = dir.appendingPathComponent("mvcc-\(mvcc ? "on" : "off").blazedb")
        let db = try BlazeDBClient(name: "mvcc_delete_index", fileURL: url, password: password)
        db.setMVCCEnabled(mvcc)
        return db
    }

    private func createIndexes(in db: BlazeDBClient) throws {
        try db.createIndex(on: "priority")
        try db.createIndex(on: ["status", "priority"])
    }

    private func record(priority: Int) -> BlazeDataRecord {
        BlazeDataRecord(["status": .string("open"), "priority": .int(priority)])
    }

    /// What `createIndexes` must hold when each priority has these records.
    private func expectedIndexes(_ idsByPriority: [Int: Set<UUID>]) -> Indexes {
        var expected: Indexes = ["priority": [:], "status+priority": [:]]
        for (priority, ids) in idsByPriority {
            let document = record(priority: priority).storage
            for fields in [["priority"], ["status", "priority"]] {
                let key = CompoundIndexKey.fromFields(document, fields: fields)
                expected[fields.joined(separator: "+")]?[key] = ids
            }
        }
        return expected
    }

    private func indexes(of db: BlazeDBClient) -> Indexes {
        let collection = db.collection
        return collection.queue.sync { collection.secondaryIndexes }
    }

    private func ids(inRange priority: Int, of db: BlazeDBClient) throws -> [UUID] {
        try db.query().whereRange("priority", min: .int(priority), max: .int(priority))
            .execute().records.compactMap { $0.storage["id"]?.uuidValue }
    }

    private func ids(equalTo priority: Int, in db: BlazeDBClient) throws -> [UUID] {
        try db.query().where("priority", equals: .int(priority))
            .execute().records.compactMap { $0.storage["id"]?.uuidValue }
    }

    private func ids(_ records: [BlazeDataRecord]) -> Set<UUID> {
        Set(records.compactMap { $0.storage["id"]?.uuidValue })
    }

    private func beginTransaction(on db: BlazeDBClient) -> MVCCTransaction {
        MVCCTransaction(versionManager: db.collection.versionManager, pageStore: db.collection.store)
    }

    /// Deletes one of two records with priority 10 and the only one with priority 20, then uses the
    /// id of the latter again.
    private func assertDeletedIdsLeaveTheIndexes(
        reopen: Bool = false,
        line: UInt = #line,
        deleting delete: (BlazeDBClient, [UUID]) throws -> Void
    ) throws {
        for mvcc in [false, true] {
            let mode = "MVCC \(mvcc ? "on" : "off")"
            var db = try openDB(mvcc: mvcc)
            try createIndexes(in: db)
            let (kept, shared, reused) = (UUID(), UUID(), UUID())
            try db.insert(record(priority: 10), id: kept)
            try db.insert(record(priority: 10), id: shared)
            try db.insert(record(priority: 20), id: reused)

            try delete(db, [shared, reused])
            if reopen {
                try db.close()
                db = try openDB(mvcc: mvcc)
            }
            XCTAssertEqual(indexes(of: db), expectedIndexes([10: [kept]]), "\(mode): after the delete", line: line)

            try db.insert(record(priority: 30), id: reused)
            XCTAssertEqual(try ids(inRange: 20, of: db), [], "\(mode): range on the deleted value", line: line)
            XCTAssertEqual(try ids(equalTo: 20, in: db), [], "\(mode): equality on the deleted value", line: line)
            XCTAssertEqual(try ids(inRange: 30, of: db), [reused], "\(mode): range on the new value", line: line)
            XCTAssertEqual(try ids(equalTo: 30, in: db), [reused], "\(mode): equality on the new value", line: line)
            try db.close()
        }
    }

    func testDeleteRemovesTheIdFromEveryIndex() throws {
        try assertDeletedIdsLeaveTheIndexes { db, ids in
            for id in ids { try db.delete(id: id) }
        }
    }

    func testDeleteManyWhereRemovesTheIdsFromEveryIndex() throws {
        try assertDeletedIdsLeaveTheIndexes { db, ids in
            _ = try db.deleteMany(where: { record in
                guard let id = record.storage["id"]?.uuidValue else { return false }
                return ids.contains(id)
            })
        }
    }

    func testDeletedIdIsNotInTheSavedIndexes() throws {
        try assertDeletedIdsLeaveTheIndexes(reopen: true) { db, ids in
            for id in ids { try db.delete(id: id) }
        }
    }

    /// `delete` reads the record before the trigger runs, so its copy has the old priority.
    func testDeleteRemovesTheIdWhenATriggerChangedTheIndexedValue() throws {
        for mvcc in [false, true] {
            let mode = "MVCC \(mvcc ? "on" : "off")"
            let db = try openDB(mvcc: mvcc)
            defer { try? db.close() }
            try createIndexes(in: db)
            try db.collection.createRangeIndex(on: "priority")
            let (kept, deleted) = (UUID(), UUID())
            try db.insert(record(priority: 20), id: kept)
            try db.insert(record(priority: 10), id: deleted)
            var triggerRan = false
            db.createTrigger(name: "changes the priority", event: .beforeDelete) { [weak db] _, _ in
                try db?.updateFields(id: deleted, fields: ["priority": .int(20)])
                triggerRan = true
            }

            try db.delete(id: deleted)

            XCTAssertTrue(triggerRan, mode)
            XCTAssertEqual(indexes(of: db), expectedIndexes([20: [kept]]), mode)
            let rangeIndex = try XCTUnwrap(db.collection.btreeIndexManager.getIndex(for: "priority"), mode)
            XCTAssertEqual(rangeIndex.allValuesSorted(), [kept], "\(mode): range index")
        }
    }

    func testTransactionDeleteStaysAfterCommitAndIsUndoneByRollback() throws {
        let db = try openDB(mvcc: true)
        defer { try? db.close() }
        let (kept, committed, rolledBack) = (UUID(), UUID(), UUID())
        for id in [kept, committed, rolledBack] { try db.insert(record(priority: 10), id: id) }

        /// The transaction itself no longer sees the record.
        func transaction(deleting id: UUID, leaves others: Set<UUID>) throws -> MVCCTransaction {
            let tx = beginTransaction(on: db)
            try tx.delete(recordID: id)
            XCTAssertNil(try tx.read(recordID: id))
            XCTAssertEqual(try ids(tx.readAll()), others)
            XCTAssertThrowsError(try tx.delete(recordID: id)) { error in
                guard case .recordNotFound(let missing, _, _)? = error as? BlazeDBError else {
                    return XCTFail("unexpected error: \(error)")
                }
                XCTAssertEqual(missing, id)
            }
            return tx
        }

        try transaction(deleting: committed, leaves: [kept, rolledBack]).commit()
        XCTAssertNil(try beginTransaction(on: db).read(recordID: committed))
        XCTAssertEqual(try ids(beginTransaction(on: db).readAll()), [kept, rolledBack])

        try transaction(deleting: rolledBack, leaves: [kept]).rollback()
        XCTAssertEqual(try beginTransaction(on: db).read(recordID: rolledBack)?.storage["priority"]?.intValue, 10)
        XCTAssertEqual(try ids(beginTransaction(on: db).readAll()), [kept, rolledBack])
    }

    func testTransactionThatDeletesAndThenWritesARecordKeepsTheNewVersion() throws {
        let db = try openDB(mvcc: true)
        defer { try? db.close() }
        let id = UUID()
        try db.insert(record(priority: 10), id: id)

        let tx = beginTransaction(on: db)
        try tx.delete(recordID: id)
        try tx.write(recordID: id, record: record(priority: 20))
        try tx.commit()

        XCTAssertEqual(try beginTransaction(on: db).read(recordID: id)?.storage["priority"]?.intValue, 20)
    }

    /// The second commit is on disk before it finds the record gone, so it must still publish its write.
    func testTransactionCommitsWhenAnotherOneAlreadyDeletedTheSameRecord() throws {
        let db = try openDB(mvcc: true)
        defer { try? db.close() }
        let (deleted, written) = (UUID(), UUID())
        for id in [deleted, written] { try db.insert(record(priority: 10), id: id) }

        // The older one commits first. The other way round, its snapshot would still show the record.
        let first = beginTransaction(on: db)
        let second = beginTransaction(on: db)
        try first.delete(recordID: deleted)
        try second.delete(recordID: deleted)
        try second.write(recordID: written, record: record(priority: 20))
        try first.commit()
        XCTAssertNoThrow(try second.commit())

        let later = beginTransaction(on: db)
        XCTAssertNil(try later.read(recordID: deleted))
        XCTAssertEqual(try later.read(recordID: written)?.storage["priority"]?.intValue, 20)
    }

    #if DEBUG
    private func assertDeleteFailsToCommit(_ id: UUID, in db: BlazeDBClient, line: UInt = #line) {
        PageStore._setSynchronizeFailureForTests(true)
        defer { PageStore._setSynchronizeFailureForTests(false) }
        XCTAssertThrowsError(try db.delete(id: id), line: line) { error in
            XCTAssertEqual((error as NSError).domain, "PageStore.TestFault", line: line)
        }
    }

    func testDeleteThatFailsToCommitLeavesTheIndexesAlone() throws {
        let db = try openDB(mvcc: true)
        defer { try? db.close() }
        try createIndexes(in: db)
        let (kept, id) = (UUID(), UUID())
        try db.insert(record(priority: 10), id: kept)
        try db.insert(record(priority: 10), id: id)

        assertDeleteFailsToCommit(id, in: db)

        XCTAssertEqual(indexes(of: db), expectedIndexes([10: [kept, id]]))
    }

    func testDeleteThatFailsToCommitLeavesTheRecordReadable() throws {
        let db = try openDB(mvcc: true)
        defer { try? db.close() }
        try createIndexes(in: db)
        // With a single record, `fetchAll` would read the catalog and find it in any case.
        let (kept, id) = (UUID(), UUID())
        try db.insert(record(priority: 10), id: kept)
        try db.insert(record(priority: 20), id: id)

        assertDeleteFailsToCommit(id, in: db)

        XCTAssertEqual(try db.fetch(id: id)?.storage["priority"]?.intValue, 20)
        XCTAssertEqual(try ids(db.fetchAll()), [kept, id])
        XCTAssertEqual(try ids(equalTo: 20, in: db), [id])
        XCTAssertEqual(try ids(inRange: 20, of: db), [id])

        try db.delete(id: id)

        XCTAssertNil(try db.fetch(id: id))
        XCTAssertEqual(try ids(db.fetchAll()), [kept])
        XCTAssertEqual(try ids(equalTo: 20, in: db), [])
        XCTAssertEqual(try ids(inRange: 20, of: db), [])
        XCTAssertEqual(indexes(of: db), expectedIndexes([10: [kept]]))
    }

    /// Version GC frees the pages of deleted versions, and the next insert overwrites them.
    func testVersionGCAfterADeleteThatFailedToCommitKeepsThePagesOfTheRecord() throws {
        var db = try openDB(mvcc: true)
        let id = UUID()
        var priorities = [UUID(): 10, id: 20]
        for (id, priority) in priorities { try db.insert(record(priority: priority), id: id) }
        func assertEveryRecordReadsBack(_ message: String) {
            for (id, priority) in priorities {
                XCTAssertEqual(try db.fetch(id: id)?.storage["priority"]?.intValue, priority, message)
            }
        }
        assertDeleteFailsToCommit(id, in: db)

        // A snapshot from before the delete would keep the version, so the reader begins after it.
        let reader = beginTransaction(on: db)
        let versionManager = db.collection.versionManager
        XCTAssertEqual(versionManager.garbageCollect(), 0, "versions removed")
        XCTAssertEqual(versionManager.pageGC.getStats().freePagesAvailable, 0, "pages freed")

        for priority in [30, 40, 50] {
            let new = UUID()
            try db.insert(record(priority: priority), id: new)
            priorities[new] = priority
        }
        XCTAssertEqual(try reader.read(recordID: id)?.storage["priority"]?.intValue, 20, "open snapshot")
        try reader.rollback()

        assertEveryRecordReadsBack("before the reopen")
        try db.close()
        db = try openDB(mvcc: true)
        assertEveryRecordReadsBack("after the reopen")
        try db.close()
    }
    #endif
}
