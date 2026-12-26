import Foundation
import XCTest
import BlazeDBCore

/// The process is killed (files copied while the client is open, put back at the same path). No disk error, no power loss.
final class Regressions282CrashTests: Regressions282Case {

    /// #586: an update makes a record larger than one page, then the app is killed.
    func testKillAfterAnUpdateThatGrowsARecord() throws {
        var db = try open()
        let a = try db.insert(rec("a")), b = try db.insert(rec("b"))
        try db.close()
        db = try open()
        try db.update(id: a, with: rec("a-grown", size: 9_000))
        try crash(db)
        db = try open()
        note("after the kill: a=\(name(db, a)) b=\(name(db, b))")
        let c = try db.insert(rec("c"))
        try db.close()
        db = try open()
        note("after one more insert and a reopen: a=\(name(db, a)) b=\(name(db, b)) c=\(name(db, c)) fetchAll=\(names(db))")
        XCTAssertEqual(name(db, a), "a-grown")
        try db.close()
    }

    /// #598, #603: a delete, then the app is killed.
    func testKillAfterADelete() throws {
        for fresh in [true, false] {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var db = try open()
            let ids = try (0..<5).map { try db.insert(rec("r\($0)")) }
            if !fresh { try db.close(); db = try open() }
            try db.delete(id: ids[0]); try db.delete(id: ids[1])
            try crash(db)
            db = try open()
            note("\(fresh ? "inserted and deleted in one launch" : "deleted in a later launch"): after the kill fetchAll=\(names(db)) count=\(rows(db)) deleted record: \(name(db, ids[0]))")
            XCTAssertEqual(names(db), "r2,r3,r4")
            XCTAssertEqual(rows(db), 3)
            try db.close()
        }
    }

    /// #598: killed inside a transaction. Nothing of it may stay, and nothing from before may be lost.
    func testKillInsideATransaction() throws {
        for size in [0, 9_000] {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var db = try open()
            let a = try db.insert(rec("account A 100", size: size)), b = try db.insert(rec("account B 0", size: size))
            try db.beginTransaction()
            try db.update(id: a, with: rec("account A 0", size: size))
            try crash(db)
            db = try open()
            note("size \(size): before the transaction A=100 B=0, after the kill: \(name(db, a)) | \(name(db, b))")
            XCTAssertEqual(name(db, a), "account A 100")
            try db.close()
        }
    }

    /// #598: a transaction deletes one record and stores another in its page, then the app is killed.
    func testKillInsideATransactionThatReusesAPage() throws {
        var db = try open()
        let a = try db.insert(rec("a")), b = try db.insert(rec("b"))
        try db.beginTransaction()
        try db.delete(id: a)
        _ = try db.insert(rec("new"))
        try crash(db)
        db = try open()
        note("after the kill: a=\(name(db, a)) b=\(name(db, b)) fetchAll=\(names(db))")
        XCTAssertEqual(names(db), "a,b")
        try db.close()
    }

    /// #593: a small record is replaced by a large one in the same launch, then the app is killed.
    func testKillAfterALargeRecordReusedPages() throws {
        var db = try open()
        _ = try db.insert(rec("keep"))
        let small = try (0..<4).map { try db.insert(rec("s\($0)")) }
        for id in small { try db.delete(id: id) }
        let big = try db.insert(rec("big", size: 9_000))
        note("before the kill: \(name(db, big))")
        try crash(db)
        db = try open()
        note("after the kill: \(name(db, big)) fetchAll=\(names(db))")
        XCTAssertEqual(name(db, big), "big")
        try db.close()
    }

    /// #598: killed while beginTransaction() still copies the backup.
    func testKillWhileBeginTransactionCopiesTheBackup() throws {
        var db = try open()
        for i in 0..<10 { _ = try db.insert(rec("r\(i)")) }
        try db.beginTransaction()
        let fm = FileManager.default
        let backup = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix("txn_in_progress") && $0.pathExtension == "blazedb" }!
        try db.rollbackTransaction()
        try db.close()
        // What is on the drive when the copy is half done: the start of the backup, no state file yet.
        try Data(contentsOf: url).prefix(8_192).write(to: backup)
        db = try open()
        note("10 records stored, after the kill: \(names(db))")
        XCTAssertEqual(rows(db), 10)
        XCTAssertEqual(names(db).split(separator: ",").count, 10)
        try db.close()
    }

    /// #277: 2.8.2 was killed at the end of commitTransaction(), after it removed the backup and before the state file.
    /// The first open refuses once, because the state file does not say that the commit was finished. Nothing is lost.
    /// This version marks the commit as finished first, so it does not leave such files.
    func testKillWhileCommitCleansUp() throws {
        var db = try open()
        _ = try db.insert(rec("before"))
        try db.beginTransaction()
        let fm = FileManager.default
        let state = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first { $0.pathExtension == "state" }!
        let bytes = try Data(contentsOf: state)
        _ = try db.insert(rec("inside"))
        try db.commitTransaction()
        try crash(db)
        try bytes.write(to: state)
        note(attempt("first open after the kill") { try self.open().close() })
        for _ in 0..<2 {
            db = try open()
            XCTAssertEqual(names(db), "before,inside")
            try db.close()
        }
    }

    /// #600: killed while vacuum() swaps the files: the old data file is already moved away.
    func testKillWhileVacuumSwapsTheFiles() throws {
        var db = try open()
        for i in 0..<10 { _ = try db.insert(rec("r\(i)")) }
        try db.close()
        let fm = FileManager.default
        let base = url.deletingPathExtension()
        // The state between the renames in vacuum(): intent log written, data file renamed, catalog still in place.
        try Data().write(to: base.appendingPathExtension("vacuum_in_progress"))
        try fm.moveItem(at: url, to: base.appendingPathExtension("vacuum_backup.blazedb"))
        db = try open()
        note("data file moved: \(names(db)) count=\(rows(db))")
        XCTAssertEqual(rows(db), 10)
        XCTAssertEqual(names(db).split(separator: ",").count, 10)
        try db.close()
        note("files left: \(try fm.contentsOfDirectory(atPath: dir.path).sorted())")
    }

    /// #603, #598: killed after a savepoint.
    func testKillAfterRollbackToASavepoint() throws {
        var db = try open()
        _ = try db.insert(rec("a"))
        try db.beginTransaction()
        try db.savepoint("s")
        _ = try db.insert(rec("inside"))
        try db.rollbackToSavepoint("s")
        try crash(db)
        db = try open()
        note("after the kill: \(names(db))")
        XCTAssertEqual(names(db), "a")
        try db.close()
    }

    /// #603 and #638: insertMany that fails, then a kill.
    func testKillAfterATypicalSession() throws {
        for seed in UInt64(1)...5 {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            BlazeDBClient.clearSessionKeys()
            var state = seed &* 104_729
            func random(_ n: Int) -> Int { state = state &* 6364136223846793005 &+ 1442695040888963407; return Int((state >> 33) % UInt64(n)) }
            var model: [UUID: String] = [:], order: [UUID] = [], gone: Set<UUID> = [], n = 0, summary: [String] = [], bad = 0
            for launch in 1...4 {
                let db = try open()
                let lost = model.filter { name(db, $0.key) != $0.value }.count
                let back = gone.filter { name(db, $0) != "nil" }.count
                if launch > 1 { summary.append("\(lost) of \(model.count) lost or old, \(back) deleted ones back") }
                bad += lost + back
                for id in order where name(db, id) != model[id] { model[id] = nil }
                gone = []
                order = order.filter { model[$0] != nil }
                for _ in 0..<30 {
                    n += 1
                    let size = [100, 100, 900, 5_000][random(4)]
                    switch random(5) {
                    case 0 where !order.isEmpty: let id = order.remove(at: random(order.count)); try db.delete(id: id); model[id] = nil; gone.insert(id)
                    case 1 where !order.isEmpty: let id = order[random(order.count)]; try db.update(id: id, with: rec("n\(n)", size: size)); model[id] = "n\(n)"
                    default: let id = try db.insert(rec("n\(n)", size: size)); model[id] = "n\(n)"; order.append(id)
                    }
                }
                try crash(db)
            }
            note("seed \(seed), 30 writes then a kill, three times: \(summary.joined(separator: "; "))")
            XCTAssertEqual(bad, 0)
        }
    }

    /// #584: an update that grows a record, then the 100th change is a delete, then the app is killed.
    func testGrowThenDeleteAsHundredthChange() throws {
        var db = try open()
        var ids: [UUID] = []
        for i in 0..<100 { ids.append(try db.insert(rec("r\(i)"))) }
        try db.close(); db = try open()                                         // no pending change
        for i in 1..<99 { try db.update(id: ids[i], with: rec("r\(i)")) }      // 98
        try db.update(id: ids[0], with: rec("grown", size: 9_000))             // 99
        try db.delete(id: ids[99])                                             // 100, catalog saved by the delete
        try crash(db)
        db = try open()
        note("after the kill: grown=\(name(db, ids[0]))")
        for i in 0..<3 { _ = try db.insert(rec("new\(i)", size: 100)) }
        note("after 3 inserts: grown=\(name(db, ids[0])) count=\(rows(db)) (102 stored)")
        XCTAssertEqual(name(db, ids[0]), "grown")
        XCTAssertEqual(rows(db), 102)
        try db.close()
    }

}
