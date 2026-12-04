//
//  StreamFilterPaginationTests.swift
//  BlazeDBTests
//
//  `stream(where:)` pages the full table and then applies the predicate.
//  A page that filters down to nothing must not end the stream while later
//  pages still contain matches.

import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class StreamFilterPaginationTests: XCTestCase {
    private var dbURL: URL!
    private var db: BlazeDBClient!

    override func setUp() {
        super.setUp()
        dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("StreamFilter-\(UUID().uuidString).blazedb")
        db = try! BlazeDBClient(
            name: "StreamFilter",
            fileURL: dbURL,
            password: "StreamFilter-Pass_123!"
        )
    }

    override func tearDown() {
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

    func testStreamPredicateSkipsLeadingNonMatchingPages() async throws {
        // UUID string order is the fetchPage order. The first two pages are
        // entirely "closed"; the matches sit on the third page.
        let closedIDs = [
            "00000000-0000-0000-0000-000000000001",
            "00000000-0000-0000-0000-000000000002",
            "00000000-0000-0000-0000-000000000003",
            "00000000-0000-0000-0000-000000000004"
        ]
        let openIDs = [
            "00000000-0000-0000-0000-000000000005",
            "00000000-0000-0000-0000-000000000006"
        ]
        for id in closedIDs {
            try db.insert(
                BlazeDataRecord(["name": .string(id), "status": .string("closed")]),
                id: UUID(uuidString: id)!
            )
        }
        for id in openIDs {
            try db.insert(
                BlazeDataRecord(["name": .string(id), "status": .string("open")]),
                id: UUID(uuidString: id)!
            )
        }

        var names: [String] = []
        for try await batch in db.stream(batchSize: 2, where: { record in
            record.storage["status"]?.stringValue == "open"
        }) {
            names.append(contentsOf: batch.compactMap { $0.storage["name"]?.stringValue })
        }

        XCTAssertEqual(names, openIDs)
    }

    func testStreamWithoutPredicateReturnsEveryPage() async throws {
        let ids = [
            "00000000-0000-0000-0000-00000000000A",
            "00000000-0000-0000-0000-00000000000B",
            "00000000-0000-0000-0000-00000000000C"
        ]
        for id in ids {
            try db.insert(
                BlazeDataRecord(["name": .string(id)]),
                id: UUID(uuidString: id)!
            )
        }

        var names: [String] = []
        for try await batch in db.stream(batchSize: 2) {
            names.append(contentsOf: batch.compactMap { $0.storage["name"]?.stringValue })
        }

        XCTAssertEqual(names, ids)
    }
}
