import Foundation
import XCTest
@testable import BlazeDBCore

/// The order of `orderBy`, and what limit, offset and pages take from it.
final class QueryOrderAndPagingTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("order-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func open() throws -> BlazeDBClient {
        try BlazeDBClient(name: "order", fileURL: dir.appendingPathComponent("order.blazedb"), password: "Order-Paging-2026!")
    }

    private func ids(_ records: [BlazeDataRecord]) -> [String] {
        records.compactMap { $0.storage["id"]?.uuidValue?.uuidString }
    }

    // MARK: - Records that are equal in every sort field

    func testTiesAreOrderedByIDAscendingAndDescending() throws {
        var db = try open()
        for n in 0..<120 { try db.insert(BlazeDataRecord(["group": .int(n % 3)])) }
        for reopened in [false, true] {
            if reopened {
                try db.close()
                db = try open()
            }
            for descending in [false, true] {
                let records = try db.query().orderBy("group", descending: descending).execute().records
                let groups = records.compactMap { $0.storage["group"]?.intValue }
                XCTAssertEqual(groups, descending ? groups.sorted(by: >) : groups.sorted())
                for group in 0..<3 {
                    let tied = ids(records.filter { $0.storage["group"]?.intValue == group })
                    XCTAssertEqual(tied, tied.sorted(), "group \(group), descending \(descending), reopened \(reopened)")
                }
            }
        }
        try db.close()
    }

    func testPagesOfTiedRecordsHoldEveryRecordOnce() throws {
        let db = try open()
        defer { try? db.close() }
        for _ in 0..<45 { try db.insert(BlazeDataRecord(["same": .int(1)])) }
        var seen: [String] = []
        for page in 1...5 {
            // A write between two pages can change the order in memory.
            seen += ids(try db.query().where("same", equals: .int(1)).orderBy("same", descending: false).page(page, size: 10))
            for _ in 0..<20 { try db.insert(BlazeDataRecord(["other": .int(page)])) }
        }
        XCTAssertEqual(seen.count, 45)
        XCTAssertEqual(Set(seen).count, 45)
    }

    /// Values without an order between them used to come out "smaller" both ways when descending.
    func testValuesThatCannotBeComparedCountAsEqual() throws {
        let db = try open()
        defer { try? db.close() }
        for n in 0..<60 {
            try db.insert(BlazeDataRecord(["mixed": n % 2 == 0 ? .string("text") : .bool(true)]))
        }
        for descending in [false, true] {
            let once = ids(try db.query().orderBy("mixed", descending: descending).execute().records)
            XCTAssertEqual(once, once.sorted())
        }
    }

    func testUnionAndJoinUseTheSameOrder() throws {
        let db = try open()
        defer { try? db.close() }
        for n in 0..<30 { try db.insert(BlazeDataRecord(["group": .int(n % 2), "part": .int(n % 3)])) }
        let union = try db.query().where("part", equals: .int(0))
            .union(db.query().where("part", equals: .int(1)))
            .orderBy("group", descending: true)
            .execute()
        XCTAssertEqual(union.compactMap { $0.storage["group"]?.intValue }, Array(repeating: 1, count: 10) + Array(repeating: 0, count: 10))
        for group in 0..<2 {
            let tied = ids(union.filter { $0.storage["group"]?.intValue == group })
            XCTAssertEqual(tied, tied.sorted())
        }
    }

    // MARK: - executeOptimized, limit and offset

    func testExecuteOptimizedReturnsWhatExecuteReturns() throws {
        let db = try open()
        defer { try? db.close() }
        for n in 0..<50 { try db.insert(BlazeDataRecord(["n": .int((n * 37) % 50), "even": .bool(n % 2 == 0)])) }
        let variants: [(String, (QueryBuilder) -> QueryBuilder)] = [
            ("sort and limit", { $0.orderBy("n", descending: false).limit(5) }),
            ("sort, offset and limit", { $0.orderBy("n", descending: true).offset(10).limit(5) }),
            ("filter, sort, offset and limit", { $0.where("even", equals: .bool(true)).orderBy("n", descending: false).offset(3).limit(4) }),
            ("offset past the end", { $0.orderBy("n", descending: false).offset(60).limit(5) }),
            ("limit 0", { $0.limit(0) }),
        ]
        for (name, build) in variants {
            let normal = try build(db.query()).execute().records
            XCTAssertEqual(ids(try build(db.query()).executeOptimized().records), ids(normal), name)
        }
        // Without a sort any ten records will do, but not fewer.
        XCTAssertEqual(try db.query().offset(10).limit(10).executeOptimized().records.count, 10)
        XCTAssertEqual(try db.query().limit(10).executeOptimized().records.count, 10)
    }

    // MARK: - page

    func testPagesOfOneQueryOnSeveralThreads() throws {
        let db = try open()
        defer { try? db.close() }
        for n in 0..<30 { try db.insert(BlazeDataRecord(["n": .int(n)])) }
        nonisolated(unsafe) let query = db.query().orderBy("n", descending: false).limit(7)
        let lock = NSLock()
        nonisolated(unsafe) var wrong = 0
        DispatchQueue.concurrentPerform(iterations: 300) { i in
            let page = i % 3 + 1
            let got = (try? query.page(page, size: 10))?.compactMap { $0.storage["n"]?.intValue }
            if got != Array((page - 1) * 10..<page * 10) {
                lock.lock()
                wrong += 1
                lock.unlock()
            }
        }
        XCTAssertEqual(wrong, 0)
        XCTAssertEqual(try query.execute().records.count, 7, "the query keeps its own limit")
    }

    // MARK: - contains

    private struct Row: BlazeStorable {
        var id = UUID()
        var number = 0
        var text = ""
    }

    func testContainsWithAValueThatIsNotTextMatchesNothing() throws {
        let db = try open()
        defer { try? db.close() }
        for n in 0..<3 { try db.insert(Row(number: n, text: "row \(n)")) }

        func liveRows(_ value: BlazeDocumentField, in field: String) -> Int? {
            let live = BlazeLiveQuery<Row>(db: db, filters: [(field: field, comparison: .contains, value: value)])
            defer { live.stop() }
            var count: Int?
            live.onResults = { count = (try? $0.get())?.count }
            live.refresh()
            return count
        }
        XCTAssertEqual(liveRows(.string("row 1"), in: "text"), 1)
        XCTAssertEqual(liveRows(.int(1), in: "number"), 0)
        XCTAssertEqual(liveRows(.int(1), in: "text"), 0)
    }
}
