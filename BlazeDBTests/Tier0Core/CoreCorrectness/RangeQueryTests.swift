import Foundation
import XCTest
@testable import BlazeDBCore

/// `whereRange` finds the same records with and without an index on the field.
final class RangeQueryTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("range-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func open(_ name: String = "range") throws -> BlazeDBClient {
        try BlazeDBClient(name: name, fileURL: dir.appendingPathComponent("\(name).blazedb"), password: "Range-Query-2026!")
    }

    private func count(_ db: BlazeDBClient, _ min: BlazeDocumentField?, _ max: BlazeDocumentField?) throws -> Int {
        try db.query().whereRange("value", min: min, max: max).execute().records.count
    }

    /// Dates, whole-number doubles and text that looks like a UUID have index keys of another type.
    func testEveryKindOfValueWithAnIndexAndAfterAReopen() throws {
        let uuidText = "3F2504E0-4F89-11D3-9A0C-0305E82C3301"
        let kinds: [(name: String, old: BlazeDocumentField, new: BlazeDocumentField)] = [
            ("int", .int(5), .int(9)),
            ("double", .double(5.0), .double(9.0)),
            ("date", .date(Date(timeIntervalSinceReferenceDate: 700_000_000.25)), .date(Date(timeIntervalSinceReferenceDate: 800_000_000))),
            ("text", .string("a"), .string("b")),
            ("uuid text", .string(uuidText), .string("B")),
            ("uuid", .uuid(UUID(uuidString: uuidText)!), .uuid(UUID(uuidString: "9F2504E0-4F89-11D3-9A0C-0305E82C3301")!)),
        ]
        for (name, old, new) in kinds {
            var db = try open(name)
            try db.createIndex(on: "value")
            let id = try db.insert(BlazeDataRecord(["value": old]))
            for reopened in [false, true] {
                if reopened {
                    try db.close()
                    db = try open(name)
                }
                XCTAssertEqual(try count(db, old, old), 1, "\(name), reopened \(reopened)")
                XCTAssertEqual(try count(db, nil, old), 1, "\(name), reopened \(reopened)")
                XCTAssertEqual(try count(db, new, nil), 0, "\(name), reopened \(reopened)")
            }
            try db.updateFields(id: id, fields: ["value": new])
            XCTAssertEqual(try count(db, old, old), 0, "\(name), the old value after an update")
            XCTAssertEqual(try count(db, new, new), 1, "\(name), the new value after an update")
            try db.close()
        }
    }

    func testAQueryBuiltBeforeAnInsertFindsTheNewRecord() throws {
        let db = try open()
        defer { try? db.close() }
        try db.createIndex(on: "value")
        try db.insert(BlazeDataRecord(["value": .int(1)]))
        let query = db.query().whereRange("value", min: .int(1), max: .int(5))
        try db.insert(BlazeDataRecord(["value": .int(2)]))
        XCTAssertEqual(try query.execute().records.count, 2)
    }

    func testCachedResultsOfTwoRangesAreKeptApart() throws {
        let db = try open()
        defer { try? db.close() }
        try db.createIndex(on: "value")
        for value in 1...10 { try db.insert(BlazeDataRecord(["value": .int(value)])) }
        func cached(_ min: Int, _ max: Int) throws -> [Int] {
            try db.query().whereRange("value", min: .int(min), max: .int(max)).execute(withCache: 60)
                .records.compactMap { $0.storage["value"]?.intValue }.sorted()
        }
        XCTAssertEqual(try cached(1, 2), [1, 2])
        XCTAssertEqual(try cached(5, 7), [5, 6, 7])
    }

    /// Building the query read the index while another thread changed it, and the process died.
    func testRangeQueriesWhileAnotherThreadWritesIndexedValues() throws {
        let db = try open()
        defer { try? db.close() }
        try db.createIndex(on: "value")
        let ids = try db.insertMany((0..<500).map { BlazeDataRecord(["value": .int($0 % 2)]) })
        nonisolated(unsafe) let shared = db
        nonisolated(unsafe) var writing = true
        let lock = NSLock()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            for n in 0..<600 { _ = try? shared.updateFields(id: ids[n % 500], fields: ["value": .int(n % 3)]) }
            lock.lock()
            writing = false
            lock.unlock()
        }
        DispatchQueue.global().async(group: group) {
            func isWriting() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return writing
            }
            while isWriting() { _ = shared.query().whereRange("value", min: .int(1), max: .int(1)) }
        }
        group.wait()
        XCTAssertEqual(try count(db, .int(0), .int(2)), 500)
    }

    /// These describe or plan a query from the names and sizes of the indexes, which a write changes (#681).
    func testPlanningQueriesWhileAnotherThreadWritesIndexedValues() throws {
        let db = try open()
        defer { try? db.close() }
        try db.createIndex(on: "value")
        try db.createIndex(on: "other")
        let ids = try db.insertMany((0..<500).map { BlazeDataRecord(["value": .int($0 % 50), "other": .int($0)]) })
        let reads: [(name: String, read: (QueryBuilder) throws -> Void)] = [
            ("explainCost", { _ = try $0.explainCost() }),
            ("explain", { _ = try $0.explain() }),
            ("optimizer", { _ = try $0.getOptimizedPlan(collection: db.collection) }),
            ("lazy", { _ = try $0.lazy() }),
            ("plan", { _ = try QueryPlanner.plan(query: $0, collection: db.collection) }),
        ]
        for (name, read) in reads {
            nonisolated(unsafe) let shared = db
            nonisolated(unsafe) let read = read
            let end = Date().addingTimeInterval(0.7)
            let group = DispatchGroup()
            DispatchQueue.global().async(group: group) {
                var n = 0
                while Date() < end {
                    _ = try? shared.updateFields(id: ids[n % 500], fields: ["value": .int(n % 53), "other": .int(n)])
                    n += 1
                }
            }
            for _ in 0..<2 {
                DispatchQueue.global().async(group: group) {
                    while Date() < end {
                        do { try read(shared.query().where("value", equals: .int(5))) } catch { XCTFail("\(name): \(error)") }
                    }
                }
            }
            group.wait()
        }
    }

    /// Two joins in opposite directions with a writer on each side, and joins from code that already is on the queue.
    /// They hung before.
    func testJoinsDoNotWaitForEachOther() throws {
        let left = try open("left"), right = try open("right")
        for db in [left, right] {
            let ids = (0..<50).map { _ in UUID() }
            _ = try db.insertMany(ids.map { BlazeDataRecord(["id": .uuid($0), "other": .uuid($0)]) })
        }
        nonisolated(unsafe) let (a, b) = (left.collection, right.collection)
        let end = Date().addingTimeInterval(1), group = DispatchGroup()
        func repeatOnAThread(_ body: @escaping @Sendable () throws -> Void) {
            DispatchQueue.global().async(group: group) {
                while Date() < end { do { try body() } catch { XCTFail("\(error)") } }
            }
        }
        for full in [false, true] {
            for sides in [(a, b), (b, a)] {
                nonisolated(unsafe) let (one, other) = sides
                repeatOnAThread { _ = try one.join(with: other, on: "other", type: full ? .full : .inner) }
                repeatOnAThread { try one.delete(id: one.insert(BlazeDataRecord(["value": .int(1)]))) }
            }
            // Not in both directions: two threads that hold one queue each and ask for the other cannot be helped.
            repeatOnAThread { _ = try b.reading { try a.join(with: b, on: "other", type: full ? .full : .inner) } }
        }
        guard group.wait(timeout: .now() + 20) == .success else {
            // They are never closed then, because that would wait too, and the test run with it.
            for db in [left, right] { _ = Unmanaged.passRetained(db) }
            return XCTFail("the joins wait for each other")
        }
        XCTAssertNoThrow(try a.exclusively { try a.join(with: a, on: "other").count }, "from inside a write")
        try left.close()
        try right.close()
    }

    /// Everything here reads data that another thread changes at the same moment. All but the vector query crashed
    /// in this test before.
    func testReadingWhileAnotherThreadChangesTheSameData() throws {
        func race(_ name: String, write: @escaping (BlazeDBClient) throws -> Void, read: @escaping (BlazeDBClient) throws -> Void) throws {
            let db = try open(name)
            defer { try? db.close() }
            nonisolated(unsafe) let (shared, write, read) = (db, write, read)
            let end = Date().addingTimeInterval(0.7)
            let group = DispatchGroup()
            DispatchQueue.global().async(group: group) {
                while Date() < end { do { try write(shared) } catch { XCTFail("\(name), write: \(error)") } }
            }
            for _ in 0..<2 {
                DispatchQueue.global().async(group: group) {
                    while Date() < end { do { try read(shared) } catch { XCTFail("\(name), read: \(error)") } }
                }
            }
            group.wait()
        }
        let id = UUID()
        func addAndRemove(_ db: BlazeDBClient) throws {
            let added = try (0..<4).map { _ in try db.insert(BlazeDataRecord(["value": .int(1)])) }
            for id in added { try db.delete(id: id) }
        }
        try race("fetchAll with MVCC", write: {
            if !$0.isMVCCEnabled() { $0.setMVCCEnabled(true) }
            // Only an empty snapshot looks at the list of records.
            try $0.delete(id: $0.insert(BlazeDataRecord(["value": .int(1)])))
        }, read: { _ = try $0.fetchAll() })
        let left = try open("left"), right = try open("right")
        defer { try? left.close(); try? right.close() }
        nonisolated(unsafe) let (a, b) = (left.collection, right.collection)
        try race("right join", write: addAndRemove, read: { _ = try a.join(with: $0.collection, on: "other", type: .right) })
        try race("full joins in both directions", write: { _ in
            for collection in [a, b] { try collection.delete(id: collection.insert(BlazeDataRecord(["other": .uuid(id)]))) }
        }, read: { _ in
            _ = try a.join(with: b, on: "other", type: .full)
            _ = try b.join(with: a, on: "other", type: .full)
            _ = try a.join(with: b, on: "other")
            _ = try b.join(with: a, on: "other")
        })
        #if !BLAZEDB_LINUX_CORE
        try race("advancedSearch", write: addAndRemove, read: { _ = try $0.collection.advancedSearch(query: "a", in: ["text"]) })
        try race("fetchLazy", write: addAndRemove, read: { _ = try $0.collection.fetchLazy(id: id, useLazy: true) })
        try race("lazy fields", write: addAndRemove, read: { _ = try $0.collection.fetchLazyFieldRecord(id: id) })
        func switchSpatialIndex(_ db: BlazeDBClient) throws {
            try db.collection.enableSpatialIndex(on: "lat", lonField: "lon")
            db.collection.disableSpatialIndex()
        }
        let here = SpatialPoint(latitude: 1, longitude: 1)
        try race("spatial plan", write: switchSpatialIndex, read: {
            _ = try QueryPlanner.plan(query: $0.query().nearest(to: here, limit: 3), collection: $0.collection)
        })
        try race("spatial query", write: switchSpatialIndex, read: {
            _ = try $0.query().withinRadius(latitude: 1, longitude: 1, radiusMeters: 5).execute()
            _ = try $0.query().withinBoundingBox(minLat: 0, maxLat: 2, minLon: 0, maxLon: 2).execute()
        })
        try race("vector query", write: {
            try $0.collection.enableVectorIndex(fieldName: "v")
            try $0.collection.disableVectorIndex()
        }, read: { _ = try $0.query().vectorNearest(field: "v", to: [1, 2]).execute() })
        #endif
    }
}
