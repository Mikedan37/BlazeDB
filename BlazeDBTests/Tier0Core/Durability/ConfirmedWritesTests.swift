import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// What a call reported as saved stays saved, a call that failed leaves a usable database, and a healthy
/// database of 2.8.2 keeps working.
final class ConfirmedWritesTests: XCTestCase {
    private let password = "ConfirmedWrites-2026!"
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("app.blazedb") }
    private var meta: URL { dir.appendingPathComponent("app.meta") }

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        BlazeDBClient.clearCachedKey()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("confirmed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: dir)
    }

    private func open() throws -> BlazeDBClient { try BlazeDBClient(name: "app", fileURL: url, password: password) }
    private func row(_ n: Int) -> BlazeDataRecord { BlazeDataRecord(["n": .int(n)]) }
    private func numbers(_ db: BlazeDBClient) throws -> [Int] { try db.fetchAll().compactMap { $0.storage["n"]?.intValue }.sorted() }

    private func patch(page: Int, at offset: Int = 0, with bytes: Data) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(page * 4096 + offset))
        handle.write(bytes)
    }

    // MARK: - Saved stays saved

    /// The catalog cannot be saved on a locked iPhone. The log must then outlive close().
    func testInsertManySurvivesCloseWhenTheCatalogCannotBeSaved() throws {
        let db = try open()
        setenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE", "1", 1)
        XCTAssertEqual(try db.insertMany((0..<3).map(row)).count, 3)
        try? db.close()
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")

        let reopened = try open()
        defer { try? reopened.close() }
        XCTAssertEqual(try numbers(reopened), [0, 1, 2])
    }

    /// A tool that opens only the page file must not empty the log: the catalog lacks its records.
    func testOpeningOnlyThePageStoreKeepsTheLog() throws {
        let db = try open()
        for n in 0..<5 { try db.insert(row(n)) }
        let key = db.encryptionKey
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            try PageStore(fileURL: url, key: key).close()
            let reopened = try open()
            defer { try? reopened.close() }
            XCTAssertEqual(try numbers(reopened), Array(0..<5))
        }
    }

    func testACutOffTransactionBackupDoesNotReplaceTheDatabase() throws {
        let db = try open()
        try db.insertMany((0..<5).map(row))
        try db.beginTransaction()
        let backup = db.transactionBackupURL
        let complete = try Data(contentsOf: backup)
        db.collection.store.simulateCrashForTests()

        try withExtendedLifetime(db) {
            for cut in [Data(), Data(complete.dropLast())] {
                try cut.write(to: backup)
                let before = [try Data(contentsOf: url), try Data(contentsOf: meta)]
                XCTAssertThrowsError(try open()) { error in
                    guard case BlazeDBError.corruptedData(let location, _) = error else { return XCTFail("unexpected error: \(error)") }
                    XCTAssertEqual(location, backup.path)
                }
                XCTAssertEqual([try Data(contentsOf: url), try Data(contentsOf: meta)], before, "a refused open changed a file")
            }
            try complete.write(to: backup)
            let reopened = try open()
            defer { try? reopened.close() }
            XCTAssertEqual(try numbers(reopened), Array(0..<5))
        }
    }

    // MARK: - A failed write leaves a usable database

    private func assertUsable(_ db: BlazeDBClient, _ expected: [Int], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try numbers(db), expected, file: file, line: line)
        XCTAssertTrue(try db.readAll().unreadable.isEmpty, "the catalog lists records that are gone", file: file, line: line)
        for n in 100..<110 { XCTAssertNoThrow(try db.insert(row(n)), "insert \(n)", file: file, line: line) }
        XCTAssertNoThrow(try db.vacuum(), file: file, line: line)
        XCTAssertEqual(try numbers(db), expected + Array(100..<110), file: file, line: line)
    }

    private final class Counter: @unchecked Sendable { var value = 0 }

    func testDeleteManyThatIsRefusedDeletesNothing() throws {
        let db = try open()
        defer { try? db.close() }
        try db.insertMany((0..<10).map(row))
        let checked = Counter()
        db.enableRLS()
        db.rls.addPolicy(SecurityPolicy(name: "read", operation: .select, type: .permissive) { _, _ in true })
        db.rls.addPolicy(SecurityPolicy(name: "delete", operation: .delete, type: .permissive) { _, _ in
            checked.value += 1
            return checked.value <= 3
        })
        db.setRLSContext(userID: UUID(), teamIDs: [], roles: ["member"])
        XCTAssertThrowsError(try db.deleteMany(where: { _ in true }))
        db.disableRLS()
        try assertUsable(db, Array(0..<10))
    }

    /// purge() deletes what it can and then reports the record it could not read.
    func testPurgeThatFailsHalfWayKeepsTheDatabaseUsable() throws {
        let db = try open()
        let ids = try db.insertMany((0..<10).map(row))
        for id in ids.prefix(9) { try db.softDelete(id: id) }
        try db.persist()
        let page = try XCTUnwrap(db.collection.indexMap[ids[9]]?.first)
        try db.close()
        let original = try Data(contentsOf: url)[(page * 4096 + 60)..<(page * 4096 + 76)]
        try patch(page: page, at: 60, with: Data(repeating: 0xAB, count: 16))

        let damaged = try open()
        defer { try? damaged.close() }
        XCTAssertThrowsError(try damaged.purge())
        XCTAssertEqual(damaged.collection.indexMap.count, 1, "the purged records are gone")
        try patch(page: page, at: 60, with: original)
        damaged.collection.store.pageCache.clear()
        try assertUsable(damaged, [9])
    }

    /// The records that upsertMany stored before it failed must not come back after a crash either.
    func testUpsertManyThatFailsLeavesNothingBehind() async throws {
        let db = try databaseThatRejects(3)
        do {
            _ = try await db.upsertMany([row(1), row(2), row(3)])
            XCTFail("the third record must be rejected")
        } catch is Rejected {}
        try assertNothingCameBack(db)
    }

    private struct Rejected: Error {}

    private func databaseThatRejects(_ n: Int) throws -> BlazeDBClient {
        let db = try open()
        try db.insert(row(0))
        db.createTrigger(name: "rejects", event: .beforeInsert) { record, _ in
            if record.storage["n"]?.intValue == n { throw Rejected() }
        }
        return db
    }

    private func assertNothingCameBack(_ db: BlazeDBClient) throws {
        XCTAssertEqual(try numbers(db), [0])
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            let reopened = try open()
            defer { try? reopened.close() }
            try assertUsable(reopened, [0])
        }
    }

    // MARK: - Databases of 2.8.2 that were killed after a delete

    /// 2.8.2 emptied the page of a deleted record at once and saved the catalog up to 100 changes later.
    private func makeDatabaseWithDeletedRecordInCatalog(signed: Bool) throws {
        let db = try open()
        let ids = try db.insertMany((0..<5).map(row))
        try db.persist()
        let page = try XCTUnwrap(db.collection.indexMap[ids[2]]?.first)
        let key = db.encryptionKey, salt = db.kdfSalt
        try db.close()
        if !signed {
            // What 2.8.2 left after restore(from:) or an async vacuum.
            try StorageLayout.loadSecure(from: meta, signingKey: key, password: password, salt: salt).save(to: meta)
        }
        try patch(page: page, with: Data(repeating: 0, count: 4096))
    }

    func testVacuumDropsADeletedRecordThatTheCatalogStillLists() throws {
        for mvcc in [false, true] {
            try makeDatabaseWithDeletedRecordInCatalog(signed: true)
            let db = try open()
            db.setMVCCEnabled(mvcc)
            XCTAssertEqual(try db.readAll().unreadable.map(\.reason), [.empty])
            XCTAssertNoThrow(try db.vacuum(), "mvcc=\(mvcc)")
            XCTAssertTrue(try db.readAll().isComplete)
            XCTAssertEqual(try numbers(db), [0, 1, 3, 4])
            try db.close()
            tearDown()
            try setUpWithError()
        }
    }

    func testUnsignedCatalogMayListADeletedRecord() throws {
        try makeDatabaseWithDeletedRecordInCatalog(signed: false)
        let db = try open()
        defer { try? db.close() }
        XCTAssertEqual(try numbers(db), [0, 1, 3, 4])
        XCTAssertTrue(try db.readAll().isComplete)
    }

    /// Only empty pages count as deleted: with another key every page is unreadable, not empty.
    func testUnsignedCatalogWithAnotherPasswordIsStillRefused() throws {
        try makeDatabaseWithDeletedRecordInCatalog(signed: false)
        let before = try Data(contentsOf: meta)
        BlazeDBClient.clearCachedKey()
        BlazeDBClient.clearSessionKeys()
        XCTAssertThrowsError(try BlazeDBClient(name: "app", fileURL: url, password: "AnotherPassword-2026!"))
        XCTAssertEqual(try Data(contentsOf: meta), before)
    }
}
