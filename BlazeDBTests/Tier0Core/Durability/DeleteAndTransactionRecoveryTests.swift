import Foundation
import XCTest
@testable import BlazeDBCore

/// Deleted data stays deleted, and an interrupted transaction leaves the data from before it.
final class DeleteAndTransactionRecoveryTests: XCTestCase {
    private let password = "DeleteTxnRecovery-2026!"
    private var tempDir: URL!
    private var url: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("delete-txn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        url = tempDir.appendingPathComponent("d.blazedb")
    }

    override func tearDown() {
        FileSwapLock.timeout = 5
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: tempDir)
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        super.tearDown()
    }

    private func open() throws -> BlazeDBClient {
        try BlazeDBClient(name: "DeleteTxn", fileURL: url, password: password)
    }

    private func record(_ value: Int, size: Int = 0) -> BlazeDataRecord {
        BlazeDataRecord(["value": .int(value), "text": .string(String(repeating: "t", count: size))])
    }

    func testCheckpointDoesNotRestoreADeletedPage() throws {
        let db = try open()
        defer { try? db.close() }
        let ids = try (0..<5).map { try db.insert(record($0, size: $0 == 2 ? 9_000 : 10)) }
        let pages = try XCTUnwrap(db.collection.indexMap[ids[2]])
        XCTAssertGreaterThan(pages.count, 1)
        try db.delete(id: ids[2])
        try db.persist()
        try db.collection.store.checkpoint()
        let bytes = try Data(contentsOf: url)
        for page in pages {
            XCTAssertTrue(bytes[page * 4096..<(page + 1) * 4096].allSatisfy { $0 == 0 }, "deleted page \(page) came back")
        }
        XCTAssertEqual(try db.fetchAll().count, 4)
    }

    /// #615: the second open took the running transaction for an interrupted one and undid it.
    func testSecondOpenDuringATransactionFailsAndChangesNothing() throws {
        let db = try open()
        let old = try db.insert(record(1))
        try db.beginTransaction()
        let inside = try db.insert(record(2, size: 9_000))
        XCTAssertThrowsError(try open()) { error in
            guard case BlazeDBError.concurrentProcessAccessNotSupported = error else { return XCTFail("\(error)") }
        }
        try db.commitTransaction()
        try db.close()
        let reopened = try open()
        defer { try? reopened.close() }
        XCTAssertEqual(Set(try reopened.fetchAll().compactMap { $0.storage["id"]?.uuidValue }), [old, inside])
    }

    #if DEBUG
    func testSecondOpenDuringVacuumFailsAndChangesNothing() throws {
        let db = try open()
        let ids = Set(try (0..<20).map { try db.insert(record($0)) })
        var opened: Error?
        FileSwapLock.timeout = 0.05
        db.vacuumSwapHookForTests = { do { try self.open().close() } catch { opened = error } }
        try db.vacuum()
        guard case BlazeDBError.concurrentProcessAccessNotSupported? = opened else { return XCTFail("\(String(describing: opened))") }
        XCTAssertEqual(Set(try db.fetchAll().compactMap { $0.storage["id"]?.uuidValue }), ids)
        try db.close()
        let reopened = try open()
        defer { try? reopened.close() }
        XCTAssertEqual(try reopened.fetchAll().count, ids.count)
    }

    private func ids(_ db: BlazeDBClient) throws -> Set<UUID> {
        Set(try db.fetchAll().compactMap { $0.storage["id"]?.uuidValue })
    }

    /// Everything that replaces the files waits for its turn, and leaves the database usable if it has to give up.
    func testReplacingFilesWaitsForItsTurn() throws {
        let db = try open()
        let first = try db.insert(record(1, size: 9_000))
        let backup = tempDir.appendingPathComponent("elsewhere/b.blazedb")
        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try db.backup(to: backup) as BackupStats
        let second = try db.insert(record(2))

        FileSwapLock.timeout = 0.05
        let busy = try FileSwapLock(for: url, operation: "test")
        XCTAssertThrowsError(try db.vacuum())
        XCTAssertThrowsError(try db.restore(from: backup) as Void)
        XCTAssertThrowsError(try open())
        XCTAssertThrowsError(try BlazeDBManager.shared.mountDatabase(named: "busy", fileURL: url, password: password))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).filter { $0.contains("vacuum") }, [])
        // Another database in the same folder is not affected.
        try BlazeDBClient(name: "other", fileURL: tempDir.appendingPathComponent("other.blazedb"), password: password).close()
        XCTAssertEqual(try ids(db), [first, second])
        let third = try db.insert(record(3))
        busy.release()

        try db.vacuum()
        XCTAssertEqual(try ids(db), [first, second, third])
        try db.close()
        let reopened = try open()
        XCTAssertEqual(try ids(reopened), [first, second, third])
        try reopened.restore(from: backup) as Void
        XCTAssertEqual(try ids(reopened), [first])
        try reopened.close()
    }

    /// Two processes that start after a crash both want to restore the backup.
    func testConcurrentOpensAfterACrashRestoreOnce() throws {
        for round in 0..<10 {
            url = tempDir.appendingPathComponent("r\(round).blazedb")
            let db = try open()
            let before = Set(try (0..<6).map { try db.insert(record($0, size: 9_000)) })
            try db.beginTransaction()
            for id in before { try db.delete(id: id) }
            try db.collection.store.synchronize()
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                let lock = NSLock()
                nonisolated(unsafe) var opened: [BlazeDBClient] = []
                nonisolated(unsafe) var problems: [String] = []
                let (url, password) = (self.url!, self.password)
                DispatchQueue.concurrentPerform(iterations: 6) { _ in
                    do {
                        let client = try BlazeDBClient(name: "DeleteTxn", fileURL: url, password: password)
                        lock.withLock { opened.append(client) }
                    } catch BlazeDBError.concurrentProcessAccessNotSupported {
                    } catch {
                        lock.withLock { problems.append("\(error)") }
                    }
                }
                XCTAssertEqual(problems, [])
                XCTAssertEqual(opened.count, 1)
                XCTAssertEqual(try opened.first.map(ids), before)
                try opened.forEach { try $0.close() }
            }
        }
    }

    /// The data file of the savepoint cannot be put in place. Nothing may be taken for committed after that.
    func testFailedRollbackToSavepointKeepsTheBackup() throws {
        var db = try open()
        let first = try db.insert(record(1))
        try db.beginTransaction()
        try db.savepoint("s")
        _ = try db.insert(record(2))
        let prefix = db.transactionBackupURL.lastPathComponent + "."
        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        let catalog = try XCTUnwrap(files.first { $0.hasPrefix(prefix) && $0.hasSuffix(".meta") })
        let savepoint = tempDir.appendingPathComponent(catalog)
        try FileManager.default.removeItem(at: savepoint)
        try FileManager.default.createDirectory(at: savepoint, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: savepoint.appendingPathComponent("x"))
        XCTAssertThrowsError(try db.rollbackToSavepoint("s"))
        XCTAssertThrowsError(try db.commitTransaction())
        XCTAssertThrowsError(try db.rollbackTransaction())
        XCTAssertThrowsError(try db.insert(record(3)))
        try? db.close()
        db = try open()
        XCTAssertEqual(try ids(db), [first])
        try db.close()
    }

    /// Renaming the catalog fails, and so does putting the data file back.
    func testVacuumThatCannotGoBackLeavesItsBackupToTheNextOpen() throws {
        var db = try open()
        let first = try db.insert(record(1, size: 9_000))
        setenv("BLAZEDB_SIMULATE_VACUUM_BACKUP_FAILURE", "twice", 1)
        XCTAssertThrowsError(try db.vacuum())
        unsetenv("BLAZEDB_SIMULATE_VACUUM_BACKUP_FAILURE")
        XCTAssertThrowsError(try db.vacuum())
        try? db.close()
        db = try open()
        XCTAssertEqual(try ids(db), [first])
        try db.close()
    }

    /// A database from before there was a salt file, killed while vacuum() had moved both files away.
    func testVacuumCrashDoesNotGiveAnOldDatabaseANewSalt() throws {
        let key = try KeyManager.getKey(from: password, salt: KeyManager.legacyPasswordSalt)
        let metaURL = url.deletingPathExtension().appendingPathExtension("meta")
        let old = try DynamicCollection(
            store: PageStore(fileURL: url, key: key), metaURL: metaURL, project: "Default",
            encryptionKey: key, password: password, kdfSalt: KeyManager.legacyPasswordSalt
        )
        let first = try old.insert(record(1))
        try old.persist()
        try old.close()
        let fm = FileManager.default, base = url.deletingPathExtension()
        XCTAssertFalse(fm.fileExists(atPath: base.appendingPathExtension("salt").path))
        try fm.moveItem(at: url, to: base.appendingPathExtension("vacuum_backup.blazedb"))
        try fm.moveItem(at: metaURL, to: base.appendingPathExtension("vacuum_backup.meta"))
        try Data().write(to: base.appendingPathExtension("vacuum_in_progress"))
        try? fm.removeItem(at: base.appendingPathExtension("wal"))

        let db = try open()
        XCTAssertEqual(try ids(db), [first])
        try db.close()
    }

    func testManagerRestoresAnInterruptedTransaction() throws {
        let db = try open()
        let first = try db.insert(record(1))
        try db.beginTransaction()
        try db.delete(id: first)
        try db.collection.store.synchronize()
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            let mounted = try BlazeDBManager.shared.mountDatabase(named: "crashed", fileURL: url, password: password)
            defer { BlazeDBManager.shared.unmountAllDatabases() }
            XCTAssertNotNil(try mounted.fetch(id: first))
            try mounted.close()
        }
    }

    func testFirstOpensAtOnceAgreeOnTheSalt() throws {
        for round in 0..<20 {
            url = tempDir.appendingPathComponent("s\(round).blazedb")
            let (url, password) = (self.url!, self.password)
            DispatchQueue.concurrentPerform(iterations: 6) { _ in
                try? BlazeDBClient(name: "DeleteTxn", fileURL: url, password: password).close()
            }
            BlazeDBClient.clearCachedKey()
            try open().close()
        }
    }

    func testFinishedRollbackAndRestoreSurviveALeftoverBackup() throws {
        defer { unsetenv("BLAZEDB_SIMULATE_TXN_CLEANUP_FAILURE") }
        var db = try open()
        let first = try db.insert(record(1))
        let backup = tempDir.appendingPathComponent("elsewhere/b.blazedb")
        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try db.backup(to: backup) as BackupStats

        setenv("BLAZEDB_SIMULATE_TXN_CLEANUP_FAILURE", "1", 1)
        try db.beginTransaction()
        _ = try db.insert(record(2))
        try db.rollbackTransaction()
        let later = try db.insert(record(3))
        try db.close()
        db = try open()
        XCTAssertEqual(try ids(db), [first, later])

        try db.restore(from: backup) as Void
        let last = try db.insert(record(4))
        try db.close()
        db = try open()
        XCTAssertEqual(try ids(db), [first, last])
        try db.close()
    }

    /// #277: the commit is durable and reported, but its backup could not be removed.
    func testCommittedTransactionSurvivesALeftoverBackup() throws {
        defer { unsetenv("BLAZEDB_SIMULATE_TXN_CLEANUP_FAILURE") }
        var db = try open()
        let old = try db.insert(record(1))
        try db.beginTransaction()
        let inside = try db.insert(record(2, size: 9_000))
        try db.delete(id: old)
        setenv("BLAZEDB_SIMULATE_TXN_CLEANUP_FAILURE", "1", 1)
        try db.commitTransaction()
        let after = try db.insert(record(3))
        unsetenv("BLAZEDB_SIMULATE_TXN_CLEANUP_FAILURE")
        try db.beginTransaction()
        try db.rollbackTransaction()
        setenv("BLAZEDB_SIMULATE_TXN_CLEANUP_FAILURE", "1", 1)
        try db.beginTransaction()
        let last = try db.insert(record(4))
        try db.commitTransaction()
        unsetenv("BLAZEDB_SIMULATE_TXN_CLEANUP_FAILURE")
        try db.close()

        for _ in 0..<2 {
            db = try open()
            XCTAssertEqual(Set(try db.fetchAll().compactMap { $0.storage["id"]?.uuidValue }), [inside, after, last])
            try db.close()
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).filter { $0.contains("txn_in_progress") }, [])
    }

    /// The process dies inside a transaction that deleted, replaced and added records.
    func testCrashInsideTransactionRestoresEveryRecordFromBeforeIt() throws {
        let db = try open()
        var before: [UUID: Int] = [:]
        for i in 0..<12 { before[try db.insert(record(i, size: i % 3 == 0 ? 9_000 : 20))] = i }
        let ids = before.keys.sorted { before[$0]! < before[$1]! }

        try db.beginTransaction()
        for id in ids.prefix(6) { try db.delete(id: id) }
        _ = try db.insertMany((100..<108).map { record($0, size: 5_000) })
        try db.update(id: ids[8], with: record(999, size: 12_000))
        try db.collection.store.synchronize()
        db.collection.store.simulateCrashForTests()

        try withExtendedLifetime(db) {
            let reopened = try open()
            defer { try? reopened.close() }
            XCTAssertEqual(try reopened.fetchAll().count, 12)
            for (id, value) in before {
                XCTAssertEqual(try reopened.fetch(id: id)?.storage["value"]?.intValue, value, "record \(value)")
            }
        }
    }

    /// The process dies while the backup is still being copied, before the state file exists.
    func testHalfWrittenBackupIsNotRestored() throws {
        let db = try open()
        let ids = try (0..<10).map { try db.insert(record($0)) }
        try db.persist()
        try db.collection.store.checkpoint()
        let backup = db.transactionBackupURL
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            try Data(contentsOf: url).prefix(4096).write(to: backup)
            let reopened = try open()
            defer { try? reopened.close() }
            XCTAssertEqual(try reopened.fetchAll().count, 10)
            XCTAssertNotNil(try reopened.fetch(id: ids[9]))
            XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        }
    }
    #endif
}
