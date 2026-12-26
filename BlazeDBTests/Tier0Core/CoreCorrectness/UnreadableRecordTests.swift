import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// One unreadable record must neither hide the others nor disappear without a trace.
final class UnreadableRecordTests: XCTestCase {
    private let password = "Unreadable-2026-Strong!"
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("app.blazedb") }
    private var metaURL: URL { dir.appendingPathComponent("app.meta") }

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        BlazeDBClient.clearCachedKey()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("unreadable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: dir)
    }

    private func open() throws -> BlazeDBClient {
        try BlazeDBClient(name: "app", fileURL: url, password: password)
    }

    /// A closed database of `count` records, every third one larger than a page.
    private func makeDatabase(count: Int = 20) throws -> (ids: [UUID], pages: [UUID: [Int]]) {
        let db = try open()
        let ids = try db.insertMany((0..<count).map { n in
            BlazeDataRecord(["n": .int(n), "body": .string(String(repeating: "\(n) ", count: n % 3 == 0 ? 3_000 : 5))])
        })
        try db.persist()
        let pages = db.collection.indexMap
        try db.close()
        return (ids, pages)
    }

    private func patch(page: Int, at offset: Int = 0, with bytes: Data) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(page * 4096 + offset))
        handle.write(bytes)
    }

    /// Checks every kind of read against a database where exactly `lost` cannot be read.
    private func assertReads(
        _ ids: [UUID], lost: [UUID: UnreadableRecord.Reason], file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let healthy = Set(ids).subtracting(lost.keys)
        for mvcc in [false, true] {
            let before = [try Data(contentsOf: url), try Data(contentsOf: metaURL)]
            let db = try open()
            db.setMVCCEnabled(mvcc)
            func found(_ records: [BlazeDataRecord]) -> Set<UUID> { Set(records.compactMap { $0.storage["id"]?.uuidValue }) }

            XCTAssertEqual(found(try db.fetchAll()), healthy, "fetchAll mvcc=\(mvcc)", file: file, line: line)
            XCTAssertEqual(Set(try db.collection.fetchBatch(ids: ids).keys), healthy, "fetchBatch mvcc=\(mvcc)", file: file, line: line)
            let report = try db.readAll()
            XCTAssertEqual(found(report.records), healthy, file: file, line: line)
            XCTAssertEqual(
                Dictionary(uniqueKeysWithValues: report.unreadable.map { ($0.id, $0.reason) }), lost, "mvcc=\(mvcc)", file: file, line: line
            )
            XCTAssertEqual(report.isComplete, lost.isEmpty, file: file, line: line)
            for id in healthy { XCTAssertNotNil(try db.fetch(id: id), file: file, line: line) }
            for id in lost.keys { XCTAssertThrowsError(try db.fetch(id: id), "mvcc=\(mvcc)", file: file, line: line) }
            if lost.isEmpty {
                XCTAssertEqual(try report.requireComplete().count, ids.count, file: file, line: line)
            } else {
                XCTAssertThrowsError(try report.requireComplete(), file: file, line: line) { error in
                    guard case BlazeDBError.corruptedData = error else { return XCTFail("\(error)", file: file, line: line) }
                }
            }
            XCTAssertEqual([try Data(contentsOf: url), try Data(contentsOf: metaURL)], before, "reads changed a file", file: file, line: line)
            // vacuum() and close() save the catalog again. It must still list the unreadable records.
            if !lost.isEmpty { XCTAssertThrowsError(try db.vacuum(), file: file, line: line) }
            XCTAssertEqual(Set(db.collection.indexMap.keys), Set(ids), file: file, line: line)
            try db.close()
            XCTAssertEqual(try Data(contentsOf: url), before[0], file: file, line: line)
        }
    }

    func testHealthyDatabaseIsComplete() throws {
        let (ids, _) = try makeDatabase()
        try assertReads(ids, lost: [:])
    }

    func testAlteredPageFailsAuthentication() throws {
        let (ids, pages) = try makeDatabase()
        try patch(page: pages[ids[4]]![0], at: 60, with: Data(repeating: 0xA5, count: 8))
        try assertReads(ids, lost: [ids[4]: .authenticationFailed])
    }

    func testOverwrittenPageIsDamaged() throws {
        let (ids, pages) = try makeDatabase()
        try patch(page: pages[ids[4]]![0], with: Data(repeating: 0xFF, count: 4096))
        try assertReads(ids, lost: [ids[4]: .damaged])
    }

    func testLargeRecordWithAlteredOrMissingPart() throws {
        let (ids, pages) = try makeDatabase()
        XCTAssertGreaterThan(pages[ids[3]]!.count, 1)
        try patch(page: pages[ids[3]]![1], at: 60, with: Data(repeating: 0xA5, count: 8))
        try patch(page: pages[ids[6]]![1], with: Data(repeating: 0, count: 4096))
        try assertReads(ids, lost: [ids[3]: .authenticationFailed, ids[6]: .damaged])
    }

    func testEmptyPageIsReportedAsEmpty() throws {
        let (ids, pages) = try makeDatabase()
        try patch(page: pages[ids[4]]![0], with: Data(repeating: 0, count: 4096))
        for mvcc in [false, true] {
            let db = try open()
            db.setMVCCEnabled(mvcc)
            XCTAssertEqual(try db.readAll().unreadable.map(\.reason), [.empty], "mvcc=\(mvcc)")
            XCTAssertEqual(try db.fetchAll().count, ids.count - 1)
            try db.close()
        }
    }

    func testFileCutOffInsideALargeRecord() throws {
        let (ids, pages) = try makeDatabase(count: 4)
        let last = pages[ids[3]]!
        XCTAssertGreaterThan(last.count, 1)
        let handle = try FileHandle(forUpdating: url)
        try handle.truncate(atOffset: UInt64((last[0] + 1) * 4096))
        try handle.close()
        try assertReads(ids, lost: [ids[3]: .damaged])
    }

    func testNewerPageFormatIsUnsupportedNotDamaged() throws {
        let (ids, pages) = try makeDatabase()
        try patch(page: pages[ids[4]]![0], at: 4, with: Data([0x09]))
        try assertReads(ids, lost: [ids[4]: .unsupportedVersion])
    }

    func testTruncatedFile() throws {
        let (ids, pages) = try makeDatabase()
        let cut = pages[ids[10]]![0]
        let handle = try FileHandle(forUpdating: url)
        try handle.truncate(atOffset: UInt64(cut * 4096))
        try handle.close()
        let lost = ids.filter { pages[$0]!.contains { $0 >= cut } }
        XCTAssertGreaterThan(lost.count, 5)
        try assertReads(ids, lost: Dictionary(uniqueKeysWithValues: lost.map { ($0, .damaged) }))
    }

    /// 16 damaged large records used to make every other record in the store look deleted.
    func testManyDamagedRecordsDoNotHideTheOthers() throws {
        let (ids, pages) = try makeDatabase(count: 90)
        let large = ids.filter { pages[$0]!.count > 1 }.prefix(20)
        XCTAssertEqual(large.count, 20)
        for id in large { try patch(page: pages[id]![1], with: Data(repeating: 0xFF, count: 4096)) }
        try assertReads(ids, lost: Dictionary(uniqueKeysWithValues: large.map { ($0, .damaged) }))
    }

    func testReasonsForDecodingErrors() {
        func reason(_ error: Error) -> UnreadableRecord.Reason { UnreadableRecord(id: UUID(), error: error).reason }
        XCTAssertEqual(reason(BlazeBinaryError.unsupportedVersion(9)), .unsupportedVersion)
        XCTAssertEqual(reason(BlazeBinaryError.invalidFormat("x")), .undecodable)
        XCTAssertEqual(reason(PageStore.PageError.empty), .empty)
        XCTAssertEqual(reason(BlazeDBError.permissionDenied(operation: "read")), .inaccessible)
    }

    /// A locked iPhone refuses reads for a while. That is no verdict on any record.
    func testInaccessibleFileIsNotReportedAsDamageOrAsEmpty() throws {
        let (ids, _) = try makeDatabase()
        for mvcc in [false, true] {
            let db = try open()
            db.setMVCCEnabled(mvcc)
            func dropCaches() {
                db.collection.store.pageCache.clear()
                db.collection.recordCache.clear()
                #if !BLAZEDB_LINUX_CORE
                db.collection.clearFetchAllCache()
                #endif
            }
            dropCaches()
            PageStore._setReadFailureForTests(EPERM)
            defer { PageStore._setReadFailureForTests(nil) }
            for read in [{ _ = try db.fetchAll() }, { _ = try db.fetch(id: ids[3]) }, { _ = try db.readAll().requireComplete() }] {
                XCTAssertThrowsError(try read()) { error in
                    guard case BlazeDBError.permissionDenied = error else { return XCTFail("mvcc=\(mvcc) \(error)") }
                }
            }
            XCTAssertEqual(Set(try db.readAll().unreadable.map(\.reason)), [.inaccessible])
            PageStore._setReadFailureForTests(nil)
            XCTAssertEqual(try db.readAll().requireComplete().count, ids.count, "readable again")
            try db.close()
        }
    }

    private func dropCaches(_ db: BlazeDBClient) {
        db.collection.store.pageCache.clear()
        db.collection.recordCache.clear()
        #if !BLAZEDB_LINUX_CORE
        db.collection.clearFetchAllCache()
        #endif
    }

    /// An I/O error on some pages is not a reason to withhold the records that were read.
    func testReadErrorOnSomeRecordsReturnsTheOthers() throws {
        let (ids, _) = try makeDatabase()
        let db = try open()
        defer { try? db.close() }
        dropCaches(db)
        for id in ids.prefix(5) { _ = try db.fetch(id: id) }
        PageStore._setReadFailureForTests(EIO)
        defer { PageStore._setReadFailureForTests(nil) }
        XCTAssertEqual(try db.fetchAll().count, 5)
        XCTAssertEqual(try db.readAll().unreadable.map(\.reason), Array(repeating: .inaccessible, count: 15))
        XCTAssertThrowsError(try db.readAll().requireComplete())
        dropCaches(db)
        XCTAssertThrowsError(try db.fetchAll(), "nothing could be read")
    }

    /// The backup of a transaction that never started must not be restored by the next open.
    func testFailedBeginTransactionDoesNotDropLaterWrites() throws {
        let (ids, _) = try makeDatabase()
        var db = try open()
        dropCaches(db)
        PageStore._setReadFailureForTests(EPERM)
        XCTAssertThrowsError(try db.beginTransaction())
        PageStore._setReadFailureForTests(nil)
        let later = try db.insert(BlazeDataRecord(["n": .int(99)]))
        try db.close()
        db = try open()
        XCTAssertNotNil(try db.fetch(id: later))
        XCTAssertEqual(try db.fetchAll().count, ids.count + 1)
        try db.beginTransaction()
        try db.rollbackTransaction()
        try db.close()
    }

    func testTransactionsWorkNextToADamagedRecord() throws {
        let (ids, pages) = try makeDatabase()
        try patch(page: pages[ids[4]]![0], at: 60, with: Data(repeating: 0xA5, count: 8))
        let db = try open()
        try db.beginTransaction()
        try db.delete(id: ids[3])
        _ = try db.insert(BlazeDataRecord(["n": .int(99)]))
        try db.rollbackTransaction()
        XCTAssertEqual(try db.fetchAll().count, ids.count - 1)
        XCTAssertEqual(try db.readAll().unreadable.map(\.id), [ids[4]])
        // The way to get rid of it
        XCTAssertThrowsError(try db.delete(id: ids[4]))
        XCTAssertEqual(try db.deleteMany(ids: [ids[4]]), 1)
        XCTAssertTrue(try db.readAll().isComplete)
        try db.vacuum()
        try db.close()
    }

    #if !BLAZEDB_LINUX_CORE
    func testIndexedSearchSaysWhenItCannotRead() throws {
        let db = try open()
        let ids = try db.insertMany((0..<6).map { BlazeDataRecord(["title": .string("apple \($0)")]) })
        try db.collection.enableSearch(on: ["title"])
        try db.persist()
        let page = db.collection.indexMap[ids[2]]![0]
        XCTAssertEqual(try db.collection.searchOptimized(query: "apple", in: ["title"]).count, 6)
        dropCaches(db)
        PageStore._setReadFailureForTests(EPERM)
        XCTAssertThrowsError(try db.collection.searchOptimized(query: "apple", in: ["title"]))
        PageStore._setReadFailureForTests(nil)
        try patch(page: page, with: Data(repeating: 0xFF, count: 4096))
        XCTAssertEqual(try db.collection.searchOptimized(query: "apple", in: ["title"]).count, 5)
        try db.close()
    }
    #endif

    func testLazyQuerySaysWhenItStoppedEarly() throws {
        let (ids, pages) = try makeDatabase()
        try patch(page: pages[ids[4]]![0], with: Data(repeating: 0xFF, count: 4096))
        let db = try open()
        let whole = try db.query().lazy()
        XCTAssertEqual(whole.reduce(0) { n, _ in n + 1 }, ids.count - 1)
        XCTAssertNil(whole.error)

        let compacted = try db.query().lazy()
        XCTAssertNotNil(compacted.next())
        try db.deleteMany(ids: [ids[4]])
        try db.vacuum()
        XCTAssertEqual(compacted.reduce(0) { n, _ in n + 1 }, ids.count - 2, "vacuum() does not end it")
        XCTAssertNil(compacted.error)

        let blocked = try db.query().lazy()
        dropCaches(db)
        PageStore._setReadFailureForTests(EPERM)
        XCTAssertNil(blocked.next())
        PageStore._setReadFailureForTests(nil)
        XCTAssertNotNil(blocked.error)

        let interrupted = try db.query().lazy()
        XCTAssertNotNil(interrupted.next())
        dropCaches(db)
        try db.close()
        XCTAssertNil(interrupted.next())
        XCTAssertNotNil(interrupted.error)
    }

    /// A record deleted while readAll() runs is gone, not damaged.
    func testDeletesDuringMVCCReadsAreNotReportedAsLoss() throws {
        let db = try open()
        db.setMVCCEnabled(true)
        let ids = try db.insertMany((0..<300).map { BlazeDataRecord(["n": .int($0)]) })
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            for id in ids.prefix(200) {
                try? db.delete(id: id)
                _ = try? db.insert(BlazeDataRecord(["n": .int(-1)]))
            }
        }
        while group.wait(timeout: .now()) == .timedOut {
            dropCaches(db)
            let report = try db.readAll()
            XCTAssertEqual(report.unreadable.count, 0, "\(report.unreadable.first.map { "\($0)" } ?? "")")
        }
        XCTAssertEqual(try db.readAll().requireComplete().count, 300)
        try db.close()
    }
}
