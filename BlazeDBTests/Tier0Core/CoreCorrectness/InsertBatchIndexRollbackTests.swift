//
//  InsertBatchIndexRollbackTests.swift
//  BlazeDB_Tier0 — a batch insert that throws must leave the indexes matching indexMap.
//

import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class InsertBatchIndexRollbackTests: XCTestCase {
    private typealias Indexes = [String: [CompoundIndexKey: Set<UUID>]]

    private var dbURL: URL!
    private var password: String { "IndexRollback-Pass_123!" }
    private var savedPBKDF2IterationsOverride: Int?

    override func setUpWithError() throws {
        try super.setUpWithError()
        // These tests cover index contents, not key derivation; keep each open cheap.
        savedPBKDF2IterationsOverride = KeyManager.currentTestPBKDF2IterationsOverride()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("InsertBatchIndexRollback-\(UUID().uuidString).blazedb")
        try? FileManager.default.removeItem(at: dbURL)
    }

    override func tearDownWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(savedPBKDF2IterationsOverride)
        if let dbURL {
            let base = dbURL.deletingPathExtension()
            for ext in ["blazedb", "meta", "wal", "salt", "indexes"] {
                try? FileManager.default.removeItem(at: base.appendingPathExtension(ext))
            }
            try? FileManager.default.removeItem(at: dbURL)
        }
        try super.tearDownWithError()
    }

    private func openDB() throws -> BlazeDBClient {
        try BlazeDBClient(name: "index_rollback", fileURL: dbURL, password: password)
    }

    private func record(id: UUID, status: String, priority: Int = 5) -> BlazeDataRecord {
        BlazeDataRecord([
            "id": .uuid(id),
            "title": .string("ticket"),
            "status": .string(status),
            "priority": .int(priority),
        ])
    }

    private func createIndexes(in db: BlazeDBClient) throws {
        try db.createIndex(on: "status")
        try db.createIndex(on: ["status", "priority"])
    }

    /// What `createIndexes` must hold when each status has these records, all with priority 5.
    private func expectedIndexes(_ idsByStatus: [String: Set<UUID>]) -> Indexes {
        var expected: Indexes = ["status": [:], "status+priority": [:]]
        for (status, ids) in idsByStatus {
            let document: [String: BlazeDocumentField] = ["status": .string(status), "priority": .int(5)]
            for fields in [["status"], ["status", "priority"]] {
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

    private func ids(in db: BlazeDBClient, field: String, value: AnyHashable) throws -> [UUID] {
        try db.collection.fetch(byIndexedField: field, value: value).compactMap { $0.storage["id"]?.uuidValue }
    }

    func testInsertMany_success_fillsIndexesAndTheSavedCatalog() throws {
        var db = try openDB()
        try createIndexes(in: db)
        let (existing, first, second, third) = (UUID(), UUID(), UUID(), UUID())
        let withoutPriority = UUID()
        try db.insert(record(id: existing, status: "open"), id: existing)

        let returned = try db.insertMany([
            record(id: first, status: "open"),
            record(id: second, status: "open"),
            record(id: third, status: "closed"),
            BlazeDataRecord(["id": .uuid(withoutPriority), "status": .string("open")]),
        ])

        var expected = expectedIndexes(["open": [existing, first, second], "closed": [third]])
        // A record that lacks a field of a compound index is not in that index.
        let open = CompoundIndexKey.fromFields(["status": .string("open")], fields: ["status"])
        expected["status"]?[open]?.insert(withoutPriority)
        XCTAssertEqual(returned, [first, second, third, withoutPriority])
        XCTAssertEqual(indexes(of: db), expected)
        try db.close()

        db = try openDB()
        XCTAssertEqual(indexes(of: db), expected, "after reopen")
        try db.close()
    }

    #if DEBUG
    private func withSynchronizeFailure(_ body: () throws -> Void) throws {
        PageStore._setSynchronizeFailureForTests(true)
        defer { PageStore._setSynchronizeFailureForTests(false) }
        try body()
    }

    func testInsertMany_synchronizeFailure_indexLookupDoesNotReturnTheFailedRecord() throws {
        let db = try openDB()
        defer { try? db.close() }
        try db.createIndex(on: "age")
        let id = UUID()

        try withSynchronizeFailure {
            XCTAssertThrowsError(try db.insertMany([BlazeDataRecord(["id": .uuid(id), "age": .int(30)])]))
        }
        try db.insert(BlazeDataRecord(["age": .int(99)]), id: id)

        XCTAssertEqual(try ids(in: db, field: "age", value: 30), [], "the record that has this id now has age 99")
        XCTAssertEqual(try ids(in: db, field: "age", value: 99), [id])
    }

    func testInsertMany_retryAfterSynchronizeFailure_indexesEachRecordOnce() throws {
        let db = try openDB()
        defer { try? db.close() }
        try createIndexes(in: db)
        let (existing, first, second, third) = (UUID(), UUID(), UUID(), UUID())
        try db.insert(record(id: existing, status: "open"), id: existing)
        let batch = [
            record(id: first, status: "open"),
            record(id: second, status: "open"),
            record(id: third, status: "closed"),
        ]

        try withSynchronizeFailure { XCTAssertThrowsError(try db.insertMany(batch)) }
        XCTAssertEqual(indexes(of: db), expectedIndexes(["open": [existing]]), "after the failure")

        XCTAssertEqual(try db.insertMany(batch), [first, second, third])
        XCTAssertEqual(
            indexes(of: db),
            expectedIndexes(["open": [existing, first, second], "closed": [third]]),
            "after the retry"
        )
        let open = try ids(in: db, field: "status", value: "open")
        XCTAssertEqual(open.count, 3)
        XCTAssertEqual(Set(open), [existing, first, second])
        XCTAssertEqual(try ids(in: db, field: "status", value: "closed"), [third])
    }

    /// Calls `insertBatch` itself, so that nothing the client does after a throw hides a batch that
    /// does not restore the maps.
    func testInsertBatch_failureAtAnyPoint_leavesEveryIndexAsItWas() throws {
        let db = try openDB()
        defer { try? db.close() }
        try createIndexes(in: db)
        let collection = db.collection
        let search = InvertedIndex()
        collection.cachedSearchIndex = search
        collection.cachedSearchIndexedFields = ["title"]
        for status in ["open", "closed"] {
            let id = UUID()
            try db.insert(record(id: id, status: status), id: id)
        }

        func assertUnchanged(
            _ point: String,
            batch: [BlazeDataRecord],
            line: UInt = #line,
            expectedError: (Error) -> Bool
        ) {
            let indexMapBefore = collection.indexMap
            let indexesBefore = indexes(of: db)
            let foundBefore = Set(search.search(query: "ticket", in: ["title"]).map { $0.id })
            XCTAssertThrowsError(try collection.insertBatch(batch), point, line: line) { error in
                XCTAssertTrue(expectedError(error), "\(point): unexpected \(error)", line: line)
            }
            XCTAssertEqual(collection.indexMap, indexMapBefore, "\(point): indexMap", line: line)
            XCTAssertEqual(indexes(of: db), indexesBefore, "\(point): secondary indexes", line: line)
            let found = Set(search.search(query: "ticket", in: ["title"]).map { $0.id })
            XCTAssertEqual(found, foundBefore, "\(point): search index", line: line)
        }
        func isForcedFailure(_ error: Error) -> Bool { (error as NSError).domain == "PageStore.TestFault" }

        try withSynchronizeFailure {
            assertUnchanged(
                "synchronize fails",
                batch: [record(id: UUID(), status: "open"), record(id: UUID(), status: "new")],
                expectedError: isForcedFailure
            )
        }

        let repeated = UUID()
        assertUnchanged(
            "second record repeats an id",
            batch: [record(id: repeated, status: "open"), record(id: repeated, status: "new")],
            expectedError: { if case BlazeDBError.recordExists = $0 { return true } else { return false } }
        )

        // insertBatch drops a catalog entry whose page holds no record when it gets that page.
        let stale = UUID()
        let stalePage = collection.nextPageIndex
        let staleKey = CompoundIndexKey.fromFields(["status": .string("open")], fields: ["status"])
        collection.indexMap[stale] = [stalePage]
        collection.secondaryIndexes["status"]?[staleKey]?.insert(stale)
        DynamicCollection._forceAllocatedPageAfterSkippingForTests(skips: 0, page: stalePage)
        defer { DynamicCollection._clearForcedAllocatedPageForTests() }
        try withSynchronizeFailure {
            assertUnchanged(
                "synchronize fails after a stale entry was dropped",
                batch: [record(id: UUID(), status: "open")],
                expectedError: isForcedFailure
            )
        }
        collection.secondaryIndexes["status"]?[staleKey]?.remove(stale)

        collection.indexMap[stale] = [Int.max]
        assertUnchanged(
            "no page index is left",
            batch: [record(id: UUID(), status: "open")],
            expectedError: { ($0 as NSError).code == 5001 }
        )
        collection.indexMap[stale] = nil
    }
    #endif
}
