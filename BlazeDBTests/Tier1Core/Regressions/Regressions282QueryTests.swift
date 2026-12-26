import Foundation
import XCTest
@testable import BlazeDBCore

struct RegressionPerson: BlazeStorable, Equatable { var id = UUID(); var name: String }
struct RegressionInvoice: BlazeStorable, Equatable { var id = UUID(); var name: String; var amount: Int }
struct RegressionTask: BlazeStorable, Equatable { var id = UUID(); var title: String; var due: Date }

/// Wrong results. No crash and no disk error in any of these.
final class Regressions282QueryTests: Regressions282Case {

    /// #592
    func testTypedReadsReturnOtherTypes() throws {
        let db = try open()
        let invoice = RegressionInvoice(name: "May", amount: 1200)
        try db.insert(invoice); try db.insert(RegressionPerson(name: "Ada"))
        var people = try db.fetchAll(RegressionPerson.self)
        note("1 person and 1 invoice stored, fetchAll(RegressionPerson) = \(people.map(\.name).sorted())")
        XCTAssertEqual(people.count, 1)
        for i in people.indices { people[i].name += "!"; try db.update(people[i]) }
        let after: RegressionInvoice?
        do { after = try db.fetch(RegressionInvoice.self, id: invoice.id) } catch { note("fetch(RegressionInvoice) threw \(error)"); after = nil }
        note("after renaming every person: invoice = \((try? db.fetch(id: invoice.id)?.storage.keys.sorted()) ?? [])")
        XCTAssertEqual(after?.amount, 1200)
        try db.close()
    }

    /// #635: a date condition on a typed model.
    func testDateQueryOnATypedModel() throws {
        let db = try open()
        try db.insert(RegressionTask(title: "old", due: Date(timeIntervalSince1970: 1_700_000_000)))
        try db.insert(RegressionTask(title: "new", due: Date(timeIntervalSince1970: 1_800_000_000)))
        let found = try db.query(RegressionTask.self).where(\.due, greaterThan: Date(timeIntervalSince1970: 1_750_000_000)).all()
        note("tasks due after the date: \(found.map(\.title)), expected [new]")
        XCTAssertEqual(found.map(\.title), ["new"])
        try db.close()
    }

    /// #658
    func testWhereRangeOnAnIndexedDate() throws {
        let db = try open()
        let day = Date(timeIntervalSinceReferenceDate: 700_000_000.25)
        _ = try db.insert(BlazeDataRecord(["at": .date(day)]))
        func n() throws -> Int { try db.query().whereRange("at", min: .date(day - 10), max: .date(day + 10)).execute().records.count }
        note("without an index: \(try n())")
        try db.createIndex(on: "at")
        note("with an index: \(try n())")
        XCTAssertEqual(try n(), 1)
        try db.close()
    }

    /// #604
    func testGroupBy() throws {
        let db = try open()
        for f in [["v": BlazeDocumentField.null], ["v": .string("null")], ["v": .int(5)], ["v": .string("5")], ["v": .array([.string("a")])], ["v": .array([.string("b")])], [:]] {
            _ = try db.insert(BlazeDataRecord(f))
        }
        let g = try db.query().groupBy("v").count().execute().grouped.groups
        note("7 different values, groups: \(g.map { "\($0.key)=\($0.value.count ?? -1)" }.sorted())")
        XCTAssertEqual(g.count, 7)
        try db.close()
    }

    /// #579
    func testStreamWithAFilter() async throws {
        let db = try open()
        for i in 0..<300 { _ = try await db.insert(BlazeDataRecord(["n": .int(i)])) }
        var seen = 0
        for try await page in db.stream(where: { ($0.storage["n"]?.intValue ?? 0) == 299 || ($0.storage["n"]?.intValue ?? 0) == 1 }) { seen += page.count }
        note("2 matching records among 300, streamed: \(seen)")
        XCTAssertEqual(seen, 2)
        try await db.close()
    }

    /// #590
    func testJoinOnAnotherField() throws {
        let db = try open()
        let users = try BlazeDBClient(name: "users", fileURL: dir.appendingPathComponent("users.blazedb"), password: password)
        _ = try users.insert(BlazeDataRecord(["email": .string("a@x.org"), "name": .string("Ada")]))
        _ = try users.insert(BlazeDataRecord(["email": .string("b@x.org"), "name": .string("Bob")]))
        _ = try db.insert(BlazeDataRecord(["author": .string("a@x.org")]))
        let inner = try db.query().join(users.collection, on: "author", equals: "email", type: .inner).execute().joined
        let right = try db.query().join(users.collection, on: "author", equals: "email", type: .right).execute().joined
        note("inner join: \(inner.count) rows (expected 1), right join: \(right.count) rows (expected 2)")
        XCTAssertEqual(inner.count, 1); XCTAssertEqual(right.count, 2)
        try db.close(); try users.close()
    }

    /// #352, #349
    func testPagesOfTiedRecords() throws {
        for i in 0..<30 { let db = try open(); _ = try db.insert(BlazeDataRecord(["n": .int(i), "kind": .string("same")])); try db.close() }
        var ids: [Int] = []
        for page in 0..<3 {
            let db = try open()   // each page is loaded in its own launch or after a write, as in an app
            _ = try db.insert(BlazeDataRecord(["other": .int(page)]))
            ids += try db.query().where("kind", equals: .string("same")).orderBy("kind").offset(page * 10).limit(10).execute().records.compactMap { $0.storage["n"]?.intValue }
            try db.close()
        }
        note("30 records in 3 pages: \(Set(ids).count) different ones seen")
        XCTAssertEqual(Set(ids).count, 30)
    }

    /// #635
    func testDumpAndRestore() throws {
        let db = try open()
        _ = try db.insert(BlazeDataRecord(["ref": .string("550e8400-e29b-41d4-a716-446655440000"), "photo": .data(Data([0, 255, 16]))]))
        let dump = dir.appendingPathComponent("dump.json")
        try db.export(to: dump)
        let other = try BlazeDBClient(name: "other", fileURL: dir.appendingPathComponent("other.blazedb"), password: password)
        note(attempt("restore a dump with a lower case UUID text") { try BlazeDBImporter.restore(from: dump, to: other, allowSchemaMismatch: true) })
        XCTAssertEqual(rows(other), 1)
        try db.close(); try other.close()
    }

    /// #587, #635
    func testDumpOfBinaryAndNumbers() throws {
        let db = try open()
        let id = try db.insert(BlazeDataRecord(["photo": .data(Data([0, 255, 16])), "times": .array([.int(1_703_371_234_567)])]))
        let dump = dir.appendingPathComponent("dump.json")
        try db.export(to: dump)
        let other = try BlazeDBClient(name: "other", fileURL: dir.appendingPathComponent("other.blazedb"), password: password)
        note(attempt("restore") { try BlazeDBImporter.restore(from: dump, to: other, allowSchemaMismatch: true) })
        let r = try other.fetch(id: id)
        note("photo: \(String(describing: r?.storage["photo"])) times: \(String(describing: r?.storage["times"]))")
        XCTAssertEqual(r?.storage["photo"]?.dataValue, Data([0, 255, 16]))
        guard case .array(let a)? = r?.storage["times"] else { return XCTFail("times is no longer an array of the number") }
        XCTAssertEqual(a.first?.intValue, 1_703_371_234_567)
        try db.close(); try other.close()
    }

    /// #594, #585: the synchronous vacuum().
    func testVacuumKeepsIndexesAndSettings() throws {
        var db = try open()
        try db.createIndex(on: "status")
        for i in 0..<10 { _ = try db.insert(BlazeDataRecord(["status": .string(i % 2 == 0 ? "open" : "closed"), "n": .int(i)])) }
        let _: Int = try db.vacuum()
        let n = try db.collection.fetch(byIndexedField: "status", value: "open").count
        note("records with status open by index after vacuum(): \(n) of 5")
        XCTAssertEqual(n, 5)
        try db.close(); db = try open()
        note("after a reopen: \((try? db.collection.fetch(byIndexedField: "status", value: "open").count) ?? -1)")
        try db.close()
    }

    /// #494: cached rows of a rolled back transaction.
    func testCachedQueryAfterRollback() throws {
        let db = try open()
        _ = try db.insert(BlazeDataRecord(["s": .string("open")]))
        try db.beginTransaction()
        _ = try db.insert(BlazeDataRecord(["s": .string("open")]))
        _ = try db.query().where("s", equals: .string("open")).execute(withCache: 60)
        try db.rollbackTransaction()
        let n = try db.query().where("s", equals: .string("open")).execute(withCache: 60).records.count
        note("1 record stored, cached query after the rollback: \(n)")
        XCTAssertEqual(n, 1)
        try db.close()
    }

    /// #536: two different totals over one collection with the cache on.
    func testCachedAggregations() throws {
        let db = try open()
        for (a, b) in [(1, 10), (2, 20)] { _ = try db.insert(BlazeDataRecord(["paid": .int(a), "due": .int(b)])) }
        let paid = try db.query().sum("paid", as: "total").execute(withCache: 60).aggregation.values["total"]?.doubleValue
        let due = try db.query().sum("due", as: "total").execute(withCache: 60).aggregation.values["total"]?.doubleValue
        note("sum(paid)=\(paid ?? -1) sum(due)=\(due ?? -1), expected 3 and 30")
        XCTAssertEqual(due, 30)
        try db.close()
    }

    /// #541
    func testNotInAndExecuteOptimized() throws {
        let db = try open()
        for i in 0..<30 { _ = try db.insert(BlazeDataRecord(["n": .int((i * 7) % 30)])) }
        func top(_ q: QueryBuilder, _ o: Bool) throws -> [Int] { try (o ? q.executeOptimized() : q.execute()).records.compactMap { $0.storage["n"]?.intValue } }
        let plain = try top(db.query().orderBy("n").limit(3), false), fast = try top(db.query().orderBy("n").limit(3), true)
        note("orderBy(n).limit(3): execute \(plain), executeOptimized \(fast)")
        XCTAssertEqual(plain, fast)
        try db.close()
    }

    /// #635
    func testIncrementalBackup() async throws {
        let db = try open()
        let before = Date(timeIntervalSinceNow: -60)
        for i in 0..<5 { _ = try await db.insert(rec("r\(i)")) }
        let file = dir.appendingPathComponent("incremental.json")
        let stats: BackupStats = try await db.incrementalBackup(to: file, since: before)
        note("5 records written since the date, in the incremental backup: \(stats.recordCount)")
        XCTAssertEqual(stats.recordCount, 5)
        try await db.close()
    }

    /// #627
    func testLiveQueryShowsARolledBackRow() throws {
        let db = try open()
        nonisolated(unsafe) var shown: [[String]] = []
        let live = BlazeLiveQuery<RegressionPerson>(db: db)
        live.onResults = { if case .success(let r) = $0 { shown.append(r.map(\.name)) } }
        live.start()
        try db.beginTransaction()
        try db.insert(RegressionPerson(name: "draft"))
        RunLoop.main.run(until: Date() + 0.3)
        try db.rollbackTransaction()
        RunLoop.main.run(until: Date() + 0.5)
        note("rows shown: \(shown), the last one stays on screen")
        XCTAssertEqual(shown.last, [])
        live.stop(); try db.close()
    }
}
