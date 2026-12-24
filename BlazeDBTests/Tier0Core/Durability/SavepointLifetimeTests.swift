import Foundation
import XCTest
@testable import BlazeDBCore

/// A savepoint ends with its transaction, and so do its files.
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

    private func assertNoSavepoint(_ db: BlazeDBClient, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(
            try db.rollbackToSavepoint("s"), "the savepoint belongs to an earlier transaction", file: file, line: line
        ) { error in
            guard case BlazeDBError.transactionFailed(let message, _) = error else {
                return XCTFail("\(error)", file: file, line: line)
            }
            XCTAssertEqual(message, "Savepoint 's' not found", file: file, line: line)
        }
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
        // A file name has at most 255 bytes: this one fits the copy of the data, but not the ".meta" copy.
        let prefix = db.transactionBackupURL.lastPathComponent + "."
        let name = String(repeating: "s", count: 255 - prefix.utf8.count)
        try db.beginTransaction()
        XCTAssertThrowsError(try db.savepoint(name))
        XCTAssertTrue(try transactionFiles().contains(prefix + name), "the data was copied before the failure")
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

    /// Releasing a savepoint removes only the copy of the data, not the ".meta" copy.
    func testNoFileIsLeftOfAReleasedSavepoint() throws {
        let db = try open()
        defer { try? db.close() }
        try db.beginTransaction()
        try db.savepoint("s")
        try db.releaseSavepoint("s")
        try db.commitTransaction()
        XCTAssertEqual(try transactionFiles(), [])
    }

    /// A leftover backup file is enough for `savepoint()` to run.
    func testSavepointTakenOutsideATransactionEndsWithTheNextOne() throws {
        let db = try open()
        defer { try? db.close() }
        try Data([1]).write(to: db.transactionBackupURL)
        try db.savepoint("s")
        try db.beginTransaction()
        try db.commitTransaction()

        try db.beginTransaction()
        assertNoSavepoint(db)
        try db.commitTransaction()
        XCTAssertEqual(try transactionFiles(), [])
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
        assertNoSavepoint(db)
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
