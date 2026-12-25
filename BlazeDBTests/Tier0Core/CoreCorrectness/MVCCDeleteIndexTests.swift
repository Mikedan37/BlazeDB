//
//  MVCCDeleteIndexTests.swift
//  BlazeDB_Tier0 — a deleted id must leave the secondary indexes, or a record that
//  reuses the id is found under the deleted record's values.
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
        let db = try openDB(mvcc: true)
        defer { try? db.close() }
        try createIndexes(in: db)
        let (kept, deleted) = (UUID(), UUID())
        try db.insert(record(priority: 20), id: kept)
        try db.insert(record(priority: 10), id: deleted)
        var triggerRan = false
        db.createTrigger(name: "changes the priority", event: .beforeDelete) { [weak db] _, _ in
            try db?.updateFields(id: deleted, fields: ["priority": .int(20)])
            triggerRan = true
        }

        try db.delete(id: deleted)

        XCTAssertTrue(triggerRan)
        XCTAssertEqual(indexes(of: db), expectedIndexes([20: [kept]]))
    }

    #if DEBUG
    func testDeleteThatFailsToCommitLeavesTheIndexesAlone() throws {
        let db = try openDB(mvcc: true)
        defer { try? db.close() }
        try createIndexes(in: db)
        let (kept, id) = (UUID(), UUID())
        try db.insert(record(priority: 10), id: kept)
        try db.insert(record(priority: 10), id: id)

        PageStore._setSynchronizeFailureForTests(true)
        defer { PageStore._setSynchronizeFailureForTests(false) }
        XCTAssertThrowsError(try db.delete(id: id)) { error in
            XCTAssertEqual((error as NSError).domain, "PageStore.TestFault")
        }

        XCTAssertEqual(indexes(of: db), expectedIndexes([10: [kept, id]]))
    }
    #endif
}
