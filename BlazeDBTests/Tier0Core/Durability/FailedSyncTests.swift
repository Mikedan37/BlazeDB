import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import BlazeDBCore

/// A write that was confirmed must survive, also when a sync fails before or after it.
///
/// When a sync fails, the system may drop what it could not write, and report success the next time. The tests
/// stand in for that: when they make a sync fail, they put back what the file held at the last good one.
final class FailedSyncTests: XCTestCase {
    private var tempDir: URL!
    private var file: URL { tempDir.appendingPathComponent("sync.blazedb") }
    private var log: URL { tempDir.appendingPathComponent("sync.wal") }
    private let key = SymmetricKey(size: .bits256)
    private let old = Data("old".utf8)
    private let new = Data("new".utf8)
    private let newer = Data("newer".utf8)

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("failed-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        PageStore.mainFileSyncForTests = nil
        PageStore._setReplayFailureForTests(entryIndex: nil)
        DurabilityManager._setSyncFailureForTests(false)
        WriteAheadLog.syncsToFailForTests = 0
        WriteAheadLog.cutFailsForTests = false
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - The data file

    func testConfirmedPageSurvivesAFailedCheckpointAndAClose() throws {
        for mode in [WALMode.legacy, .unified] {
            let store = try storeWithConfirmedPageWhoseCheckpointFailed(mode)
            store.close()
            XCTAssertEqual(try pageAfterReopen(mode), new, "\(mode)")
        }
    }

    func testConfirmedPageSurvivesAFailedCheckpointAndASecondOne() throws {
        for mode in [WALMode.legacy, .unified] {
            let store = try storeWithConfirmedPageWhoseCheckpointFailed(mode)
            try store.checkpoint()
            store.simulateCrashForTests()
            XCTAssertEqual(try pageAfterReopen(mode), new, "\(mode)")
        }
    }

    /// The sync of a later write is the first one after the failure. It must not count for the earlier page.
    func testConfirmedPageSurvivesAFailedCheckpointAndALaterWrite() throws {
        for mode in [WALMode.legacy, .unified] {
            let store = try storeWithConfirmedPageWhoseCheckpointFailed(mode)
            try store.writePage(index: 1, plaintext: newer)
            try store.checkpoint()
            store.close()
            XCTAssertEqual(try pageAfterReopen(mode), new, "\(mode)")
            XCTAssertEqual(try pageAfterReopen(mode, index: 1), newer, "\(mode)")
        }
    }

    /// One sync covers the whole file, so the failed sync of a write can drop an older page too.
    func testConfirmedPageSurvivesALaterWriteWhoseSyncFailed() throws {
        for mode in [WALMode.legacy, .unified] {
            let store = try storeWithSyncedPage(mode)
            let syncedFile = try Data(contentsOf: file)
            try store.writePageUnsynchronized(index: 0, plaintext: new)
            try store.synchronize()
            // The log has the write, so it is confirmed although the data file could not be synced.
            try failingDataFileSync(synced: syncedFile) { XCTAssertNoThrow(try store.writePage(index: 1, plaintext: newer), "\(mode)") }
            XCTAssertEqual(try store.readPage(index: 0), new, "\(mode)")
            XCTAssertEqual(try store.readPage(index: 1), newer, "\(mode)")
            store.close()
            XCTAssertEqual(try pageAfterReopen(mode), new, "\(mode)")
            XCTAssertEqual(try pageAfterReopen(mode, index: 1), newer, "\(mode)")
        }
    }

    func testConfirmedDeleteSurvivesAFailedCheckpoint() throws {
        for mode in [WALMode.legacy, .unified] {
            let store = try storeWithConfirmedPageWhoseCheckpointFailed(mode)
            try store.deletePage(index: 0)
            try store.checkpoint()
            store.close()
            XCTAssertNil(try pageAfterReopen(mode), "\(mode)")
        }
    }

    /// The dropped page must not be read before it is written again, or a read, change and write would build on it.
    func testReadsFindConfirmedPagesRightAfterAFailedSync() throws {
        for mode in [WALMode.legacy, .unified] {
            let store = try storeWithConfirmedPageWhoseCheckpointFailed(mode)
            defer { store.close() }
            XCTAssertEqual(try store.readPage(index: 0), new, "\(mode)")
            try store.writePageUnsynchronized(index: 1, plaintext: newer)
            try store.synchronize()
            XCTAssertEqual(try store.readPage(index: 0), new, "\(mode)")
        }
    }

    /// The log holds two versions of the page. Writing them again stops after the first one.
    func testAnOlderVersionDoesNotComeBackWhenThePagesCannotAllBeWrittenAgain() throws {
        let store = try storeWithSyncedPage(.unified)
        try store.writePage(index: 0, plaintext: new)
        try store.writePage(index: 0, plaintext: newer)
        let syncedFile = try Data(contentsOf: file)
        PageStore._setReplayFailureForTests(entryIndex: 1)
        try failingDataFileSync(synced: syncedFile) { XCTAssertThrowsError(try store.checkpoint()) }
        XCTAssertEqual(try store.readPage(index: 0), newer)
        PageStore._setReplayFailureForTests(entryIndex: nil)
        store.close()
        XCTAssertEqual(try pageAfterReopen(.unified), newer)
    }

    /// Without a log nothing can bring the page back, so no later sync may report success.
    func testWithoutALogAFailedSyncStaysFailed() throws {
        let store = try PageStore(fileURL: file, key: key, enableWAL: false)
        defer { store.close() }
        try store.writePageUnsynchronized(index: 0, plaintext: new)
        try failingDataFileSync(synced: Data()) { XCTAssertThrowsError(try store.synchronize()) }
        XCTAssertThrowsError(try store.synchronize())
        XCTAssertThrowsError(try store.checkpoint())
    }

    // MARK: - The log

    /// `synchronize()` fails, is called again, and confirms the page. Then the process dies.
    func testPageConfirmedByASecondSynchronizeSurvivesACrash() throws {
        for mode in [WALMode.legacy, .unified] {
            let store = try storeWithSyncedPage(mode)
            let syncedLog = try Data(contentsOf: log)
            try store.writePageUnsynchronized(index: 0, plaintext: new)
            try failNextLogSync(mode) { try store.synchronize() }
            try dropUnsynced(from: log, synced: syncedLog)

            try store.synchronize()
            store.simulateCrashForTests()
            XCTAssertEqual(try pageAfterReopen(mode), new, "\(mode)")
        }
    }

    /// The same with one more page written between the two calls.
    func testPagesOfBothTriesSurviveACrash() throws {
        for mode in [WALMode.legacy, .unified] {
            let store = try storeWithSyncedPage(mode)
            let syncedLog = try Data(contentsOf: log)
            try store.writePageUnsynchronized(index: 0, plaintext: new)
            try failNextLogSync(mode) { try store.synchronize() }
            try dropUnsynced(from: log, synced: syncedLog)

            try store.writePageUnsynchronized(index: 1, plaintext: newer)
            try store.synchronize()
            store.simulateCrashForTests()
            XCTAssertEqual(try pageAfterReopen(mode), new, "\(mode)")
            XCTAssertEqual(try pageAfterReopen(mode, index: 1), newer, "\(mode)")
        }
    }

    /// A write that threw leaves nothing in the log that a later, confirmed write would be lost behind.
    func testPageConfirmedAfterAWriteThatThrewSurvivesACrash() throws {
        for mode in [WALMode.legacy, .unified] {
            let store = try storeWithSyncedPage(mode)
            let syncedLog = try Data(contentsOf: log)
            try failNextLogSync(mode) { try store.writePage(index: 1, plaintext: self.old) }
            try dropUnsynced(from: log, synced: syncedLog)

            try store.writePageUnsynchronized(index: 0, plaintext: new)
            try store.synchronize()
            store.simulateCrashForTests()
            XCTAssertEqual(try pageAfterReopen(mode), new, "\(mode)")
        }
    }

    /// Another transaction is rolled back while a page waits, and the log cannot be synced at that moment.
    func testARollbackDoesNotTakeWaitingPagesOffTheLog() throws {
        let store = try storeWithSyncedPage(.unified)
        let syncedFile = try Data(contentsOf: file)
        let transaction = BlazeTransaction(store: store)
        try transaction.write(pageID: 5, data: newer)
        try store.writePageUnsynchronized(index: 0, plaintext: new)
        DurabilityManager._setSyncFailureForTests(true)
        try transaction.rollback()
        DurabilityManager._setSyncFailureForTests(false)
        try store.synchronize()
        store.simulateCrashForTests()
        // The data file was not synced since then.
        try dropUnsynced(from: file, synced: syncedFile)
        XCTAssertEqual(try pageAfterReopen(.unified), new)
    }

    /// If not even the end of the log can be cut off, nothing may be confirmed behind it.
    func testNothingIsConfirmedBehindAFailedWriteThatStaysInTheLog() throws {
        let store = try storeWithSyncedPage(.legacy)
        try store.writePageUnsynchronized(index: 0, plaintext: new)
        WriteAheadLog.cutFailsForTests = true
        try failNextLogSync(.legacy) { try store.synchronize() }
        XCTAssertThrowsError(try store.synchronize())
        XCTAssertThrowsError(try store.writePage(index: 1, plaintext: newer))
        XCTAssertThrowsError(try store.checkpoint())

        WriteAheadLog.cutFailsForTests = false
        try store.synchronize()
        store.simulateCrashForTests()
        XCTAssertEqual(try pageAfterReopen(.legacy), new)
    }

    // MARK: - The client, in its default mode

    /// One write fails, the next ones are confirmed, and the process dies.
    func testRecordsConfirmedAfterAFailedInsertSurviveACrash() throws {
        let db = try openClient()
        let first = try db.insert(BlazeDataRecord(["value": .int(1)]))
        let syncedLog = try Data(contentsOf: clientLog)
        WriteAheadLog.syncsToFailForTests = 1
        XCTAssertThrowsError(try db.insert(BlazeDataRecord(["value": .int(2)])))
        try dropUnsynced(from: clientLog, synced: syncedLog)
        let third = try db.insert(BlazeDataRecord(["value": .int(3)]))
        XCTAssertEqual(try valuesAfterACrash(of: db), [first: 1, third: 3])
    }

    /// A write in a transaction fails, is repeated, and the transaction is committed.
    func testATransactionWithARepeatedWriteSurvivesACrash() throws {
        let db = try openClient()
        try db.beginTransaction()
        let first = try db.insert(BlazeDataRecord(["value": .int(1)]))
        let syncedLog = try Data(contentsOf: clientLog)
        WriteAheadLog.syncsToFailForTests = 1
        XCTAssertThrowsError(try db.insert(BlazeDataRecord(["value": .int(2)])))
        try dropUnsynced(from: clientLog, synced: syncedLog)
        let second = try db.insert(BlazeDataRecord(["value": .int(2)]))
        try db.commitTransaction()
        XCTAssertEqual(try valuesAfterACrash(of: db), [first: 1, second: 2])
    }

    /// A record of more than one page. The update used to fail after the log had it, and the next insert then got
    /// its pages: the record could not be read any more, and after a crash the database did not open.
    func testALargeUpdateSurvivesAFailedSyncOfTheDataFile() throws {
        let db = try openClient()
        let id = try db.insert(BlazeDataRecord(["value": .int(1)]))
        try db.persist()
        let syncedFile = try Data(contentsOf: clientFile)
        let large = BlazeDataRecord(["value": .int(2), "text": .string(String(repeating: "x", count: 6_000))])
        try failingDataFileSync(synced: syncedFile) { XCTAssertNoThrow(try db.update(id: id, with: large)) }
        let next = try db.insert(BlazeDataRecord(["value": .int(3)]))
        XCTAssertEqual(try db.fetch(id: id)?.storage["value"]?.intValue, 2)
        XCTAssertEqual(try db.fetch(id: id)?.storage["text"]?.stringValue?.count, 6_000)
        XCTAssertEqual(try valuesAfterACrash(of: db), [id: 2, next: 3])
    }

    /// The client reads, changes and writes a record right after a failed sync.
    func testTheClientReadsConfirmedRecordsRightAfterAFailedSync() throws {
        let db = try openClient()
        let id = try db.insert(BlazeDataRecord(["value": .int(1)]))
        let other = try db.insert(BlazeDataRecord(["value": .int(10)]))
        try db.persist()
        let syncedFile = try Data(contentsOf: clientFile)
        try db.update(id: id, with: BlazeDataRecord(["value": .int(2)]))
        try failingDataFileSync(synced: syncedFile) { XCTAssertNoThrow(try db.delete(id: other)) }
        XCTAssertEqual(try db.fetch(id: id)?.storage["value"]?.intValue, 2)
        XCTAssertNil(try db.fetch(id: other))
        XCTAssertEqual(try valuesAfterACrash(of: db), [id: 2])
    }

    /// The rollback has to delete the record from the log too, or a crash brings it back.
    func testARolledBackRecordStaysAwayAfterAFailedSync() throws {
        let db = try openClient()
        try db.beginTransaction()
        _ = try db.insert(BlazeDataRecord(["value": .int(1)]))
        WriteAheadLog.syncsToFailForTests = 1
        try db.rollbackTransaction()
        XCTAssertEqual(WriteAheadLog.syncsToFailForTests, 0, "the log was not synced")
        XCTAssertEqual(try valuesAfterACrash(of: db), [:])
    }

    /// If the record cannot be deleted at all, the rollback says so, and the next open finishes it.
    func testARollbackThatCannotDeleteItsRecordsFailsAndIsFinishedByTheNextOpen() throws {
        let db = try openClient()
        let kept = try db.insert(BlazeDataRecord(["value": .int(1)]))
        try db.beginTransaction()
        _ = try db.insert(BlazeDataRecord(["value": .int(2)]))
        WriteAheadLog.syncsToFailForTests = .max
        XCTAssertThrowsError(try db.rollbackTransaction())
        WriteAheadLog.syncsToFailForTests = 0
        XCTAssertThrowsError(try db.insert(BlazeDataRecord(["value": .int(3)])))
        try db.close()
        let reopened = try openClient()
        defer { try? reopened.close() }
        XCTAssertEqual(try reopened.fetchAll().compactMap { $0.storage["id"]?.uuidValue }, [kept])
    }

    /// An update, a delete and a batch that fail one after the other leave the confirmed records alone.
    func testConfirmedRecordsSurviveFailedWritesOfEveryKind() throws {
        let db = try openClient()
        var expected: [UUID: Int] = [:]
        for i in 0..<5 { expected[try db.insert(BlazeDataRecord(["value": .int(i)]))] = i }
        let ids = Array(expected.keys)
        let writes: [() throws -> Void] = [
            { try db.update(id: ids[0], with: BlazeDataRecord(["value": .int(100)])) },
            { try db.delete(id: ids[1]) },
            { _ = try db.insertMany((0..<3).map { BlazeDataRecord(["value": .int(200 + $0)]) }) },
            { _ = try db.deleteMany(ids: [ids[2], ids[3]]) },
        ]
        for (n, write) in writes.enumerated() {
            let syncedLog = try Data(contentsOf: clientLog)
            WriteAheadLog.syncsToFailForTests = 1
            XCTAssertThrowsError(try write(), "write \(n)")
            WriteAheadLog.syncsToFailForTests = 0
            try dropUnsynced(from: clientLog, synced: syncedLog)
            expected[try db.insert(BlazeDataRecord(["value": .int(10 + n)]))] = 10 + n
        }
        XCTAssertEqual(try valuesAfterACrash(of: db), expected)
    }

    // MARK: - Helpers

    private var clientFile: URL { tempDir.appendingPathComponent("client/app.blazedb") }
    private var clientLog: URL { tempDir.appendingPathComponent("client/app.wal") }

    private func openClient(_ url: URL? = nil) throws -> BlazeDBClient {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        let url = url ?? clientFile
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try BlazeDBClient(name: "app", fileURL: url, password: "Failed-Sync-Test-2026!")
    }

    /// Opens a copy of the files as they are now, which is what a killed process leaves behind.
    private func valuesAfterACrash(of db: BlazeDBClient) throws -> [UUID: Int] {
        let copy = tempDir.appendingPathComponent("killed")
        try FileManager.default.copyItem(at: clientFile.deletingLastPathComponent(), to: copy)
        let reopened = try openClient(copy.appendingPathComponent("app.blazedb"))
        defer { try? reopened.close(); try? db.close() }
        var values: [UUID: Int] = [:]
        for record in try reopened.fetchAll() {
            if let id = record.storage["id"]?.uuidValue { values[id] = record.storage["value"]?.intValue }
        }
        return values
    }

    /// Page 0 is "old", synced and checkpointed.
    private func storeWithSyncedPage(_ mode: WALMode) throws -> PageStore {
        for url in [file, log] { try? FileManager.default.removeItem(at: url) }
        let store = try PageStore(fileURL: file, key: key, walMode: mode)
        try store.writePage(index: 0, plaintext: old)
        try store.checkpoint()
        return store
    }

    /// Page 0 is "new" and confirmed, but the data file lost it when the checkpoint failed to sync.
    private func storeWithConfirmedPageWhoseCheckpointFailed(_ mode: WALMode) throws -> PageStore {
        let store = try storeWithSyncedPage(mode)
        let syncedFile = try Data(contentsOf: file)
        try store.writePageUnsynchronized(index: 0, plaintext: new)
        try store.synchronize()
        try failingDataFileSync(synced: syncedFile) { XCTAssertThrowsError(try store.checkpoint(), "\(mode)") }
        return store
    }

    /// Every sync of the data file fails while `body` runs, and drops what was written since `synced`.
    private func failingDataFileSync(synced: Data, _ body: () throws -> Void) throws {
        struct Failed: Error {}
        var failures = 0
        PageStore.mainFileSyncForTests = { [unowned self] url in
            try dropUnsynced(from: url, synced: synced)
            failures += 1
            throw Failed()
        }
        defer { PageStore.mainFileSyncForTests = nil }
        try body()
        XCTAssertGreaterThan(failures, 0, "the data file was not synced")
    }

    private func failNextLogSync(_ mode: WALMode, _ write: () throws -> Void) throws {
        if mode == .legacy { WriteAheadLog.syncsToFailForTests = 1 } else { DurabilityManager._setSyncFailureForTests(true) }
        XCTAssertThrowsError(try write(), "\(mode)")
        DurabilityManager._setSyncFailureForTests(false)
        XCTAssertEqual(WriteAheadLog.syncsToFailForTests, 0, "the log was not synced")
    }

    /// The length of a file can reach the disk without its content, which then reads as zeros.
    private func dropUnsynced(from url: URL, synced: Data) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let length = Int(try handle.seekToEnd())
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: synced.prefix(length) + Data(count: max(0, length - synced.count)))
    }

    private func pageAfterReopen(_ mode: WALMode, index: Int = 0) throws -> Data? {
        let store = try PageStore(fileURL: file, key: key, walMode: mode)
        defer { store.close() }
        return try store.readPage(index: index)
    }
}
