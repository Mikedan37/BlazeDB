//
//  SubqueryCacheIdentityTests.swift
//  BlazeDBTests — NOT IN and ID-IN subqueries must not share a cache entry
//
//  generateCacheKey() hashes filterDescriptors only. These subquery filters
//  used to append a closure and nothing else, so execute(withCache:) served
//  one query's rows for a different membership set.
//

import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class SubqueryCacheIdentityTests: XCTestCase {
    private var dbURL: URL!
    private var db: BlazeDBClient!

    override func setUp() {
        super.setUp()
        KeyManager.setTestPBKDF2IterationsOverride(10_000)
        QueryCache.shared.clearAll()
        QueryCache.shared.isEnabled = true
        dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SubqueryCacheIdentity-\(UUID().uuidString).blazedb")
        db = try! BlazeDBClient(
            name: "SubqueryCacheIdentity",
            fileURL: dbURL,
            password: UUID().uuidString + "aA1!"
        )
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        QueryCache.shared.clearAll()
        try? db.close()
        let base = dbURL.deletingPathExtension()
        for ext in ["blazedb", "meta", "wal", "salt", "indexes"] {
            try? FileManager.default.removeItem(at: base.appendingPathExtension(ext))
        }
        try? FileManager.default.removeItem(at: dbURL)
        db = nil
        dbURL = nil
        super.tearDown()
    }

    func testNotInSubqueryCacheDoesNotReturnAnotherMembershipSet() throws {
        _ = try db.insert(BlazeDataRecord(["name": .string("open-row"), "status": .string("open")]))
        _ = try db.insert(BlazeDataRecord(["name": .string("closed-row"), "status": .string("closed")]))

        let excludingClosed = try db.query().where(
            "status",
            notInSubquery: db.query()
                .where("status", equals: .string("closed"))
                .asSubquery(extracting: "status")
        )
        let excludingOpen = try db.query().where(
            "status",
            notInSubquery: db.query()
                .where("status", equals: .string("open"))
                .asSubquery(extracting: "status")
        )
        let unfiltered = db.query()

        XCTAssertNotEqual(excludingClosed.generateCacheKey(), excludingOpen.generateCacheKey())
        XCTAssertNotEqual(excludingClosed.generateCacheKey(), unfiltered.generateCacheKey())

        let first = try excludingClosed.execute(withCache: 60)
        let second = try excludingOpen.execute(withCache: 60)
        let repeatFirst = try db.query().where(
            "status",
            notInSubquery: db.query()
                .where("status", equals: .string("closed"))
                .asSubquery(extracting: "status")
        ).execute(withCache: 60)

        XCTAssertEqual(try names(in: first), ["open-row"])
        XCTAssertEqual(try names(in: second), ["closed-row"])
        XCTAssertEqual(try names(in: repeatFirst), ["open-row"])
    }

    func testWhereIDInSubqueryCacheDoesNotReturnAnotherIDSet() throws {
        let openID = try db.insert(BlazeDataRecord(["name": .string("open-row"), "status": .string("open")]))
        let closedID = try db.insert(BlazeDataRecord(["name": .string("closed-row"), "status": .string("closed")]))

        let onlyOpen = try db.query().whereIDInSubquery(
            db.query()
                .where("status", equals: .string("open"))
                .asSubquery(extracting: "id")
        )
        let onlyClosed = try db.query().whereIDInSubquery(
            db.query()
                .where("status", equals: .string("closed"))
                .asSubquery(extracting: "id")
        )

        XCTAssertNotEqual(onlyOpen.generateCacheKey(), onlyClosed.generateCacheKey())
        XCTAssertNotEqual(onlyOpen.generateCacheKey(), db.query().generateCacheKey())

        let first = try onlyOpen.execute(withCache: 60)
        let second = try onlyClosed.execute(withCache: 60)

        XCTAssertEqual(try first.records.compactMap { $0.storage["id"]?.uuidValue }, [openID])
        XCTAssertEqual(try second.records.compactMap { $0.storage["id"]?.uuidValue }, [closedID])
    }

    private func names(in result: QueryResult) throws -> [String] {
        try result.records.compactMap { $0.storage["name"]?.stringValue }.sorted()
    }
}
