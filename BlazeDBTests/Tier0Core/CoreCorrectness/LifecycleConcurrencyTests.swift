//
//  LifecycleConcurrencyTests.swift
//  BlazeDBTests — #295 vacuum exclusivity, #296 close vs writers
//

import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class LifecycleConcurrencyTests: XCTestCase {
    private var dbURL: URL!
    private var db: BlazeDBClient!

    override func setUp() {
        super.setUp()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LifeConc-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        dbURL = folder.appendingPathComponent("LifeConc.blazedb")
        db = try! BlazeDBClient(
            name: "LifeConc",
            fileURL: dbURL,
            password: "LifeConc-Pass_123!"
        )
    }

    override func tearDown() {
        try? db.close()
        try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
        db = nil
        dbURL = nil
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        super.tearDown()
    }

    /// #295: VACUUM must reject an open client transaction.
    func testVacuum_WhileTransactionOpen_Throws() throws {
        for i in 0..<5 {
            _ = try db.insert(BlazeDataRecord(["id": .uuid(UUID()), "n": .int(i)]))
        }
        try db.beginTransaction()
        XCTAssertThrowsError(try db.vacuum()) { error in
            guard case BlazeDBError.transactionFailed = error else {
                return XCTFail("Expected transactionFailed, got \(error)")
            }
        }
        try db.rollbackTransaction()
    }

    /// #295: concurrent inserts during vacuum must not crash; DB remains usable.
    func testVacuum_WithConcurrentInserts_DoesNotCrash() throws {
        for i in 0..<30 {
            _ = try db.insert(BlazeDataRecord(["id": .uuid(UUID()), "n": .int(i)]))
        }

        let client = db!
        let group = DispatchGroup()

        for i in 0..<40 {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                _ = try? client.insert(BlazeDataRecord([
                    "id": .uuid(UUID()),
                    "n": .int(1000 + i)
                ]))
            }
        }

        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            _ = try? client.vacuum()
        }

        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        _ = try client.insert(BlazeDataRecord(["id": .uuid(UUID()), "n": .int(9999)]))
        XCTAssertGreaterThan(try client.fetchAll().count, 0)
    }

    /// A read that overlaps vacuum() sees every record.
    func testReadsDuringVacuumSeeEveryRecord() throws {
        // Large records, so that they are not all served from the page cache.
        let ids = try db.insertMany((0..<40).map { BlazeDataRecord(["n": .int($0), "body": .string(String(repeating: "x", count: 9_000))]) })
        let client = db!
        let group = DispatchGroup()
        let lock = NSLock()
        nonisolated(unsafe) var problems: [String: Int] = [:]
        nonisolated(unsafe) var vacuuming = true
        @Sendable func check(_ label: String, _ read: () throws -> Bool) {
            var problem: String?
            do { if try !read() { problem = "\(label): incomplete" } } catch { problem = "\(label): \(error)" }
            guard let problem else { return }
            lock.withLock { problems[problem, default: 0] += 1 }
        }
        for _ in 0..<4 {
            DispatchQueue.global().async(group: group) {
                while lock.withLock({ vacuuming }) {
                    check("fetchAll") { try client.fetchAll().count == ids.count }
                    check("fetch") { try client.fetch(id: ids[7]) != nil }
                    check("update") { try client.updateFields(id: ids[8], fields: ["n": .int(8)]); return true }
                    check("count") { client.getRecordCount() == ids.count && !client.isMVCCEnabled() }
                }
            }
        }
        for _ in 0..<15 { try client.vacuum() }
        lock.withLock { vacuuming = false }
        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(problems, [:])
    }

    /// vacuum() closes the old file, and the system gives its descriptor number to the new one.
    /// A read that still holds the old collection must not read the new file with the old catalog. It goes on in the new
    /// collection, and is refused when there is none.
    func testReplacedCollectionNeverReadsTheNewFile() throws {
        for mvcc in [false, true] {
            db.setMVCCEnabled(mvcc)
            let ids = try db.insertMany((0..<20).map { BlazeDataRecord(["n": .int($0)]) })
            let replaced = db.collection
            try db.vacuum()
            replaced.store.pageCache.clear()
            replaced.recordCache.clear()
            #if !BLAZEDB_LINUX_CORE
            replaced.clearFetchAllCache()
            #endif
            XCTAssertEqual(try replaced.fetch(id: ids[7])?.storage["n"], .int(7))
            XCTAssertEqual(Set(try replaced.fetchAll().compactMap { $0.storage["id"]?.uuidValue }), Set(try db.fetchAll().compactMap { $0.storage["id"]?.uuidValue }))
            XCTAssertEqual(try replaced.fetchBatch(ids: ids).count, ids.count)
            replaced.current = nil
            XCTAssertThrowsError(try replaced.fetch(id: ids[7]))
            XCTAssertThrowsError(try replaced.fetchAll())
            XCTAssertThrowsError(try replaced.fetchBatch(ids: ids))
            #if !BLAZEDB_LINUX_CORE
            XCTAssertThrowsError(try replaced.searchOptimized(query: "x", in: ["n"]))
            #endif
            XCTAssertEqual(try db.fetchBatch(ids: ids).count, ids.count)
            XCTAssertEqual(db.isMVCCEnabled(), mvcc, "vacuum() must keep the mode (#456)")
        }
    }

    /// The old files are renamed one after the other. When the second rename fails, both must be back.
    func testVacuumThatCannotBackUpTheCatalogKeepsTheDatabase() throws {
        let ids = try db.insertMany((0..<20).map { BlazeDataRecord(["n": .int($0)]) })
        setenv("BLAZEDB_SIMULATE_VACUUM_BACKUP_FAILURE", "1", 1)
        XCTAssertThrowsError(try db.vacuum())
        unsetenv("BLAZEDB_SIMULATE_VACUUM_BACKUP_FAILURE")
        XCTAssertEqual(try db.fetchAll().count, ids.count)
        let id = try db.insert(BlazeDataRecord(["n": .int(99)]))
        try db.close()
        db = try BlazeDBClient(name: "LifeConc", fileURL: dbURL, password: "LifeConc-Pass_123!")
        XCTAssertEqual(try db.fetchAll().count, ids.count + 1)
        XCTAssertNotNil(try db.fetch(id: id))
    }

    func testFailedVacuumKeepsRecordsAndMode() throws {
        db.setMVCCEnabled(true)
        let ids = try db.insertMany((0..<20).map { BlazeDataRecord(["n": .int($0)]) })
        setenv("BLAZEDB_SIMULATE_VACUUM_RENAME_FAILURE", "1", 1)
        defer { unsetenv("BLAZEDB_SIMULATE_VACUUM_RENAME_FAILURE") }
        XCTAssertThrowsError(try db.vacuum())
        XCTAssertTrue(db.isMVCCEnabled())
        XCTAssertEqual(try db.fetchAll().count, ids.count)
    }

    /// They used to enter the collection's queue twice, which hangs once a writer waits in between.
    func testHealthDuringWritesDoesNotDeadlock() throws {
        _ = try db.insertMany((0..<20).map { BlazeDataRecord(["n": .int($0)]) })
        let client = db!
        let group = DispatchGroup()
        for i in 0..<4 {
            group.enter()
            Thread.detachNewThread { [group] in
                for n in 0..<60 {
                    if i == 0 { _ = try? client.insert(BlazeDataRecord(["n": .int(n)])) } else { _ = try? client.health() }
                }
                group.leave()
            }
        }
        guard group.wait(timeout: .now() + 60) == .success else {
            fatalError("deadlock: health() and a writer wait for each other")
        }
    }

    /// ThreadSanitizer checks this one: the first use of the garbage collector, and changing its settings, from many threads.
    func testGarbageCollectorIsSafeToUseFromManyThreads() throws {
        db.setMVCCEnabled(true)
        let client = db!
        DispatchQueue.concurrentPerform(iterations: 40) { n in
            switch n % 4 {
            case 0: _ = client.getGCStats()
            case 1: client.configureGC(MVCCGCConfiguration())
            case 2: _ = try? client.stats()
            default: _ = try? client.insert(BlazeDataRecord(["n": .int(n)]))
            }
        }
        XCTAssertEqual(try db.fetchAll().count, 10)
    }

    /// #296: close concurrent with writers must not trap; post-close ops fail cleanly.
    func testClose_WithConcurrentInserts_DoesNotCrash() throws {
        for i in 0..<10 {
            _ = try db.insert(BlazeDataRecord(["id": .uuid(UUID()), "n": .int(i)]))
        }

        let client = db!
        let group = DispatchGroup()
        for i in 0..<50 {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                _ = try? client.insert(BlazeDataRecord([
                    "id": .uuid(UUID()),
                    "n": .int(5000 + i)
                ]))
            }
        }

        group.enter()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            defer { group.leave() }
            try? client.close()
        }

        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        XCTAssertTrue(client.isClosed)
        XCTAssertThrowsError(try client.insert(BlazeDataRecord(["id": .uuid(UUID()), "n": .int(1)])))
    }
}
