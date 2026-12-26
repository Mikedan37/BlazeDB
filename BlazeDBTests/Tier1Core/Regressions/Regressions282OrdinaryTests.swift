import Foundation
import XCTest
import BlazeDBCore

/// No crash and no disk error in any of these.
final class Regressions282OrdinaryTests: Regressions282Case {

    /// #593: a record larger than one page (about 4 KB) that reuses freed pages.
    func testLargeRecordOnReusedPagesAfterReopen() throws {
        var db = try open()
        let small = try (0..<6).map { try db.insert(rec("small\($0)")) }
        for i in [3, 1, 4] { try db.delete(id: small[i]) }
        let big = try db.insert(rec("big", size: 9_000))
        note("same session: \(name(db, big))")
        try db.close()
        db = try open()
        note("after close and reopen: fetch=\(name(db, big)) fetchAll=\(names(db)) count=\(rows(db))")
        XCTAssertEqual(name(db, big), "big")
        try db.close()
    }

    /// #593: the first two records of the database are deleted, the second one first, and a large one is stored.
    func testLargeRecordAfterDeletingTheFirstRecord() throws {
        var db = try open()
        let first = try db.insert(rec("first")), second = try db.insert(rec("second"))
        try db.delete(id: second)
        try db.delete(id: first)
        let big = try db.insert(rec("big", size: 9_000))
        note("same session, right after insert: \(name(db, big)) fetchAll=\(names(db))")
        XCTAssertEqual(name(db, big), "big")
        // #613, #641: one such record makes beginTransaction() throw, and what is written after it is lost.
        note(attempt("beginTransaction") { try db.beginTransaction(); try db.rollbackTransaction() })
        for i in 0..<3 { _ = try db.insert(rec("later\(i)")) }
        try db.close()
        db = try open()
        note("3 records were stored after it, after close and reopen: \(names(db))")
        XCTAssertEqual(names(db), "big,later0,later1,later2")
        try db.close()
    }

    /// How often #593 hits a small notes app: 40 notes of 0.2 to 12 KB, 5 launches, notes are added and deleted in any order.
    func testNotesAppOverFiveLaunches() throws {
        for seed in UInt64(1)...5 {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            BlazeDBClient.clearSessionKeys()
            var state = seed &* 7919
            func random(_ n: Int) -> Int { state = state &* 6364136223846793005 &+ 1442695040888963407; return Int((state >> 33) % UInt64(n)) }
            var model: [UUID: String] = [:], n = 0, order: [UUID] = [], summary: [String] = [], total = 0
            for launch in 1...5 {
                let db = try open()
                var lost = 0
                for (id, want) in model where name(db, id) != want { lost += 1; model[id] = nil }
                order = order.filter { model[$0] != nil }
                total += lost
                summary.append("launch \(launch): \(lost) of \(lost + model.count) lost")
                for _ in 0..<(launch == 1 ? 40 : 10) {
                    if launch > 1, !order.isEmpty { let id = order.remove(at: random(order.count)); try db.delete(id: id); model[id] = nil }
                    if launch > 1, order.count > 1 { let id = order.remove(at: random(order.count)); try db.delete(id: id); model[id] = nil }
                    for _ in 0..<(launch == 1 ? 1 : 2) {
                        n += 1
                        let id = try db.insert(rec("note\(n)", size: [200, 900, 5_000, 12_000][random(4)]))
                        model[id] = "note\(n)"; order.append(id)
                    }
                }
                try db.close()
            }
            note("seed \(seed): \(summary.joined(separator: "; "))")
            XCTAssertEqual(total, 0)
        }
    }

    /// #520: rollback puts a deleted record back, but its page stays in the free list.
    func testInsertAfterRollbackOfADelete() throws {
        let db = try open()
        let a = try db.insert(rec("a")), b = try db.insert(rec("b"))
        try db.beginTransaction()
        try db.delete(id: a)
        try db.rollbackTransaction()
        note("after rollback: \(names(db))")
        let c = try db.insert(rec("c"))
        note("after one more insert: a=\(name(db, a)) b=\(name(db, b)) c=\(name(db, c)) fetchAll=\(names(db))")
        XCTAssertEqual(names(db), "a,b,c")
        try db.close()
    }

    /// #520: rollback with a record larger than one page.
    func testRollbackWithALargeRecord() throws {
        let db = try open()
        let big = try db.insert(rec("big", size: 9_000)), a = try db.insert(rec("a"))
        note(attempt("transaction that throws") {
            try db.transaction { try db.delete(id: a); throw NSError(domain: "app", code: 1) }
        })
        note("after it: a=\(name(db, a)) big=\(name(db, big)) fetchAll=\(names(db))")
        note(attempt("next transaction") { try db.transaction { _ = try db.insert(self.rec("c")) } })
        XCTAssertEqual(name(db, a), "a")
        XCTAssertNoThrow(try db.transaction { _ = try db.insert(self.rec("d")) })
        try? db.close()
        let again = try open()
        note("after reopen: \(names(again))")
        try again.close()
    }

    /// #563: a partial update of several records by id.
    func testUpdateManyByIDs() async throws {
        let db = try open()
        let id = try await db.insert(BlazeDataRecord(["title": .string("Tax 2026"), "amount": .int(1200), "status": .string("open")]))
        let n = try await db.updateMany(ids: [id], set: ["status": .string("closed")])
        let r = try await db.fetch(id: id)
        note("updated \(n), stored fields now: \(r?.storage.keys.sorted() ?? [])")
        XCTAssertEqual(r?.storage["title"]?.stringValue, "Tax 2026")
        try await db.close()
    }

    /// #563: two threads change different fields of one record.
    func testConcurrentUpdateFields() throws {
        let db = try open()
        let id = try db.insert(rec("a"))
        DispatchQueue.concurrentPerform(iterations: 40) { i in try? db.updateFields(id: id, fields: ["f\(i)": .int(i)]) }
        let kept = try db.fetch(id: id)!.storage.keys.filter { $0.hasPrefix("f") }.count
        note("40 updateFields calls succeeded, \(kept) fields stored")
        XCTAssertEqual(kept, 40)
        try db.close()
    }

    /// #606: a vector.
    func testVectorAfterReopen() throws {
        var db = try open()
        let id = try db.insert(BlazeDataRecord(["embedding": .vector([1.5, -2.25, 0.1])]))
        try db.close()
        db = try open()
        guard case .vector(let v)? = try db.fetch(id: id)?.storage["embedding"] else { return XCTFail("no vector") }
        note("stored [1.5, -2.25, 0.1], read \(v)")
        XCTAssertEqual(v[0], 1.5, accuracy: 1e-6)
        try db.close()
    }

    /// #513: the async form of vacuum().
    func testInsertAfterAsyncVacuum() async throws {
        let db = try open()
        var ids: [UUID] = []
        for i in 0..<10 { ids.append(try await db.insert(rec("r\(i)"))) }
        for i in 0..<5 { try await db.delete(id: ids[i]) }
        let _: VacuumStats = try await db.vacuum()
        for i in 0..<5 { _ = try await db.insert(rec("new\(i)")) }
        let after = names(db)
        note("5 kept + 5 new, fetchAll: \(after)")
        XCTAssertEqual(after, "new0,new1,new2,new3,new4,r5,r6,r7,r8,r9")
        try await db.close()
    }

    func testAsyncVacuumWithALargeRecord() async throws {
        let db = try open()
        _ = try await db.insert(rec("big", size: 9_000)); let a = try await db.insert(rec("a")); _ = try await db.insert(rec("b"))
        try await db.delete(id: a)
        do { let _: VacuumStats = try await db.vacuum(); note("vacuum ok") } catch { note("vacuum threw \(error)"); XCTFail("vacuum") }
        note("after: \(names(db))")
        try? await db.close()
        let again = try open()
        note("after reopen: \(names(again))")
        XCTAssertEqual(names(again), "b,big")
        try await again.close()
    }

    /// #615: the same database is opened a second time (another process, a widget, a second screen) during a transaction.
    func testSecondOpenDuringATransaction() throws {
        let db = try open()
        _ = try db.insert(rec("before"))
        try db.beginTransaction()
        _ = try db.insert(rec("inside"))
        var second: BlazeDBClient?
        note(attempt("second open") { second = try self.open() })
        note(attempt("commit") { try db.commitTransaction() })
        try? second?.close(); try? db.close()
        let again = try open()
        note("after reopen: \(names(again))")
        XCTAssertEqual(names(again), "before,inside")
        XCTAssertNil(second)
        try again.close()
    }

    /// #603: rollbackToSavepoint and a record that was deleted or updated after the savepoint.
    func testRollbackToSavepoint() throws {
        let db = try open()
        let a = try db.insert(rec("a")), b = try db.insert(rec("b"))
        try db.beginTransaction()
        try db.savepoint("s")
        try db.delete(id: a)
        try db.update(id: b, with: rec("b2"))
        note(attempt("rollbackToSavepoint") { try db.rollbackToSavepoint("s") })
        note("after it: a=\(name(db, a)) b=\(name(db, b))")
        note(attempt("commit") { try db.commitTransaction() })
        try db.close()
        let again = try open()
        note("after reopen: a=\(name(again, a)) b=\(name(again, b)) count=\(rows(again))")
        XCTAssertEqual(names(again), "a,b")
        try again.close()
    }

    /// #623
    func testSavepointOfAnEarlierTransaction() throws {
        let db = try open()
        try db.beginTransaction(); try db.savepoint("s"); try db.commitTransaction()
        _ = try db.insert(rec("later"))
        try db.beginTransaction()
        note(attempt("rollbackToSavepoint of the earlier transaction") { try db.rollbackToSavepoint("s") })
        try? db.commitTransaction()
        note("record stored between the two: \(names(db))")
        XCTAssertEqual(names(db), "later")
        try db.close()
    }

    /// #639
    func testSavepointNameWithASlash() throws {
        let db = try open()
        _ = try db.insert(rec("a"))
        try db.beginTransaction()
        try db.savepoint("order/1")
        note(attempt("rollbackToSavepoint") { try db.rollbackToSavepoint("order/1") })
        note(attempt("commit") { try db.commitTransaction() })
        note("after it: \(names(db))")
        XCTAssertEqual(names(db), "a")
        try? db.close()
        note(attempt("reopen") { let d = try self.open(); self.note("after reopen: \(self.names(d))"); try d.close() })
    }

    /// #605: a schema migration from dollars to cents, run at every launch as the guide shows.
    func testMigrationRunsTwice() throws {
        struct ToCents: BlazeDBMigration {
            let from = SchemaVersion(major: 0, minor: 0), to = SchemaVersion(major: 1, minor: 0)
            func up(db: BlazeDBClient) throws {
                for r in try db.fetchAll() {
                    guard let id = r.storage["id"]?.uuidValue, let p = r.storage["price"]?.intValue else { continue }
                    try db.updateFields(id: id, fields: ["price": .int(p * 100)])
                }
            }
        }
        var db = try open()
        let id = try db.insert(BlazeDataRecord(["price": .int(5)]))
        for launch in 1...3 {
            if launch > 1 { db = try open() }
            let before = try db.getSchemaVersion().map { "\($0)" } ?? "nil"
            let plan = try db.planMigration(to: SchemaVersion(major: 1, minor: 0), migrations: [ToCents()])
            _ = try db.executeMigration(plan: plan)
            note("launch \(launch): schema version at start \(before), price after migration \(try db.fetch(id: id)?.storage["price"]?.intValue ?? -1)")
            _ = try db.insert(BlazeDataRecord(["other": .int(1)]))
            try db.close()
        }
        db = try open()
        XCTAssertEqual(try db.fetch(id: id)?.storage["price"]?.intValue, 500)
        note(attempt("validateSchemaVersion(1.0)") { try db.validateSchemaVersion(expectedVersion: SchemaVersion(major: 1, minor: 0)) })
        try db.close()
    }

    /// #508
    func testFetchAllAfterDeleteMany() throws {
        let db = try open()
        let ids = try (0..<5).map { try db.insert(rec("r\($0)")) }
        _ = try db.fetchAll()
        let n: Int = try db.deleteMany(ids: Array(ids.prefix(3)))
        note("deleted \(n), fetchAll right after: \(names(db))")
        XCTAssertEqual(names(db), "r3,r4")
        try db.close()
    }

    func testInsertManyThatFailsAndUpsertManyThatFails() throws {
        let db = try open()
        let a = try db.insert(rec("a"))
        var dup = rec("dup").storage; dup["id"] = .uuid(a)
        note(attempt("insertMany with an existing id") { _ = try db.insertMany([self.rec("n1"), self.rec("n2"), BlazeDataRecord(dup)]) })
        note("after it: \(names(db))")
        XCTAssertEqual(names(db), "a")
        try crash(db)
        let again = try open()
        note("after a crash: \(names(again))")
        XCTAssertEqual(names(again), "a")
        try again.close()
    }

    /// #615 with an update of a record from before the transaction, and with a rollback by the second client.
    func testSecondOpenDuringATransactionLosesTheCommit() throws {
        let db = try open()
        for i in 0..<3 { _ = try db.insert(rec("r\(i)")) }
        let id = try db.insert(rec("old"))
        try db.close()
        let first = try open()
        try first.beginTransaction()
        try first.update(id: id, with: rec("new"))
        _ = try first.insert(rec("inside"))
        note(attempt("second open while the first is in a transaction") { let s = try self.open(); self.note("the second sees \(self.names(s))"); try s.insert(self.rec("by the second")); try s.close() })
        note(attempt("commit of the first") { try first.commitTransaction() })
        note("the first sees \(names(first))")
        try? first.close()
        let again = try open()
        note("after both were closed: \(names(again))")
        XCTAssertTrue(names(again).contains("inside"))
        XCTAssertFalse(names(again).contains("old"))
        try again.close()
    }

    /// #508, #458: the async form deletes the same way.
    func testPagesAfterDeleteAreReusedInOrder() throws {
        // Replace every large note with a new one, as a sync that deletes and inserts does.
        var db = try open()
        var ids: [UUID: String] = [:]
        for i in 0..<10 { ids[try db.insert(rec("n\(i)", size: 9_000))] = "n\(i)" }
        for (n, id) in Array(ids.keys).enumerated() { try db.delete(id: id); ids[id] = nil; ids[try db.insert(rec("m\(n)", size: 9_000))] = "m\(n)" }
        note("same session: \(ids.filter { name(db, $0.key) != $0.value }.count) of 10 unreadable")
        try db.close(); db = try open()
        let bad = ids.filter { name(db, $0.key) != $0.value }.count
        note("after close and reopen: \(bad) of 10 unreadable")
        XCTAssertEqual(bad, 0)
        try db.close()
    }
}
