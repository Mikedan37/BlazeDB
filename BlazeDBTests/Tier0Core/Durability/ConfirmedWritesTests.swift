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

    private func restart() throws {
        tearDown()
        try setUpWithError()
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

    /// A transaction or restore that could not begin must not undo, at the next open, what is written after it.
    func testWritesAfterATransactionThatCouldNotBeginAreKept() throws {
        for operation in ["beginTransaction", "restore"] {
            let db = try open()
            try db.insertMany([row(0)])
            let copy = dir.appendingPathComponent("copy.blazedb")
            _ = try db.backup(to: copy)
            // New files cannot be read, so handing the state file over to the drive fails.
            let mask = umask(0o400)
            defer { umask(mask) }
            let restore: (URL) throws -> Void = db.restore
            XCTAssertThrowsError(try operation == "restore" ? restore(copy) : db.beginTransaction(), operation)
            umask(mask)
            try db.insertMany([row(1), row(2)])
            try db.persist()
            try db.close()
            for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
                chmod(dir.appendingPathComponent(name).path, 0o600)
            }
            let reopened = try open()
            XCTAssertEqual(try numbers(reopened), [0, 1, 2], operation)
            try reopened.close()
            try restart()
        }
    }

    // MARK: - MVCC

    func testMVCCKeepsRecordsThatARollbackBroughtBack() throws {
        for change in ["delete", "update"] {
            let db = try open()
            db.setMVCCEnabled(true)
            let ids = try db.insertMany((0..<5).map(row))
            try db.beginTransaction()
            if change == "delete" { try db.delete(id: ids[2]) } else { try db.update(id: ids[2], with: row(99)) }
            try db.rollbackTransaction()
            XCTAssertEqual(try db.fetch(id: ids[2])?.storage["n"]?.intValue, 2, change)
            try assertUsable(db, Array(0..<5))
            try db.close()
            try restart()
        }
    }

    func testMVCCStaysOnAfterRollbackToSavepointAndRestore() throws {
        let db = try open()
        defer { try? db.close() }
        db.setMVCCEnabled(true)
        try db.insert(row(1))
        try db.beginTransaction()
        try db.savepoint("s")
        try db.insert(row(2))
        try db.rollbackToSavepoint("s")
        try db.commitTransaction()
        XCTAssertTrue(db.isMVCCEnabled())
        XCTAssertEqual(try numbers(db), [1])
        let copy = dir.appendingPathComponent("copy.blazedb")
        _ = try db.backup(to: copy)
        try db.insert(row(3))
        let restore: (URL) throws -> Void = db.restore
        try restore(copy)
        XCTAssertTrue(db.isMVCCEnabled())
        try assertUsable(db, [1])
    }

    // MARK: - Any order of operations

    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 31)
        }
    }

    /// Random writes, failed writes, transactions, purges, vacuums, closes and crashes against a dictionary.
    func testRandomOperationsMatchAModel() async throws {
        // More seeds locally: BLAZEDB_CRASH_SEEDS=200
        let seeds = UInt64(ProcessInfo.processInfo.environment["BLAZEDB_CRASH_SEEDS"] ?? "") ?? 12
        for mvcc in [false, true] {
            for seed in 1...seeds {
                try await runModel(mvcc: mvcc, seed: seed)
                try restart()
            }
        }
    }

    private func runModel(mvcc: Bool, seed: UInt64) async throws {
        var random = Generator(state: seed)
        var db = try modelDatabase(mvcc)
        var model: [UUID: Int] = [:]
        var next = 1
        var log: [String] = []
        for _ in 0..<40 {
            let size = [0, 0, 5_000, 12_000].randomElement(using: &random)!
            func record(_ id: UUID) -> BlazeDataRecord {
                defer { next += 1; model[id] = next - 1 }
                return BlazeDataRecord(["id": .uuid(id), "n": .int(next), "text": .string(String(repeating: "\(next) ", count: size / 5))])
            }
            let ids = model.keys.sorted { $0.uuidString < $1.uuidString }
            let some = ids.filter { _ in Int.random(in: 0..<4, using: &random) == 0 }
            let step = Int.random(in: 0..<12, using: &random)
            log.append("\(step)")
            switch step {
            case 0: try insert(db, record(UUID()))
            case 1: try insertMany(db, (0..<3).map { _ in record(UUID()) })
            case 2: for id in some { try update(db, id, record(id)) }
            case 3: for id in some { try delete(db, id); model[id] = nil }
            case 4: try deleteMany(db, some); some.forEach { model[$0] = nil }
            case 5: try softDeleteAndPurge(db, some); some.forEach { model[$0] = nil }
            case 6:
                // The updates before the failure stay, the added records go.
                let updates = some.map(record), before = model
                let added = (0..<Int.random(in: 0...3, using: &random)).map { _ in record(UUID()) }
                model = before
                do {
                    _ = try await db.upsertMany(updates + added + [row(-1)])
                    XCTFail("the last record must be rejected")
                } catch is Rejected {}
            case 7:
                let before = model
                try transaction(db, commit: false, delete: some, update: ids.filter { !some.contains($0) }.map(record), insert: [record(UUID())])
                model = before
            case 8:
                try transaction(db, commit: true, delete: some, update: ids.filter { !some.contains($0) }.map(record), insert: [record(UUID())])
                some.forEach { model[$0] = nil }
            case 9: try vacuum(db)
            case 10: collectGarbage(db)
            default:
                let old = db
                if Bool.random(using: &random) { try close(old) } else { old.collection.store.simulateCrashForTests() }
                db = try modelDatabase(mvcc)
                withExtendedLifetime(old) {}
            }
            let label = "mvcc=\(mvcc) seed=\(seed) steps=\(log.joined(separator: ","))"
            let report = try db.readAll()
            let stored = report.records.reduce(into: [UUID: Int]()) { $0[$1.storage["id"]!.uuidValue!] = $1.storage["n"]?.intValue }
            guard stored == model, report.isComplete else {
                XCTFail("\(label): \(stored.count) of \(model.count) records, unreadable: \(report.unreadable.map(\.reason))")
                break
            }
            for (id, n) in model { XCTAssertEqual(try value(db, id), n, label) }
        }
        try close(db)
    }

    private func modelDatabase(_ mvcc: Bool) throws -> BlazeDBClient {
        let db = try open()
        db.setMVCCEnabled(mvcc)
        db.createTrigger(name: "rejects", event: .beforeInsert) { record, _ in
            if record.storage["n"]?.intValue == -1 { throw Rejected() }
        }
        return db
    }

    // The async test needs the synchronous forms of these.
    private func insert(_ db: BlazeDBClient, _ record: BlazeDataRecord) throws { try db.insert(record) }
    private func insertMany(_ db: BlazeDBClient, _ records: [BlazeDataRecord]) throws { try db.insertMany(records) }
    private func update(_ db: BlazeDBClient, _ id: UUID, _ record: BlazeDataRecord) throws { try db.update(id: id, with: record) }
    private func delete(_ db: BlazeDBClient, _ id: UUID) throws { try db.delete(id: id) }
    private func deleteMany(_ db: BlazeDBClient, _ ids: [UUID]) throws { _ = try db.deleteMany(ids: ids) }
    private func vacuum(_ db: BlazeDBClient) throws { _ = try db.vacuum() }
    private func collectGarbage(_ db: BlazeDBClient) { db.runGarbageCollection() }
    private func close(_ db: BlazeDBClient) throws { try db.close() }
    private func value(_ db: BlazeDBClient, _ id: UUID) throws -> Int? { try db.fetch(id: id)?.storage["n"]?.intValue }
    private func softDeleteAndPurge(_ db: BlazeDBClient, _ ids: [UUID]) throws {
        for id in ids { try db.softDelete(id: id) }
        try db.purge()
    }
    private func transaction(
        _ db: BlazeDBClient, commit: Bool, delete: [UUID], update: [BlazeDataRecord], insert: [BlazeDataRecord]
    ) throws {
        try db.beginTransaction()
        for id in delete { try db.delete(id: id) }
        for record in update { try db.update(id: record.storage["id"]!.uuidValue!, with: record) }
        for record in insert { try db.insert(record) }
        if commit { try db.commitTransaction() } else { try db.rollbackTransaction() }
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
            try restart()
        }
    }

    func testUnsignedCatalogMayListADeletedRecord() throws {
        try makeDatabaseWithDeletedRecordInCatalog(signed: false)
        let db = try open()
        defer { try? db.close() }
        XCTAssertEqual(try numbers(db), [0, 1, 3, 4])
        XCTAssertTrue(try db.readAll().isComplete)
    }

    /// The first page of a large record is gone, but the others still hold data.
    func testVacuumStopsWhenOnlyPartOfARecordIsEmpty() throws {
        let db = try open()
        let id = try db.insert(BlazeDataRecord(["n": .int(1), "text": .string(String(repeating: "large ", count: 2_000))]))
        try db.persist()
        let pages = try XCTUnwrap(db.collection.indexMap[id])
        XCTAssertGreaterThan(pages.count, 1)
        try db.close()
        try patch(page: pages[0], with: Data(repeating: 0, count: 4096))
        let damaged = try open()
        defer { try? damaged.close() }
        XCTAssertThrowsError(try damaged.vacuum())
        XCTAssertNotNil(damaged.collection.indexMap[id])
    }

    /// When every listed record was deleted, nothing shows that the key is right.
    func testUnsignedCatalogOfDeletedRecordsNeedsTheRightPassword() throws {
        let db = try open()
        let ids = try db.insertMany([row(0), row(1)])
        try db.persist()
        let page = try XCTUnwrap(db.collection.indexMap[ids[0]]?.first)
        let key = db.encryptionKey, salt = db.kdfSalt
        try db.close()
        var layout = try StorageLayout.loadSecure(from: meta, signingKey: key, password: password, salt: salt)
        layout.indexMap[ids[1]] = nil
        try layout.save(to: meta)
        try patch(page: page, with: Data(repeating: 0, count: 4096))
        let before = try Data(contentsOf: meta)
        BlazeDBClient.clearCachedKey()
        BlazeDBClient.clearSessionKeys()
        XCTAssertThrowsError(try BlazeDBClient(name: "app", fileURL: url, password: "AnotherPassword-2026!"))
        XCTAssertEqual(try Data(contentsOf: meta), before, "the catalog was signed with the wrong key")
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
