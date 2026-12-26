import Foundation
import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

#if !canImport(Darwin)
private func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }
#endif

/// `setMVCCEnabled(_:)` while other threads use the database.
final class MVCCSwitchTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("mvcc-switch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        try? FileManager.default.removeItem(at: dir)
    }

    private func open() throws -> BlazeDBClient {
        try BlazeDBClient(name: "app", fileURL: dir.appendingPathComponent("app.blazedb"), password: "Mvcc-Switch-2026!")
    }

    /// Switching MVCC on lists the records one by one. A read at that moment returned only the ones listed so far, and
    /// an export was written without the others.
    func testReadsAndExportsAreCompleteWhileMVCCIsSwitched() throws {
        let db = try open()
        defer { try? db.close() }
        let count = 1_000
        _ = try db.insertMany((0..<count).map { BlazeDataRecord(["value": .int($0)]) })
        nonisolated(unsafe) let shared = db
        let end = Date().addingTimeInterval(3)
        let group = DispatchGroup()
        func thread(_ body: @escaping @Sendable () throws -> Void) {
            DispatchQueue.global().async(group: group) {
                while Date() < end { do { try autoreleasepool(invoking: body) } catch { XCTFail("\(error)") } }
            }
        }
        thread {
            shared.setMVCCEnabled(true)
            usleep(2_000)
            shared.setMVCCEnabled(false)
        }
        thread { XCTAssertEqual(try shared.fetchAll().count, count, "fetchAll()") }
        thread { XCTAssertEqual(try shared.query().whereRange("value", min: .int(0), max: nil).execute().records.count, count, "query") }
        thread { XCTAssertEqual(try shared.recordsForExport().count, count, "export(to:)") }
        thread { for id in try shared.fetchAll().prefix(20).compactMap({ $0.storage["id"]?.uuidValue }) { XCTAssertNotNil(try shared.fetch(id: id)) } }
        group.wait()
    }

    /// The check of a unique index reads all records. While it saw only a part of them, it let a second one with the same
    /// value in, and that one stayed.
    func testAUniqueIndexAcceptsNoDuplicateWhileMVCCIsSwitched() throws {
        let db = try open()
        defer { try? db.close() }
        try db.createUniqueIndex(on: "email")
        let count = 500
        _ = try db.insertMany((0..<count).map { BlazeDataRecord(["email": .string("\($0)@example.com")]) })
        nonisolated(unsafe) let shared = db
        let end = Date().addingTimeInterval(4)
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            while Date() < end {
                shared.setMVCCEnabled(true)
                usleep(3_000)
                shared.setMVCCEnabled(false)
            }
        }
        var tries = 0
        while Date() < end {
            tries += 1
            // The last ones are listed last.
            let email = "\(count - 1 - tries % 50)@example.com"
            let stored = autoreleasepool { (try? db.insert(BlazeDataRecord(["email": .string(email)]))) != nil }
            XCTAssertFalse(stored, "\(email) is there twice")
        }
        group.wait()
        XCTAssertGreaterThan(tries, 20)
        XCTAssertEqual(try db.fetchAll().count, count)
    }

    /// An insert that began with MVCC off and was stored after the switch was in the file, but no read found it while
    /// MVCC stayed on, and `delete(id:)` did nothing without an error.
    func testAnInsertDuringTheSwitchIsFoundUpdatedAndDeleted() throws {
        let db = try open()
        defer { try? db.close() }
        nonisolated(unsafe) let shared = db
        for round in 0..<5 {
            db.setMVCCEnabled(false)
            // In a transaction, an insert has nothing to wait for before it decides how it stores the record.
            try db.beginTransaction()
            let reading = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
            let group = DispatchGroup()
            // A read that takes a while. The switch waits for it.
            db.collection.queue.async(group: group) { reading.signal(); finish.wait() }
            reading.wait()
            Thread.detachNewThread { shared.setMVCCEnabled(true) }
            usleep(20_000)
            nonisolated(unsafe) var id: UUID?
            DispatchQueue.global().async(group: group) {
                do { id = try shared.insert(BlazeDataRecord(["value": .int(round)])) } catch { XCTFail("\(error)") }
            }
            usleep(20_000)
            finish.signal()
            group.wait()
            let stored = try XCTUnwrap(id)
            while !db.isMVCCEnabled() { usleep(100) }
            XCTAssertEqual(try db.fetch(id: stored)?.storage["value"], .int(round), "round \(round)")
            XCTAssertEqual(try db.fetchAll().count, 1, "round \(round)")
            XCTAssertNoThrow(try db.update(id: stored, with: BlazeDataRecord(["value": .int(-1)])), "round \(round)")
            try db.delete(id: stored)
            db.setMVCCEnabled(false)
            XCTAssertNil(try db.fetch(id: stored), "a deleted record is there, round \(round)")
            try db.rollbackTransaction()
        }
    }

    /// A record that looks unreadable is read again, because a delete can have freed its page after it was listed. When
    /// MVCC was switched off meanwhile, that second look used versions that nobody kept up to date, and called a record
    /// that was deleted and inserted again damaged.
    func testARecordInsertedAgainIsNotCalledDamagedAfterTheSwitch() throws {
        let db = try open()
        defer { try? db.close() }
        let ids = (0..<1_500).map { _ in UUID() }
        func record(_ i: Int) -> BlazeDataRecord { BlazeDataRecord(["id": .uuid(ids[i]), "value": .int(i)]) }
        _ = try db.insertMany(ids.indices.map(record))
        nonisolated(unsafe) let shared = db
        for round in 0..<10 {
            db.setMVCCEnabled(true)
            let group = DispatchGroup(), started = DispatchSemaphore(value: 0)
            DispatchQueue.global().async(group: group) {
                started.signal()
                do {
                    let report = try shared.collection.readAll()
                    XCTAssertEqual(report.unreadable.count, 0, "round \(round)")
                } catch { XCTFail("\(error)") }
            }
            started.wait()
            usleep(2_000)
            db.setMVCCEnabled(false)
            // The records get each other's pages.
            for i in ids.indices.suffix(100) { try db.delete(id: ids[i]) }
            for i in ids.indices.suffix(100).reversed() { _ = try db.insert(record(i)) }
            group.wait()
        }
    }

    /// The list of all records is kept for some seconds. Reading it again does not wait for a write that is running.
    func testARepeatedFetchAllDoesNotWaitForAWrite() throws {
        let db = try open()
        defer { try? db.close() }
        _ = try db.insertMany((0..<10).map { BlazeDataRecord(["value": .int($0)]) })
        XCTAssertEqual(try db.fetchAll().count, 10)
        nonisolated(unsafe) let shared = db
        let writing = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0), read = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { shared.collection.queue.sync(flags: .barrier) { writing.signal(); finish.wait() } }
        writing.wait()
        DispatchQueue.global().async {
            XCTAssertEqual(try? shared.fetchAll().count, 10)
            read.signal()
        }
        #if !BLAZEDB_LINUX_CORE
        XCTAssertEqual(read.wait(timeout: .now() + 3), .success, "fetchAll() waited for the write")
        #endif
        finish.signal()
        #if BLAZEDB_LINUX_CORE
        read.wait()
        #endif
    }
}
