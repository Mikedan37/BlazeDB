import Foundation
import XCTest
@testable import BlazeDBCore

/// A savepoint ends with its transaction, and so do its files. Its name cannot damage any other file.
final class SavepointLifetimeTests: XCTestCase {
    private let password = "SavepointLife-2026!"
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("savepoint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: tempDir)
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        super.tearDown()
    }

    private func open(_ name: String = "d") throws -> BlazeDBClient {
        try BlazeDBClient(name: name, fileURL: tempDir.appendingPathComponent("\(name).blazedb"), password: password)
    }

    private func insert(into db: BlazeDBClient) throws -> UUID {
        try db.insert(BlazeDataRecord(["value": .int(1)]))
    }

    private func ids(_ db: BlazeDBClient) throws -> Set<UUID> {
        Set(try db.fetchAll().compactMap { $0.storage["id"]?.uuidValue })
    }

    private func transactionFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: tempDir.path).filter { $0.contains("txn_in_progress") }
    }

    /// Leaves a file behind as a crash in a transaction with a savepoint would.
    private func plantFile(for db: BlazeDBClient) throws -> String {
        let name = db.transactionBackupURL.lastPathComponent + ".planted"
        try Data([1]).write(to: tempDir.appendingPathComponent(name))
        return name
    }

    /// The backup of the open transaction, its catalog and its state file.
    private func backupFiles(of db: BlazeDBClient) throws -> [Data] {
        let base = db.transactionBackupURL.deletingPathExtension()
        return try ["blazedb", "meta", "state"].map { try Data(contentsOf: base.appendingPathExtension($0)) }
    }

    /// Copying the data file still works in `body`, copying the catalog does not.
    private func withUnreadableCatalog(of db: BlazeDBClient, _ body: () throws -> Void) throws {
        let catalog = db.metaURL
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: catalog.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: catalog.path) }
        try XCTSkipIf((try? Data(contentsOf: catalog)) != nil, "file permissions do not apply to this user")
        try body()
    }

    private func assertFails(
        with expected: String, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void
    ) {
        XCTAssertThrowsError(try body(), expected, file: file, line: line) { error in
            guard case BlazeDBError.transactionFailed(let message, _) = error else {
                return XCTFail("\(error)", file: file, line: line)
            }
            XCTAssertEqual(message, expected, file: file, line: line)
        }
    }

    private func assertNoSavepoint(_ db: BlazeDBClient, file: StaticString = #filePath, line: UInt = #line) {
        assertFails(with: "Savepoint 's' not found", file: file, line: line) { try db.rollbackToSavepoint("s") }
    }

    // MARK: - A later transaction

    func testSavepointIsGoneAfterCommit() throws {
        try checkSavepointIsGone { try $0.commitTransaction() }
    }

    func testSavepointIsGoneAfterRollback() throws {
        try checkSavepointIsGone { try $0.rollbackTransaction() }
    }

    private func checkSavepointIsGone(after end: (BlazeDBClient) throws -> Void) throws {
        var db = try open()
        try db.beginTransaction()
        try db.savepoint("s")
        try end(db)
        let committed = try insert(into: db)
        try db.persist()

        try db.beginTransaction()
        assertNoSavepoint(db)
        try db.commitTransaction()
        XCTAssertEqual(try ids(db), [committed], "a record committed before the second transaction began")
        try db.close()
        db = try open()
        XCTAssertEqual(try ids(db), [committed])
        try db.close()
    }

    func testNameUsedAgainMeansTheNewSavepoint() throws {
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        try db.savepoint("s")
        try db.commitTransaction()
        let between = try insert(into: db)

        try db.beginTransaction()
        let before = try insert(into: db)
        try db.savepoint("s")
        _ = try insert(into: db)
        try db.rollbackToSavepoint("s")
        try db.commitTransaction()
        XCTAssertEqual(try ids(db), [between, before])
    }

    // MARK: - Names

    func testRollbackToASavepointWithASlashInItsName() throws {
        let db = try open()
        defer { try? db.close() }
        let first = try insert(into: db)
        try db.beginTransaction()
        try db.savepoint("order/1")
        _ = try insert(into: db)
        XCTAssertNoThrow(try db.rollbackToSavepoint("order/1"))
        XCTAssertNoThrow(try db.commitTransaction())
        XCTAssertEqual(try ids(db), [first], "a record committed before the transaction began")
    }

    func testSavepointLeavesTheBackupOfTheTransactionAlone() throws {
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        let backup = try backupFiles(of: db)
        _ = try insert(into: db)
        try db.savepoint("order/1")
        XCTAssertEqual(try backupFiles(of: db), backup)
        try db.releaseSavepoint("order/1")
        XCTAssertEqual(try backupFiles(of: db), backup)
    }

    func testEveryNameIsASavepointOfItsOwn() throws {
        let long = String(repeating: "n", count: 300)
        let names = ["", ".", "/", "order/1", "order/2", "../x", "s", "s.meta", "a", "A", long]
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        let backup = try backupFiles(of: db)
        var expected: [String: Set<UUID>] = [:]
        for name in names {
            _ = try insert(into: db)
            expected[name] = try ids(db)
            XCTAssertNoThrow(try db.savepoint(name), "savepoint '\(name)'")
        }
        // Rolling back releases the savepoints whose names sort after it.
        for name in names.sorted(by: >) {
            XCTAssertNoThrow(try db.rollbackToSavepoint(name), "roll back to '\(name)'")
            XCTAssertEqual(try ids(db), expected[name], "rolled back to '\(name)'")
        }
        XCTAssertEqual(try backupFiles(of: db), backup)
        XCTAssertNoThrow(try db.commitTransaction())
        XCTAssertEqual(try ids(db), expected[""], "the savepoint rolled back to last")
    }

    func testFailedSavepointKeepsTheOlderOneOfTheSameName() throws {
        let db = try open()
        defer { try? db.close() }
        let id = try insert(into: db)
        try db.beginTransaction()
        try db.savepoint("s")
        try db.update(id: id, with: BlazeDataRecord(["value": .int(2)]))
        try withUnreadableCatalog(of: db) { XCTAssertThrowsError(try db.savepoint("s")) }
        XCTAssertNoThrow(try db.rollbackToSavepoint("s"))
        XCTAssertEqual(try db.fetch(id: id)?.storage["value"]?.intValue, 1)
        try db.commitTransaction()
    }

    #if DEBUG
    func testCrashAfterASavepointRestoresTheDataFromBeforeTheTransaction() throws {
        for (file, name) in ["slash": "order/1", "empty": ""] {
            let db = try open(file)
            let first = try insert(into: db)
            try db.beginTransaction()
            _ = try insert(into: db)
            try db.savepoint(name)
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                var opened: BlazeDBClient?
                XCTAssertNoThrow(opened = try open(file), "after a crash with the savepoint '\(name)'")
                guard let reopened = opened else { return }
                XCTAssertEqual(try ids(reopened), [first])

                XCTAssertEqual(try transactionFiles().count, 2, "the crash left the files of the savepoint")
                try reopened.beginTransaction()
                XCTAssertNoThrow(try reopened.savepoint(name))
                _ = try insert(into: reopened)
                XCTAssertNoThrow(try reopened.rollbackToSavepoint(name))
                try reopened.commitTransaction()
                XCTAssertEqual(try ids(reopened), [first])
                XCTAssertEqual(try transactionFiles(), [])
                try reopened.close()
            }
        }
    }
    #endif

    // MARK: - Outside a transaction

    func testSavepointIsRefusedAfterABeginThatFailed() throws {
        let db = try open()
        defer { try? db.close() }
        let first = try insert(into: db)
        try withUnreadableCatalog(of: db) { XCTAssertThrowsError(try db.beginTransaction()) }
        assertFails(with: "Cannot create savepoint: not in a transaction") { try db.savepoint("s") }
        let second = try insert(into: db)
        try db.persist()

        try db.beginTransaction()
        assertNoSavepoint(db)
        try db.commitTransaction()
        XCTAssertEqual(try ids(db), [first, second], "the second record was stored before the transaction began")
    }

    func testLeftoverBackupFileIsNoTransaction() throws {
        let db = try open()
        defer { try? db.close() }
        try Data([1]).write(to: db.transactionBackupURL)
        assertFails(with: "Cannot create savepoint: not in a transaction") { try db.savepoint("s") }
        assertFails(with: "Cannot rollback to savepoint: not in a transaction") { try db.rollbackToSavepoint("s") }
        assertFails(with: "Cannot release savepoint: not in a transaction") { try db.releaseSavepoint("s") }

        try db.beginTransaction()
        assertNoSavepoint(db)
        try db.commitTransaction()
        XCTAssertEqual(try transactionFiles(), [])
    }

    func testReleaseSavepointWaitsForTheWriteLock() throws {
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        try db.savepoint("s")
        let started = DispatchSemaphore(value: 0), released = DispatchSemaphore(value: 0)
        db.writeLock.lock()
        DispatchQueue.global().async {
            started.signal()
            do { try db.releaseSavepoint("s") } catch { XCTFail("\(error)") }
            released.signal()
        }
        _ = started.wait(timeout: .now() + 10)
        let whileLocked = released.wait(timeout: .now() + 0.2)
        db.writeLock.unlock()
        XCTAssertEqual(whileLocked, .timedOut, "another thread holds the lock")
        if whileLocked == .timedOut {
            XCTAssertEqual(released.wait(timeout: .now() + 60), .success)
        }
        try db.commitTransaction()
    }

    // MARK: - Files

    func testNoFileIsLeftAfterCommit() throws {
        try checkNoFileIsLeft { try $0.commitTransaction() }
    }

    func testNoFileIsLeftAfterRollback() throws {
        try checkNoFileIsLeft { try $0.rollbackTransaction() }
    }

    private func checkNoFileIsLeft(after end: (BlazeDBClient) throws -> Void) throws {
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        for name in ["a", "b", "c"] { try db.savepoint(name) }
        try db.releaseSavepoint("a")
        try db.rollbackToSavepoint("b") // Drops "c".
        try end(db)
        XCTAssertEqual(try transactionFiles(), [])
    }

    func testSavepointOfAnotherDatabaseInTheFolderStays() throws {
        let db = try open(), other = try open("other")
        defer { try? db.close(); try? other.close() }
        for client in [db, other] {
            try client.beginTransaction()
            try client.savepoint("s")
            _ = try insert(into: client)
        }
        try db.commitTransaction()
        try other.rollbackToSavepoint("s")
        try other.commitTransaction()
        XCTAssertEqual(try ids(db).count, 1)
        XCTAssertEqual(try ids(other), [])
    }

    func testCommitCleansTheFolderOnlyAfterASavepoint() throws {
        try checkFolderIsCleanedOnlyAfterASavepoint { try $0.commitTransaction() }
    }

    func testRollbackCleansTheFolderOnlyAfterASavepoint() throws {
        try checkFolderIsCleanedOnlyAfterASavepoint { try $0.rollbackTransaction() }
    }

    private func checkFolderIsCleanedOnlyAfterASavepoint(after end: (BlazeDBClient) throws -> Void) throws {
        let db = try open()
        defer { try? db.close() }
        let planted = try plantFile(for: db)
        try db.beginTransaction()
        try end(db)
        XCTAssertEqual(try transactionFiles(), [planted], "no savepoint yet")

        try db.beginTransaction()
        try db.savepoint("s")
        try end(db)
        XCTAssertEqual(try transactionFiles(), [])

        _ = try plantFile(for: db)
        try db.beginTransaction()
        try end(db)
        XCTAssertEqual(try transactionFiles(), [planted], "the savepoint was in the transaction before")
    }

    func testNoFileIsLeftOfASavepointThatFailedHalfway() throws {
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        let before = try transactionFiles().count
        try withUnreadableCatalog(of: db) { XCTAssertThrowsError(try db.savepoint("s")) }
        XCTAssertGreaterThan(try transactionFiles().count, before, "the data was copied before the failure")
        try db.commitTransaction()
        XCTAssertEqual(try transactionFiles(), [])
    }

    func testNoFileIsLeftAfterASecondBeginThatThrows() throws {
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        try db.savepoint("s")
        XCTAssertThrowsError(try db.beginTransaction())
        try db.commitTransaction()
        XCTAssertEqual(try transactionFiles(), [])
    }

    func testNoFileIsLeftOfAReleasedSavepoint() throws {
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        let before = Set(try transactionFiles())
        try db.savepoint("s")
        XCTAssertNoThrow(try db.releaseSavepoint("unknown"))
        XCTAssertEqual(try transactionFiles().count, before.count + 2, "the files of s stay")
        try db.releaseSavepoint("s")
        XCTAssertEqual(Set(try transactionFiles()), before)
        assertNoSavepoint(db)
        try db.commitTransaction()
        XCTAssertEqual(try transactionFiles(), [])
    }

    func testCopiesDoNotPileUpInOneTransaction() throws {
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        let before = try transactionFiles().count
        try db.savepoint("a")
        for round in 0..<3 {
            for _ in 0..<2 {
                try db.savepoint("b")
                XCTAssertEqual(try transactionFiles().count, before + 4, "two for each of a and b, round \(round)")
            }
            try db.rollbackToSavepoint("a") // Drops "b".
            XCTAssertEqual(try transactionFiles().count, before + 2, "round \(round)")
        }
        try db.releaseSavepoint("a")
        XCTAssertEqual(try transactionFiles().count, before)
    }

    // MARK: - A commit or rollback that throws

    #if DEBUG
    /// The client refuses work after this, but the backup for the next open is still there.
    func testSavepointIsGoneAfterAFailedRollback() throws {
        defer { PageStore._setSynchronizeFailureForTests(false) }
        var db = try open()
        let first = try insert(into: db)
        try db.beginTransaction()
        try db.savepoint("s")
        _ = try insert(into: db)
        PageStore._setSynchronizeFailureForTests(true)
        XCTAssertThrowsError(try db.rollbackTransaction())
        PageStore._setSynchronizeFailureForTests(false)
        assertFails(with: "Cannot rollback to savepoint: not in a transaction") { try db.rollbackToSavepoint("s") }
        try db.close()
        db = try open()
        XCTAssertEqual(try ids(db), [first])
        XCTAssertEqual(try transactionFiles(), [])
        try db.close()
    }

    func testSavepointStaysAfterAFailedCommit() throws {
        defer { PageStore._setSynchronizeFailureForTests(false) }
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        let first = try insert(into: db)
        try db.savepoint("s")
        _ = try insert(into: db)
        PageStore._setSynchronizeFailureForTests(true)
        XCTAssertThrowsError(try db.commitTransaction())
        PageStore._setSynchronizeFailureForTests(false)
        try db.rollbackToSavepoint("s")
        try db.commitTransaction()
        XCTAssertEqual(try ids(db), [first])
    }

    func testNoFileIsLeftWhenOnlyTheSecondCommitSucceeds() throws {
        defer { PageStore._setSynchronizeFailureForTests(false) }
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        try db.savepoint("s")
        PageStore._setSynchronizeFailureForTests(true)
        XCTAssertThrowsError(try db.commitTransaction())
        PageStore._setSynchronizeFailureForTests(false)
        try db.commitTransaction()
        XCTAssertEqual(try transactionFiles(), [])
    }
    #endif
}
