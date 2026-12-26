import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import XCTest
@testable import BlazeDBCore

final class Regressions282MoreTests: Regressions282Case {

    /// #613: reads while vacuum() replaces the files.
    func testReadsDuringVacuum() throws {
        let db = try open()
        let ids = try db.insertMany((0..<40).map { rec("r\($0)", size: 9_000) })
        nonisolated(unsafe) let client = db
        let lock = NSLock(), group = DispatchGroup()
        nonisolated(unsafe) var problems: [String: Int] = [:], vacuuming = true
        for _ in 0..<4 {
            DispatchQueue.global().async(group: group) {
                while lock.withLock({ vacuuming }) {
                    var p: String?
                    do {
                        let n = try client.fetchAll().count
                        if n != ids.count { p = "fetchAll returned fewer records" }
                        if try client.fetch(id: ids[7]) == nil { p = "fetch(id:) returned nil" }
                    } catch { p = "threw \(String(describing: error).prefix(90))" }
                    if let p { lock.withLock { problems[p, default: 0] += 1 } }
                }
            }
        }
        for _ in 0..<15 { do { let _: Int = try client.vacuum() } catch { note("vacuum threw \(error)") } }
        lock.withLock { vacuuming = false }
        group.wait()
        note("reads of a healthy database during 15 vacuum() calls: \(problems)")
        note("records at the end: \(rows(db)) of 40")
        XCTAssertEqual(problems, [:])
        try db.close()
    }

    /// 20d3fe1b, #605: the write-ahead log is not emptied while the client is open.
    func testLogGrowth() throws {
        let db = try open()
        let id = try db.insert(rec("a"))
        for i in 0..<3_000 { try db.updateFields(id: id, fields: ["n": .int(i)]) }
        try db.persist()
        let size = try Data(contentsOf: url.deletingPathExtension().appendingPathExtension("wal")).count
        note("one record updated 3000 times, then persist(): log \(size / 1_000_000) MB")
        XCTAssertLessThan(size, 5_000_000)
        try db.close()
    }

    /// #516, #629: one damaged byte in the middle of the log, and a power loss that left the data file behind.
    func testDamagedByteInTheMiddleOfTheLog() throws {
        var db = try open()
        try db.persist()
        let before = try Data(contentsOf: url)
        for i in 0..<10 { _ = try db.insert(rec("r\(i)")) }
        try crash(db)
        let log = url.deletingPathExtension().appendingPathExtension("wal")
        var bytes = try Data(contentsOf: log)
        bytes[2 * 4112 + 100] ^= 0xFF          // inside the third of ten entries
        try bytes.write(to: log)
        try before.write(to: url)
        note(attempt("open") { db = try self.open() })
        note("of 10 confirmed records: \(names(db)); log is now \(try Data(contentsOf: log).count) bytes")
        XCTAssertNotEqual(try Data(contentsOf: log).count, 0, "the log is gone, the other records cannot be recovered")
        try db.close()
    }

    /// #668: a deleted page came back after a kill, when the write before it had put other pages in the log too.
    func testDeletedPageStaysDeletedAfterAKill() throws {
        let key = SymmetricKey(size: .bits256)
        for large in [true, false] {
            let store = try PageStore(fileURL: url, key: key)
            if large {
                var next = 0
                _ = try store.writePageWithOverflow(index: 0, plaintext: Data(repeating: 7, count: 9_000)) { next += 1; return next }
            } else {
                try store.writePageUnsynchronized(index: 1, plaintext: Data(repeating: 1, count: 100))
                try store.writePage(index: 0, plaintext: Data(repeating: 7, count: 100))
            }
            XCTAssertNotNil(try store.readPage(index: 0))
            try store.deletePage(index: 0)
            let saved = dir.appendingPathExtension("saved")
            try FileManager.default.copyItem(at: dir, to: saved)
            store.close()
            try FileManager.default.removeItem(at: dir)
            try FileManager.default.moveItem(at: saved, to: dir)
            let reopened = try PageStore(fileURL: url, key: key)
            let page = try reopened.readPage(index: 0)
            note("\(large ? "large record" : "two pages"): the deleted page is \(page == nil ? "gone" : "back")")
            XCTAssertNil(page)
            reopened.close()
            for file in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) { try FileManager.default.removeItem(at: file) }
        }
    }

    /// #617: two first opens at once.
    func testTwoFirstOpensAtOnce() throws {
        var locked = 0
        for round in 0..<20 {
            let url = dir.appendingPathComponent("s\(round).blazedb"), password = self.password
            DispatchQueue.concurrentPerform(iterations: 4) { _ in try? BlazeDBClient(name: "s", fileURL: url, password: password).close() }
            BlazeDBClient.clearSessionKeys(); BlazeDBClient.clearCachedKey()
            do { try BlazeDBClient(name: "s", fileURL: url, password: password).close() } catch { locked += 1; if locked == 1 { note("\(error)") } }
        }
        note("20 new databases, each opened by 4 threads at once: \(locked) cannot be opened any more")
        XCTAssertEqual(locked, 0)
    }

    /// #638: insertMany that throws, then the id is stored with another value.
    func testIndexAfterAFailedInsertMany() throws {
        let db = try open()
        try db.createIndex(on: "age")
        let used = try db.insert(BlazeDataRecord(["age": .int(1)])), id = UUID()
        _ = attempt("") { _ = try db.insertMany([BlazeDataRecord(["id": .uuid(id), "age": .int(30)]), BlazeDataRecord(["id": .uuid(used), "age": .int(2)])]) }
        _ = try db.insert(BlazeDataRecord(["id": .uuid(id), "age": .int(99)]))
        let found = try db.query().whereRange("age", min: .int(30), max: .int(30)).execute().records.compactMap { $0.storage["age"]?.intValue }
        note("records with age 30 to 30: \(found)")
        XCTAssertEqual(found, [])
        try db.close()
    }

    /// #659
    func testWhereRangeAfterAReopen() throws {
        var db = try open()
        try db.createIndex(on: "price")
        let id = try db.insert(BlazeDataRecord(["price": .double(5.0)]))
        try db.close(); db = try open()
        try db.updateFields(id: id, fields: ["price": .double(9.0)])
        let found = try db.query().whereRange("price", min: .double(5), max: .double(5)).execute().records.compactMap { $0.storage["price"]?.doubleValue }
        note("records with price 5 to 5: \(found)")
        XCTAssertEqual(found, [])
        try db.close()
    }

    /// #680 and #645, unified log mode, PageStore only.
    func testUnifiedLogMode() throws {
        try FailingSync.require()
        let key = SymmetricKey(size: .bits256), old = Data("old".utf8), new = Data("new".utf8)
        var store = try PageStore(fileURL: url, key: key, walMode: .unified)
        try store.writePage(index: 0, plaintext: old); try store.checkpoint(); store.close()
        let oldFile = try Data(contentsOf: url)
        store = try PageStore(fileURL: url, key: key, walMode: .unified)
        try store.writePageUnsynchronized(index: 0, plaintext: new)
        FailingSync.failNext(1)
        note(attempt("synchronize whose data file sync fails") { try store.synchronize() })
        FailingSync.failNext(0)
        note(attempt("synchronize again") { try store.synchronize() })
        FailingSync.failNext(1)
        note(attempt("checkpoint whose sync fails") { try store.checkpoint() })
        FailingSync.failNext(0)
        let h = try FileHandle(forUpdating: url); h.write(oldFile); try h.close()   // the system dropped the page
        store.close()
        store = try PageStore(fileURL: url, key: key, walMode: .unified)
        let read = try store.readPage(index: 0).map { String(decoding: $0, as: UTF8.self) }
        note("#680: confirmed page after a reopen: \(read ?? "nil")")
        XCTAssertEqual(read, "new")

        try store.writePage(index: 1, plaintext: old)
        try store.deletePage(index: 1)
        let files = try [url, url.deletingPathExtension().appendingPathExtension("wal")].map { ($0, try Data(contentsOf: $0)) }
        store.close()
        for (u, d) in files { try d.write(to: u) }
        store = try PageStore(fileURL: url, key: key, walMode: .unified)
        let deleted = try store.readPage(index: 1).map { String(decoding: $0, as: UTF8.self) }
        note("#645: deleted page after a kill: \(deleted ?? "nil")")
        XCTAssertNil(deleted)
        store.close()
    }
}
