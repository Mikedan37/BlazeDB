import Foundation
import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// `vacuum()` and `restore(from:)` put a new collection in the place of the old one. A read on another thread that
/// had picked up the old one threw "The database was closed or replaced by vacuum()", although nothing was wrong.
final class ReadsAcrossAReplacementTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("replacement-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    /// 6 records, numbers 0 to 5, two of each kind.
    private func open(_ name: String, mvcc: Bool) throws -> BlazeDBClient {
        let db = try BlazeDBClient(name: name, fileURL: dir.appendingPathComponent("\(name).blazedb"), password: "Replacement-2026!")
        if mvcc { db.setMVCCEnabled(true) }
        for n in 0..<6 { try db.insert(record(n)) }
        try db.createIndex(on: "kind")
        try db.createIndex(on: ["kind", "area"])
        return db
    }
    private func record(_ n: Int) -> BlazeDataRecord {
        BlazeDataRecord(["id": .uuid(id(n)), "n": .int(n), "kind": .string("k\(n % 3)"), "area": .string("a"), "title": .string("word\(n)")])
    }
    private func id(_ n: Int) -> UUID { UUID(uuidString: "00000000-0000-0000-0000-00000000000\(n)")! }
    private func numbers(_ records: [BlazeDataRecord]) -> [Int] { records.compactMap { $0.storage["n"]?.intValue }.sorted() }

    /// Every read of the replaced collection, and of queries that were made for it, gives what is in the database now.
    private func assertReadsGoOn(_ name: String, replacedBy replace: (BlazeDBClient) throws -> Void, file: StaticString = #filePath, line: UInt = #line) throws {
        for mvcc in [false, true] {
            let what = "\(name), MVCC \(mvcc)"
            let db = try open("\(name)-\(mvcc)", mvcc: mvcc)
            let old = db.collection
            let query = db.query().where("n", greaterThanOrEqual: .int(0)).orderBy("n", descending: false)
            let groups = db.query().groupBy("kind").count()
            let lazy = try db.query().lazy()
            try replace(db)
            XCTAssertFalse(old === db.collection, "The test needs a new collection", file: file, line: line)
            try db.insert(record(6))
            let all = Array(0...6)

            XCTAssertEqual(numbers(try old.fetchAll()), all, what, file: file, line: line)
            XCTAssertEqual(try old.fetch(id: id(5))?.storage["n"]?.intValue, 5, what, file: file, line: line)
            XCTAssertEqual(numbers(try old.readAll().requireComplete()), all, what, file: file, line: line)
            XCTAssertEqual(numbers(try old.fetchAll(byProject: "Default")), all, what, file: file, line: line)
            XCTAssertEqual(numbers(try old.fetch(byIndexedField: "kind", value: "k0")), [0, 3, 6], what, file: file, line: line)
            XCTAssertEqual(numbers(try old.fetch(byIndexedFields: ["kind", "area"], values: ["k0", "a"])), [0, 3, 6], what, file: file, line: line)
            XCTAssertEqual(try old.fetchPage(offset: 0, limit: 5).count, 5, what, file: file, line: line)
            XCTAssertEqual(try old.fetchBatch(ids: [id(0), id(5)]).count, 2, what, file: file, line: line)
            XCTAssertEqual(try old.searchOptimized(query: "word4", in: ["title"]).count, 1, what, file: file, line: line)
            XCTAssertEqual(numbers(try query.execute().records), all, what, file: file, line: line)
            XCTAssertEqual(try groups.execute().grouped.groups.count, 3, what, file: file, line: line)
            XCTAssertEqual(lazy.reduce(0) { sum, _ in sum + 1 }, 6, "The ids are from before. \(what)", file: file, line: line)

            let unique = UniqueConstraintManager()
            unique.addUniqueField("title")
            XCTAssertNoThrow(try unique.validateUnique(collection: old, record: BlazeDataRecord(["title": .string("new")])), what, file: file, line: line)
            XCTAssertThrowsError(try unique.validateUnique(collection: old, record: BlazeDataRecord(["title": .string("word6")])), what, file: file, line: line) {
                XCTAssertTrue("\($0)".contains("Unique constraint violation"), "\($0)", file: file, line: line)
            }

            try db.close()
            XCTAssertThrowsError(try old.fetchAll(), "A closed database stays closed. \(what)", file: file, line: line)
            XCTAssertThrowsError(try query.execute(), "A closed database stays closed. \(what)", file: file, line: line)
        }
    }

    func testAfterAVacuum() throws {
        try assertReadsGoOn("vacuum") { _ = try $0.vacuum() as Int }
    }

    func testAfterARestore() throws {
        let copy = dir.appendingPathComponent("copy.blazedb")
        try assertReadsGoOn("restore") { db in
            _ = try db.backup(to: copy)
            try db.restore(from: copy)
        }
    }

    /// Nothing else holds the old collection here, so it is gone. The query said that it has to be made again.
    func testAQueryOutlivesAVacuum() throws {
        let db = try open("query", mvcc: false)
        let query = db.query().where("kind", equals: .string("k1"))
        _ = try db.vacuum() as Int
        XCTAssertEqual(numbers(try query.execute().records), [1, 4])
        try db.close()
        XCTAssertThrowsError(try query.execute())
    }

    /// With real threads: no read and no insert with a unique index may fail because of `vacuum()`.
    func testReadsAndUniqueInsertsNextToVacuum() throws {
        for mvcc in [false, true] {
            nonisolated(unsafe) let db = try open("threads-\(mvcc)", mvcc: mvcc)
            try db.createUniqueIndex(on: "title")
            let end = Date().addingTimeInterval(1.5), lock = NSLock(), group = DispatchGroup()
            nonisolated(unsafe) var errors: [String] = [], vacuums = 0, inserted = 0
            func run(_ work: @escaping () throws -> Void) {
                nonisolated(unsafe) let work = work
                group.enter()
                Thread.detachNewThread {
                    while Date() < end { do { try work() } catch { lock.withLock { errors.append("\(error)") } } }
                    group.leave()
                }
            }
            run { _ = try db.vacuum() as Int; lock.withLock { vacuums += 1 }; usleep(2_000) }
            run {
                let n = lock.withLock { inserted += 1; return inserted }
                try db.insert(BlazeDataRecord(["title": .string("t\(n)")]))
                usleep(500)
            }
            run {
                let found = try db.query().where("n", greaterThanOrEqual: .int(0)).execute().records.count
                if found != 6 { throw BlazeDBError.invalidData(reason: "\(found) of 6 records") }
                usleep(200)
            }
            group.wait()
            XCTAssertEqual(Set(errors), [], "MVCC \(mvcc), \(errors.count) errors next to \(vacuums) vacuums")
            XCTAssertEqual(try db.fetchAll().count, 6 + inserted, "MVCC \(mvcc)")
            XCTAssertGreaterThan(vacuums, 0)
            try db.close()
        }
    }
}
