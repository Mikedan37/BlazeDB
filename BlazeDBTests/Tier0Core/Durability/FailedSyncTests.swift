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
        PageStore.mainFileWriteForTests = nil
        PageStore._setReplayFailureForTests(entryIndex: nil)
        DurabilityManager._setSyncFailureForTests(false)
        DurabilityManager.cutFailsForTests = false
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

    /// The log holds two versions of the page, the data file lost both, and writing them again fails too.
    func testAnOlderVersionDoesNotComeBackWhenThePagesCannotAllBeWrittenAgain() throws {
        let store = try storeWithSyncedPage(.unified)
        try store.writePage(index: 0, plaintext: new)
        try store.writePage(index: 0, plaintext: newer)
        let syncedFile = try Data(contentsOf: file)
        try store.writePageUnsynchronized(index: 1, plaintext: old)
        try store.synchronize()
        try failingDataFileSync(synced: syncedFile) { XCTAssertThrowsError(try store.checkpoint()) }
        PageStore.mainFileWriteForTests = { throw Injected() }
        XCTAssertThrowsError(try store.checkpoint())
        XCTAssertEqual(try store.readPage(index: 0), newer)
        PageStore.mainFileWriteForTests = nil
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

    // MARK: - Writes to the data file that fail

    /// The log holds the rolled back value and, after it, the restored one. Copying them to the data file stops
    /// between the two, in a checkpoint or after a failed sync. The next change of the record builds on what is read.
    func testARolledBackValueStaysAwayWhenTheDataFileCannotBeWritten() throws {
        for failure in ["checkpoint", "checkpoint after a failed sync"] {
            let db = try freshClient()
            let id = try db.insert(BlazeDataRecord(["value": .int(1)]))
            let other = try db.insert(BlazeDataRecord(["value": .int(5)]))
            try db.persist()
            let syncedFile = try Data(contentsOf: clientFile)
            try db.beginTransaction()
            try db.update(id: id, with: BlazeDataRecord(["value": .int(2)]))
            try db.rollbackTransaction()
            if failure != "checkpoint" { try failingDataFileSync(synced: syncedFile) { try db.delete(id: other) } }
            var writes = 0
            PageStore.mainFileWriteForTests = { writes += 1; if writes == 2 { throw Injected() } }
            XCTAssertThrowsError(try db.persist(), failure)
            PageStore.mainFileWriteForTests = nil
            XCTAssertEqual(writes, 2, "\(failure): the checkpoint did not stop half way")
            XCTAssertEqual(try db.fetch(id: id)?.storage["value"]?.intValue, 1, failure)
            try db.updateFields(id: id, fields: ["note": .string("n")])
            XCTAssertEqual(try valuesAfterACrash(of: db)[id], 1, failure)
        }
    }

    /// The log has the delete, so it counts. It used to throw, show an older version of the record, and take the
    /// record away at the next open.
    func testADeleteCountsWhenTheDataFileCannotBeWritten() throws {
        for (name, size, isCheckpointed, isUpdated) in [
            ("only in the log", 10, false, false), ("checkpointed", 10, true, false),
            ("checkpointed, then updated", 10, true, true), ("several pages", 9_000, true, false),
        ] {
            let db = try freshClient()
            func record(_ value: Int) -> BlazeDataRecord {
                BlazeDataRecord(["value": .int(value), "text": .string(String(repeating: "x", count: size))])
            }
            let id = try db.insert(record(1)), other = try db.insert(record(4))
            if isCheckpointed { try db.persist() }
            if isUpdated { try db.update(id: id, with: record(2)) }
            var failures = 0
            PageStore.mainFileWriteForTests = { failures += 1; throw Injected() }
            XCTAssertNoThrow(try db.delete(id: id), name)
            PageStore.mainFileWriteForTests = nil
            XCTAssertGreaterThan(failures, 0, "\(name): nothing was written")
            XCTAssertNil(try db.fetch(id: id), name)
            var again = record(7); again.storage["id"] = .uuid(id)
            let next = try db.insert(record(8))
            XCTAssertEqual(try db.fetch(id: other)?.storage["value"]?.intValue, 4, name)
            XCTAssertEqual(try db.insert(again), id, name)
            XCTAssertEqual(try valuesAfterACrash(of: db), [other: 4, id: 7, next: 8], name)
        }
    }

    /// The sync drops the pages of the record, and they cannot be written again. It is still confirmed.
    func testALargeRecordCanBeReadWhileTheDataFileCannotBeWritten() throws {
        let db = try freshClient()
        let id = try db.insert(BlazeDataRecord(["value": .int(1)]))
        try db.persist()
        let syncedFile = try Data(contentsOf: clientFile)
        let text = String(repeating: "x", count: 9_000)
        PageStore.mainFileSyncForTests = { [unowned self] url in
            try dropUnsynced(from: url, synced: syncedFile)
            PageStore.mainFileWriteForTests = { throw Injected() }
            throw Injected()
        }
        try db.update(id: id, with: BlazeDataRecord(["value": .int(2), "text": .string(text)]))
        XCTAssertNotNil(PageStore.mainFileWriteForTests, "the data file was not synced")
        PageStore.mainFileSyncForTests = nil
        XCTAssertEqual(try db.fetch(id: id)?.storage["text"]?.stringValue, text)
        XCTAssertThrowsError(try db.persist())
        XCTAssertEqual(try db.fetch(id: id)?.storage["text"]?.stringValue, text)
        let small = try db.insert(BlazeDataRecord(["value": .int(3)]))
        PageStore.mainFileWriteForTests = nil
        XCTAssertEqual(try valuesAfterACrash(of: db), [id: 2, small: 3])
    }

    /// While the data file cannot be synced, the work per change must not grow with the length of the log.
    func testALastingFailureOfTheDataFileDoesNotMakeEveryChangeSlower() throws {
        let db = try freshClient()
        let ids = try db.insertMany((0..<200).map { BlazeDataRecord(["value": .int($0)]) })
        try db.persist()
        var pages = 0
        PageStore.mainFileSyncForTests = { _ in throw Injected() }
        PageStore.mainFileWriteForTests = { pages += 1 }

        try db.beginTransaction()
        _ = try db.insert(BlazeDataRecord(["value": .int(-1)]))
        pages = 0
        try db.rollbackTransaction()
        XCTAssertLessThan(pages, 3 * ids.count, "pages written by the rollback")

        pages = 0
        for i in 0..<400 { try db.updateFields(id: ids[i % 200], fields: ["value": .int(1_000 + i)]) }
        XCTAssertLessThan(pages, 10 * 400, "pages written by 400 updates")
        PageStore.mainFileSyncForTests = nil
        PageStore.mainFileWriteForTests = nil
        let expected = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, 1_200 + $0) })
        XCTAssertEqual(try valuesAfterACrash(of: db), expected)
    }

    /// The entries of the failed commit can have reached the disk. A power loss must not bring them back after the
    /// rollback was confirmed.
    func testARolledBackTransactionStaysAwayWhenItsCommitReachedTheDisk() throws {
        let store = try storeWithSyncedPage(.unified)
        let transaction = BlazeTransaction(store: store)
        try transaction.write(pageID: 0, data: new)
        DurabilityManager._setSyncFailureForTests(true)
        XCTAssertThrowsError(try transaction.commit())
        XCTAssertThrowsError(try transaction.rollback(), "the log cannot be synced, so the commit can come back")
        DurabilityManager._setSyncFailureForTests(false)
        try transaction.rollback()
        store.simulateCrashForTests()
        XCTAssertEqual(try pageAfterReopen(.unified), old)
    }

    /// The failed commit can neither be synced nor cut off, so all of it stays in the log. The next open applies it,
    /// and a rollback that reported success before would have been wrong.
    func testARollbackFailsWhileItsCommitIsStillInTheLog() throws {
        let store = try storeWithSyncedPage(.unified)
        let transaction = BlazeTransaction(store: store)
        try transaction.write(pageID: 0, data: new)
        DurabilityManager._setSyncFailureForTests(true)
        DurabilityManager.cutFailsForTests = true
        XCTAssertThrowsError(try transaction.commit())
        DurabilityManager._setSyncFailureForTests(false)
        DurabilityManager.cutFailsForTests = false
        XCTAssertThrowsError(try transaction.rollback(), "the commit is still in the log")
        XCTAssertThrowsError(try transaction.rollback(), "a second try changes nothing")
        XCTAssertEqual(transaction.debugState, .open)
        store.simulateCrashForTests()
        XCTAssertEqual(try pageAfterReopen(.unified), new)
    }

    /// The commit was cut off, but that is not synced, and the rollback can neither sync it nor cut the log again. The
    /// commit entry can still be on the disk, so a second try must not report success either.
    func testARollbackKeepsFailingWhenTheLogCanNeitherBeSyncedNorCut() throws {
        let store = try storeWithSyncedPage(.unified)
        let transaction = BlazeTransaction(store: store)
        try transaction.write(pageID: 0, data: new)
        DurabilityManager._setSyncFailureForTests(true)
        XCTAssertThrowsError(try transaction.commit())
        DurabilityManager.cutFailsForTests = true
        XCTAssertThrowsError(try transaction.rollback())
        XCTAssertThrowsError(try transaction.rollback(), "the log is still not synced")
        XCTAssertEqual(transaction.debugState, .open)
        DurabilityManager._setSyncFailureForTests(false)
        DurabilityManager.cutFailsForTests = false
        store.simulateCrashForTests()
        XCTAssertEqual(try pageAfterReopen(.unified), old)
    }

    /// The sync that belongs to a rollback fails, and the system drops a page that waits for its commit. The commit of
    /// that page must not count without it.
    func testAPageThatWaitsDuringAFailedRollbackIsWrittenAgain() throws {
        let store = try storeWithSyncedPage(.unified)
        let transaction = BlazeTransaction(store: store)
        try transaction.write(pageID: 5, data: newer)
        DurabilityManager._setSyncFailureForTests(true)
        XCTAssertThrowsError(try transaction.commit())
        let synced = try Data(contentsOf: log)
        try store.writePageUnsynchronized(index: 0, plaintext: new)
        XCTAssertGreaterThan(try Data(contentsOf: log).count, synced.count)
        XCTAssertThrowsError(try transaction.rollback())
        DurabilityManager._setSyncFailureForTests(false)
        // What the sync did not cover reads as zeros after a power loss, whatever a later sync reports.
        let dropped = synced.count..<max(synced.count, try Data(contentsOf: log).count)
        try store.synchronize()
        store.simulateCrashForTests()
        var bytes = try Data(contentsOf: log)
        bytes.replaceSubrange(dropped, with: Data(count: dropped.count))
        try bytes.write(to: log)
        XCTAssertEqual(try pageAfterReopen(.unified), new)
        XCTAssertNil(try pageAfterReopen(.unified, index: 5))
    }

    /// `write(_:)` appends a page. The data file does not grow while it cannot be written, or before a checkpoint.
    func testAppendedPagesGetTheirOwnIndexWhileTheDataFileDoesNotGrow() throws {
        for mode in [WALMode.legacy, .unified] {
            let store = try storeWithSyncedPage(mode)
            try store.writePageUnsynchronized(index: 1, plaintext: old)
            try store.synchronize()
            PageStore.mainFileWriteForTests = { throw Injected() }
            var written: [Int: Data] = [:], confirmed = 0
            for i in 0..<8 {
                if i == 5 { PageStore.mainFileWriteForTests = nil }
                let text = Data("appended \(i)".utf8)
                if let index = try? store.write(text) { written[index] = text; confirmed += 1 }
            }
            XCTAssertGreaterThanOrEqual(confirmed, 3, "\(mode)")
            XCTAssertEqual(written.count, confirmed, "\(mode): two pages got one index")
            XCTAssertNil(written[0]); XCTAssertNil(written[1])
            for (index, text) in written { XCTAssertEqual(try store.readPage(index: index), text, "\(mode)") }
            XCTAssertEqual(try store.readPage(index: 1), old, "\(mode)")
            store.close()
        }
    }

    /// With MVCC on, a delete empties its page only in the log. A later delete of the record that reused the page is a
    /// real one, and a checkpoint must not bring that record back into the data file.
    func testADeletedRecordStaysDeletedAfterItsPageWasReusedWithMVCC() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        let db = try freshClient()
        db.setMVCCEnabled(true)
        _ = try db.insert(BlazeDataRecord(["value": .int(1)]))
        let first = try db.insert(BlazeDataRecord(["value": .int(2)]))
        let page = db.collection.indexMap[first]
        try db.delete(id: first)
        let second = try db.insert(BlazeDataRecord(["value": .int(3)]))
        XCTAssertEqual(db.collection.indexMap[second], page, "the page was not reused, so this test shows nothing")
        XCTAssertEqual(try db.deleteMany(ids: [second]), 1)
        try db.persist()
        XCTAssertTrue(try db.collection.store.isEmptyPage(XCTUnwrap(page?.first)))
        try db.close()
    }

    /// One checkpoint failed, then the disk works again. A batch must not be refused because of its own size.
    func testALargeBatchIsAcceptedAfterOneFailedCheckpoint() throws {
        let limit = PageStore.maxWALSizeAfterFailedCheckpoint
        PageStore.maxWALSizeAfterFailedCheckpoint = 1_000_000
        defer { PageStore.maxWALSizeAfterFailedCheckpoint = limit }
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        let db = try freshClient()
        _ = try db.insert(BlazeDataRecord(["value": .int(0)]))
        var failed = 0
        PageStore.mainFileSyncForTests = { _ in failed += 1; throw Injected() }
        XCTAssertThrowsError(try db.persist())
        PageStore.mainFileSyncForTests = nil
        XCTAssertGreaterThan(failed, 0)
        for _ in 0..<3 { XCTAssertNoThrow(try db.insertMany((0..<400).map { BlazeDataRecord(["value": .int($0)]) })) }
        XCTAssertEqual(try db.fetchAll().count, 1_201)
        try db.close()
    }

    /// Public checks of a record's pages, while another thread writes and empties the log.
    func testPagesCanBeCheckedWhileAnotherThreadWrites() throws {
        let store = try storeWithSyncedPage(.legacy)
        defer { store.close() }
        var next = 2
        let large = Data((0..<80_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        _ = try store.writePageWithOverflow(index: 1, plaintext: large) { next += 1; return next - 1 }
        try store.checkpoint()
        let end = Date().addingTimeInterval(1.5), group = DispatchGroup(), lock = NSLock()
        nonisolated(unsafe) var checks = 0, wrong = 0
        for _ in 0..<4 {
            DispatchQueue.global().async(group: group) {
                while Date() < end {
                    let valid = store.validateOverflowChain(rootPageID: 1) == .valid
                    lock.withLock { checks += 1; if !valid { wrong += 1 } }
                }
            }
        }
        var writes = 0
        while Date() < end {
            try store.writePageUnsynchronized(index: 1_000 + writes % 400, plaintext: new)
            writes += 1
            if writes % 8 == 0 { try store.synchronize() }
            if writes % 64 == 0 { try store.checkpoint() }
        }
        group.wait()
        XCTAssertGreaterThan(checks, 10)
        XCTAssertGreaterThan(writes, 64)
        XCTAssertEqual(wrong, 0)
    }

    /// The transaction is committed in the log. Writing its pages to the data file stops after the first one.
    func testACommittedTransactionIsNeverHalfVisible() throws {
        let store = try storeWithSyncedPage(.unified)
        defer { store.close() }
        try store.writePage(index: 1, plaintext: old)
        let transaction = BlazeTransaction(store: store)
        try transaction.write(pageID: 0, data: new)
        try transaction.write(pageID: 1, data: new)
        var writes = 0
        PageStore.mainFileWriteForTests = { writes += 1; if writes > 1 { throw Injected() } }
        try? transaction.commit()
        PageStore.mainFileWriteForTests = nil
        XCTAssertGreaterThan(writes, 1, "the second page was not written")
        XCTAssertEqual(try [store.readPage(index: 0), store.readPage(index: 1)], [new, new])
    }

    /// A disk that never recovers must be reported, and must not fill the memory.
    func testWritesAreRefusedWhenTheLogCannotBeEmptiedForTooLong() throws {
        let limit = PageStore.maxWALSizeAfterFailedCheckpoint
        PageStore.maxWALSizeAfterFailedCheckpoint = 1_000_000
        defer { PageStore.maxWALSizeAfterFailedCheckpoint = limit }
        let db = try freshClient()
        PageStore.mainFileSyncForTests = { _ in throw Injected() }
        var expected: [UUID: Int] = [:]
        var refused = 0
        for i in 0..<400 {
            do { expected[try db.insert(BlazeDataRecord(["value": .int(i)]))] = i } catch { refused += 1 }
        }
        XCTAssertGreaterThan(expected.count, 200)
        XCTAssertGreaterThan(refused, 0, "the application was never told")
        XCTAssertLessThan(try Data(contentsOf: clientLog).count, 1_100_000)
        XCTAssertThrowsError(try db.persist())
        PageStore.mainFileSyncForTests = nil
        try db.persist()
        expected[try db.insert(BlazeDataRecord(["value": .int(1_000)]))] = 1_000
        XCTAssertEqual(try valuesAfterACrash(of: db), expected)
    }

    /// Only the log lists the batch then, so a normal close must not empty it.
    func testABatchSurvivesACloseWhenTheCatalogCannotBeSaved() throws {
        let db = try freshClient()
        _ = try db.insert(BlazeDataRecord(["value": .int(1)]))
        try db.persist()
        setenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE", "1", 1)
        defer { unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE") }
        _ = try db.insertMany((2..<5).map { BlazeDataRecord(["value": .int($0)]) })
        try? db.close()
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        let reopened = try openClient()
        defer { try? reopened.close() }
        XCTAssertEqual(try reopened.fetchAll().compactMap { $0.storage["value"]?.intValue }.sorted(), [1, 2, 3, 4])
    }

    // MARK: - Helpers

    private struct Injected: Error {}

    private func freshClient() throws -> BlazeDBClient {
        for name in ["client", "killed"] { try? FileManager.default.removeItem(at: tempDir.appendingPathComponent(name)) }
        return try openClient()
    }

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
