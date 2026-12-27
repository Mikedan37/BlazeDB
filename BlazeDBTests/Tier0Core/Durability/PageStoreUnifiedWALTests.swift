import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif
@testable import BlazeDBCore

/// Tests for PageStore with walMode: .unified (DurabilityManager-backed WAL).
/// These mirror the existing legacy WAL tests to confirm behavioral parity.
final class PageStoreUnifiedWALTests: XCTestCase {

    var tempDir: URL!
    let testKey = SymmetricKey(size: .bits256)

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blazedb-unified-wal-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Basic write/read

    func testWriteAndReadBackUnifiedMode() throws {
        let dbURL = tempDir.appendingPathComponent("test.db")
        let store = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)

        let plaintext = Data(repeating: 0xAA, count: 100)
        try store.writePage(index: 0, plaintext: plaintext)

        let readBack = try store.readPage(index: 0)
        XCTAssertEqual(readBack, plaintext)

        store.close()
    }

    // MARK: - WAL entries are produced

    func testUnifiedModeProducesWALEntries() throws {
        let dbURL = tempDir.appendingPathComponent("test.db")
        let walURL = dbURL.deletingPathExtension().appendingPathExtension("wal")
        let store = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)

        let plaintext = Data(repeating: 0xBB, count: 100)
        try store.writePage(index: 3, plaintext: plaintext)

        // WAL should contain begin + write + commit (auto-transaction)
        let entries = try DurabilityManager.scanEntries(from: walURL)
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].operation, .begin)
        XCTAssertEqual(entries[1].operation, .write)
        XCTAssertEqual(entries[1].pageIndex, 3)
        XCTAssertEqual(entries[2].operation, .commit)

        store.close()
    }

    func testCompressedWriteParticipatesInUnifiedWAL_Bug34Regression() throws {
        #if canImport(Compression)
        let dbURL = tempDir.appendingPathComponent("compressed-bypass.db")
        let walURL = dbURL.deletingPathExtension().appendingPathExtension("wal")
        let store = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)
        store.enableCompression()

        // Highly compressible payload > 1KB to force compressed write path.
        let plaintext = Data(repeating: 0x41, count: 3000)
        try store.writePageCompressed(index: 7, plaintext: plaintext)

        let entries = try DurabilityManager.scanEntries(from: walURL)
        XCTAssertEqual(entries.count, 3, "Compressed writes should append begin/write/commit entries")
        XCTAssertEqual(entries[0].operation, .begin)
        XCTAssertEqual(entries[1].operation, .write)
        XCTAssertEqual(entries[1].pageIndex, 7)
        XCTAssertEqual(entries[2].operation, .commit)

        let readBack = try store.readPageCompressed(index: 7)
        XCTAssertEqual(readBack, plaintext)
        store.close()
        #else
        throw XCTSkip("Compression module unavailable on this platform.")
        #endif
    }

    // MARK: - Recovery after crash

    func testUnifiedModeRecoveryAfterCrash() throws {
        let dbURL = tempDir.appendingPathComponent("test.db")
        let walURL = dbURL.deletingPathExtension().appendingPathExtension("wal")

        // Write a page and close normally
        let store1 = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)
        let plaintext = Data(repeating: 0xCC, count: 100)
        try store1.writePage(index: 2, plaintext: plaintext)
        store1.close()

        // WAL should be cleared after clean close (checkpoint)
        let entriesAfterClose = try DurabilityManager.scanEntries(from: walURL)
        XCTAssertEqual(entriesAfterClose.count, 0)

        // Reopen — data should still be readable
        let store2 = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)
        let readBack = try store2.readPage(index: 2)
        XCTAssertEqual(readBack, plaintext)
        store2.close()
    }

    func testUnifiedModeRecoveryWithDirtyWAL() throws {
        let dbURL = tempDir.appendingPathComponent("test.db")
        let walURL = dbURL.deletingPathExtension().appendingPathExtension("wal")

        // Write a page using unified mode
        let store1 = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)
        let plaintext = Data(repeating: 0xDD, count: 100)
        try store1.writePage(index: 1, plaintext: plaintext)

        // Simulate crash: WAL has entries but main file might not be fsynced.
        // Read the WAL entries before "crash"
        let walEntries = try DurabilityManager.scanEntries(from: walURL)
        XCTAssertGreaterThan(walEntries.count, 0, "WAL should have entries before crash")

        // Corrupt the main file page to simulate unflushed write
        // (zero out the page in the main file)
        let mainFH = try FileHandle(forUpdating: dbURL)
        let pageOffset = UInt64(1 * 4096)
        mainFH.seek(toFileOffset: pageOffset)
        mainFH.write(Data(repeating: 0x00, count: 4096))
        try mainFH.synchronize()
        try mainFH.close()

        // Force-close without checkpoint (simulating crash — bypass normal close)
        // We can't easily do this with the current API, so we just close normally
        // and then manually re-write the WAL entries to simulate a dirty state.
        store1.close()

        // Write WAL entries back (simulating that checkpoint didn't happen)
        let dm = try DurabilityManager(walURL: walURL)
        let autoTxID = UUID()
        try dm.appendBegin(transactionID: autoTxID)
        // Use the encrypted page buffer from the original WAL entry
        let writeEntry = walEntries.first(where: { $0.operation == .write })!
        try dm.appendWrite(transactionID: autoTxID, pageIndex: writeEntry.pageIndex, data: writeEntry.payload)
        try dm.appendCommit(transactionID: autoTxID)
        try dm.close()

        // Reopen — recovery should replay the WAL and restore the page
        let store2 = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)
        let readBack = try store2.readPage(index: 1)
        XCTAssertEqual(readBack, plaintext)
        store2.close()
    }

    func testUnifiedRecoveryReplaysCommittedDeleteAsZeroedPage() throws {
        let dbURL = tempDir.appendingPathComponent("test-delete.db")
        let walURL = dbURL.deletingPathExtension().appendingPathExtension("wal")

        let store1 = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)
        try store1.writePage(index: 4, plaintext: Data(repeating: 0xAB, count: 100))
        store1.close()

        let dm = try DurabilityManager(walURL: walURL)
        let txID = UUID()
        try dm.appendBegin(transactionID: txID)
        try dm.appendDelete(transactionID: txID, pageIndex: 4)
        try dm.appendCommit(transactionID: txID)
        try dm.close()

        let store2 = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)
        let readBack = try store2.readPage(index: 4)
        XCTAssertNil(readBack, "Recovered delete should zero page and read as nil")
        store2.close()
    }

    // MARK: - Multiple writes

    func testMultipleWritesUnifiedMode() throws {
        let dbURL = tempDir.appendingPathComponent("test.db")
        let store = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)

        for i in 0..<5 {
            let plaintext = Data(repeating: UInt8(i), count: 100)
            try store.writePage(index: i, plaintext: plaintext)
        }

        // Read them all back
        for i in 0..<5 {
            let expected = Data(repeating: UInt8(i), count: 100)
            let readBack = try store.readPage(index: i)
            XCTAssertEqual(readBack, expected, "Page \(i) mismatch")
        }

        store.close()
    }

    // MARK: - Checkpoint

    func testCheckpointClearsWALUnifiedMode() throws {
        let dbURL = tempDir.appendingPathComponent("test.db")
        let walURL = dbURL.deletingPathExtension().appendingPathExtension("wal")
        let store = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)

        let plaintext = Data(repeating: 0xEE, count: 100)
        try store.writePage(index: 0, plaintext: plaintext)

        // WAL should have entries
        var entries = try DurabilityManager.scanEntries(from: walURL)
        XCTAssertGreaterThan(entries.count, 0)

        // Checkpoint should clear WAL
        try store.checkpoint()
        entries = try DurabilityManager.scanEntries(from: walURL)
        XCTAssertEqual(entries.count, 0)

        // Data should still be readable
        let readBack = try store.readPage(index: 0)
        XCTAssertEqual(readBack, plaintext)

        store.close()
    }

    func testCheckpointFsyncFailureKeepsSynchronizedPageInWALUnifiedMode() throws {
        let dbURL = tempDir.appendingPathComponent("test.db")
        let walURL = dbURL.deletingPathExtension().appendingPathExtension("wal")
        let store = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)
        let plaintext = Data(repeating: 0xEF, count: 100)
        try store.writePageUnsynchronized(index: 0, plaintext: plaintext)
        try store.synchronize()
        let log = try Data(contentsOf: walURL)

        PageStore._setCheckpointFsyncFailureForTests(true)
        defer { PageStore._setCheckpointFsyncFailureForTests(false) }
        XCTAssertThrowsError(try store.checkpoint())
        XCTAssertEqual(try Data(contentsOf: walURL), log, "WAL must survive a failed database-file sync")

        try assertWALRestoresPage(of: store, plaintext: plaintext)
    }

    func testCheckpointFsyncFailureKeepsPageItCommittedInWALUnifiedMode() throws {
        let dbURL = tempDir.appendingPathComponent("test.db")
        let walURL = dbURL.deletingPathExtension().appendingPathExtension("wal")
        let store = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)
        let plaintext = Data(repeating: 0xEF, count: 100)
        try store.writePageUnsynchronized(index: 0, plaintext: plaintext)

        PageStore._setCheckpointFsyncFailureForTests(true)
        defer { PageStore._setCheckpointFsyncFailureForTests(false) }
        XCTAssertThrowsError(try store.checkpoint())
        let committed = try RecoveryManager.recover(walURL: walURL).committedWrites
        XCTAssertEqual(committed.map(\.pageIndex), [0], "WAL must survive a failed database-file sync")
        XCTAssertFalse(try Data(contentsOf: dbURL).isEmpty, "The sync must come after the page write")

        try assertWALRestoresPage(of: store, plaintext: plaintext)
    }

    func testCheckpointClearsWALOnceFsyncWorksAgainUnifiedMode() throws {
        let dbURL = tempDir.appendingPathComponent("test.db")
        let walURL = dbURL.deletingPathExtension().appendingPathExtension("wal")
        let store = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)
        defer { store.close() }
        let plaintext = Data(repeating: 0xEF, count: 100)
        try store.writePageUnsynchronized(index: 0, plaintext: plaintext)

        PageStore._setCheckpointFsyncFailureForTests(true)
        defer { PageStore._setCheckpointFsyncFailureForTests(false) }
        XCTAssertThrowsError(try store.checkpoint())
        PageStore._setCheckpointFsyncFailureForTests(false)

        try store.checkpoint()
        XCTAssertEqual(try Data(contentsOf: walURL), Data())
        XCTAssertEqual(try store.readPage(index: 0), plaintext)
    }

    /// Crashes the store, empties the data file as if its writes never reached the drive, and reopens it.
    private func assertWALRestoresPage(of store: PageStore, plaintext: Data) throws {
        store.simulateCrashForTests()
        try Data().write(to: store.fileURL)
        let recovered = try PageStore(fileURL: store.fileURL, key: testKey, walMode: .unified)
        defer { recovered.close() }
        XCTAssertEqual(try recovered.readPage(index: 0), plaintext)
    }

    // MARK: - Page writes that fail after their commit

    /// `withFileSizeLimit` allows this many pages: page 0 and the log fit, `refusedPage` does not.
    private let allowedPages = 256
    private let refusedPage = 300

    private let old = Data(repeating: 0xA0, count: 100)
    private let first = Data(repeating: 0xA1, count: 100)
    private let second = Data(repeating: 0xA2, count: 100)
    private let third = Data(repeating: 0xA3, count: 100)

    private var walURL: URL { tempDir.appendingPathComponent("test.wal") }

    private func openStore(_ name: String = "test", mode: WALMode = .unified) throws -> PageStore {
        try PageStore(fileURL: tempDir.appendingPathComponent("\(name).db"), key: testKey, walMode: mode)
    }

    func testCloseKeepsCommittedPageWhoseWriteFailed() throws {
        let store = try openStore()
        try store.writePageUnsynchronized(index: 0, plaintext: first)
        try store.writePageUnsynchronized(index: refusedPage, plaintext: second)

        try withFileSizeLimit(allowedPages * store.pageSize) {
            XCTAssertThrowsError(try store.synchronize())
            let committed = try RecoveryManager.recover(walURL: walURL).committedWrites
            XCTAssertEqual(committed.map { Int($0.pageIndex) }, [0, refusedPage], "The log must hold the whole batch")
            XCTAssertEqual(try store.nextAvailablePageIndex(), refusedPage + 1, "The index of a committed page is taken")
            store.close()
        }

        let reopened = try openStore()
        defer { reopened.close() }
        XCTAssertEqual(try reopened.readPage(index: 0), first)
        XCTAssertEqual(try reopened.readPage(index: refusedPage), second, "close() must not drop a committed page")
    }

    func testCloseKeepsPageItCommittedButCouldNotWrite() throws {
        let store = try openStore()
        try store.writePageUnsynchronized(index: 0, plaintext: first)
        try store.writePageUnsynchronized(index: refusedPage, plaintext: second)
        try withFileSizeLimit(allowedPages * store.pageSize) { store.close() }

        let reopened = try openStore()
        defer { reopened.close() }
        XCTAssertEqual(try reopened.readPage(index: 0), first)
        XCTAssertEqual(try reopened.readPage(index: refusedPage), second)
    }

    func testCommittedPageThatCannotBeWrittenHoldsUpLaterWrites() throws {
        let store = try openStore()
        try store.writePageUnsynchronized(index: refusedPage, plaintext: first)

        try withFileSizeLimit(allowedPages * store.pageSize) {
            XCTAssertThrowsError(try store.synchronize())
            let log = try Data(contentsOf: walURL)
            XCTAssertThrowsError(try store.writePage(index: 0, plaintext: old))
            XCTAssertEqual(try Data(contentsOf: walURL), log, "writePage must throw before it commits its own page")

            try store.writePageUnsynchronized(index: 1, plaintext: second)
            XCTAssertThrowsError(try store.synchronize(), "The second batch must not replace the first one")
            store.close()
        }

        let reopened = try openStore()
        defer { reopened.close() }
        XCTAssertNil(try reopened.readPage(index: 0))
        XCTAssertEqual(try reopened.readPage(index: 1), second)
        XCTAssertEqual(try reopened.readPage(index: refusedPage), first)
    }

    func testCheckpointRetriesPageThatWritePageCouldNotWrite() throws {
        let store = try openStore()
        defer { store.close() }
        try store.writePage(index: refusedPage, plaintext: old)

        try withFileSizeLimit(allowedPages * store.pageSize) {
            XCTAssertThrowsError(try store.writePage(index: refusedPage, plaintext: second))
            // Puts the old content into the page cache. The retry has to drop it.
            XCTAssertEqual(try store.readPage(index: refusedPage), old)
            XCTAssertThrowsError(try store.checkpoint(), "A committed page is still missing in the data file")
        }

        try store.checkpoint()
        XCTAssertEqual(try Data(contentsOf: walURL), Data())
        XCTAssertEqual(try store.readPage(index: refusedPage), second)
    }

    func testCloseKeepsTransactionWhosePageWriteFailed() throws {
        let store = try openStore()
        let tx = BlazeTransaction(store: store)
        try tx.write(pageID: 0, data: first)
        try tx.write(pageID: refusedPage, data: second)
        try tx.write(pageID: refusedPage + 1, data: third)

        try withFileSizeLimit(allowedPages * store.pageSize) {
            XCTAssertThrowsError(try tx.commit())
            XCTAssertEqual(tx.debugState, .committed)
            XCTAssertEqual(try store.nextAvailablePageIndex(), refusedPage + 2, "The indexes of committed pages are taken")
            store.close()
        }

        let reopened = try openStore()
        defer { reopened.close() }
        XCTAssertEqual(try reopened.readPage(index: 0), first)
        XCTAssertEqual(try reopened.readPage(index: refusedPage), second)
        XCTAssertEqual(try reopened.readPage(index: refusedPage + 1), third, "Pages after the failed one count too")
    }

    func testCloseKeepsDeleteWhosePageWriteFailed() throws {
        let store = try openStore()
        try store.writePage(index: refusedPage, plaintext: old)
        try store.writePage(index: refusedPage + 1, plaintext: old)
        try withFileSizeLimit(allowedPages * store.pageSize) {
            XCTAssertThrowsError(try store.deletePage(index: refusedPage))
            store.close()
        }

        let reopened = try openStore()
        XCTAssertNil(try reopened.readPage(index: refusedPage), "close() must not drop a committed delete")
        let tx = BlazeTransaction(store: reopened)
        try tx.delete(pageID: refusedPage + 1)
        try withFileSizeLimit(allowedPages * store.pageSize) {
            XCTAssertThrowsError(try tx.commit())
            reopened.close()
        }

        let reopenedAgain = try openStore()
        defer { reopenedAgain.close() }
        XCTAssertNil(try reopenedAgain.readPage(index: refusedPage + 1), "The same holds for a delete in a transaction")
    }

    func testAbortKeepsCommittedPageWhoseWriteFailed() throws {
        let store = try openStore()
        try store.writePageUnsynchronized(index: refusedPage, plaintext: second)

        try withFileSizeLimit(allowedPages * store.pageSize) {
            XCTAssertThrowsError(try store.synchronize())
            store.abortUncommittedWALGroup()
            store.close()
        }

        let reopened = try openStore()
        defer { reopened.close() }
        XCTAssertEqual(try reopened.readPage(index: refusedPage), second, "The page was committed before the abort")
    }

    func testTransactionWinsOverEarlierUnsynchronizedWrite() throws {
        let store = try openStore()
        try store.writePageUnsynchronized(index: 0, plaintext: first)
        let tx = BlazeTransaction(store: store)
        try tx.write(pageID: 0, data: second)
        try tx.commit()
        try store.synchronize()

        XCTAssertEqual(try store.readPage(index: 0), second)
        try assertWALRestoresPage(of: store, plaintext: second)
    }

    func testPartlyWrittenLogEntryIsCutOff() throws {
        let store = try openStore()
        defer { store.close() }
        try store.writePage(index: 0, plaintext: first)

        // Room for the BEGIN entry, which has no payload, and for a piece of the WRITE entry.
        let begin = WALEntry.headerSize + WALEntry.trailerSize
        let limit = try Data(contentsOf: walURL).count + begin + store.pageSize / 2
        try withFileSizeLimit(limit) {
            XCTAssertThrowsError(try store.writePageUnsynchronized(index: 1, plaintext: second))
        }
        XCTAssertEqual(
            try DurabilityManager.scanEntries(from: walURL).map(\.operation),
            [.begin, .write, .commit, .begin],
            "A piece of an entry must not stay in the log"
        )

        try store.writePageUnsynchronized(index: 1, plaintext: second)
        try store.synchronize()
        XCTAssertEqual(try RecoveryManager.recover(walURL: walURL).committedWrites.map(\.pageIndex), [0, 1])
    }

    /// Writes past `bytes` fail while `body` runs, much as on a full disk.
    private func withFileSizeLimit(_ bytes: Int, _ body: () throws -> Void) throws {
        #if canImport(Glibc)
        let resource = __rlimit_resource_t(RLIMIT_FSIZE.rawValue)
        #else
        let resource = RLIMIT_FSIZE
        #endif
        var original = rlimit()
        guard getrlimit(resource, &original) == 0 else { throw POSIXError(.EINVAL) }
        var lowered = rlimit(rlim_cur: rlim_t(bytes), rlim_max: original.rlim_max)
        // The default action of SIGXFSZ ends the process.
        let originalHandler = signal(SIGXFSZ, SIG_IGN)
        defer {
            _ = setrlimit(resource, &original)
            _ = signal(SIGXFSZ, originalHandler)
        }
        guard setrlimit(resource, &lowered) == 0 else { throw POSIXError(.EINVAL) }
        try body()
    }

    // MARK: - Deleted pages

    func testDeletedPageStaysDeletedAfterCrash() throws {
        let store = try openStore()
        try store.writePage(index: 0, plaintext: old)
        try store.deletePage(index: 0)
        XCTAssertNil(try store.readPage(index: 0))
        try store.deletePages([3, 4])
        XCTAssertEqual(
            try DurabilityManager.scanEntries(from: walURL).suffix(4).map(\.operation),
            [.begin, .write, .write, .commit],
            "Pages deleted together are one commit"
        )
        XCTAssertEqual(try store.nextAvailablePageIndex(), 5, "A deleted page past the end takes its index")
        store.simulateCrashForTests()

        let reopened = try openStore()
        defer { reopened.close() }
        XCTAssertNil(try reopened.readPage(index: 0), "The deleted page came back")
    }

    func testDeletePageCommitsWaitingWrites() throws {
        let store = try openStore()
        try store.writePage(index: 0, plaintext: old)
        try store.writePageUnsynchronized(index: 1, plaintext: first)
        let log = try Data(contentsOf: walURL)
        try store.deletePages([])
        XCTAssertEqual(try Data(contentsOf: walURL), log, "Deleting no page commits nothing")
        try store.deletePage(index: 0)
        store.simulateCrashForTests()
        // Only the log can bring page 1 back now.
        try Data().write(to: store.fileURL)

        let reopened = try openStore()
        defer { reopened.close() }
        XCTAssertNil(try reopened.readPage(index: 0))
        XCTAssertEqual(try reopened.readPage(index: 1), first)
    }

    func testFailedDeleteLeavesThePage() throws {
        defer { DurabilityManager._setSyncFailureForTests(false) }
        let store = try openStore()
        try store.writePage(index: 0, plaintext: old)

        DurabilityManager._setSyncFailureForTests(true)
        XCTAssertThrowsError(try store.deletePage(index: 0), "The delete is not in the log")
        DurabilityManager._setSyncFailureForTests(false)
        XCTAssertEqual(try store.readPage(index: 0), old)
        store.close()

        let reopened = try openStore()
        defer { reopened.close() }
        XCTAssertEqual(try reopened.readPage(index: 0), old, "close() must not carry out a delete that failed")
    }

    // MARK: - Indexes of waiting pages

    func testNextAvailablePageIndexCountsWaitingPage() throws {
        for waiting in [[0], [3, 0]] {
            let store = try openStore("next-\(waiting.count)")
            let pages = waiting.map { (index: $0, plaintext: Data(repeating: 0xB0 + UInt8($0), count: 100)) }
            for page in pages { try store.writePageUnsynchronized(index: page.index, plaintext: page.plaintext) }
            let next = try store.nextAvailablePageIndex()
            XCTAssertEqual(next, (waiting.max() ?? 0) + 1, "The indexes of waiting pages \(waiting) are taken")
            try store.writePageUnsynchronized(index: next, plaintext: second)
            try store.synchronize()
            try assertPages(pages + [(index: next, plaintext: second)], in: store, "waiting pages \(waiting)")
        }
    }

    func testAppendedPageDoesNotReplaceUnsynchronizedPage() throws {
        for mode in [WALMode.legacy, .unified] {
            for synchronizes in [false, true] {
                let name = "append-\(mode)-\(synchronizes ? "synchronized" : "waiting")"
                let store = try openStore(name, mode: mode)
                try store.writePageUnsynchronized(index: 0, plaintext: first)
                if synchronizes { try store.synchronize() }
                let appended = try store.write(second)
                XCTAssertEqual(appended, 1, name)
                try assertPages([(0, first), (appended, second)], in: store, name)
            }
        }
    }

    func testRecordsOfOneMVCCTransactionGetDifferentPages() throws {
        let store = try openStore()
        defer { store.close() }
        let versionManager = VersionManager()
        let (firstID, secondID) = (UUID(), UUID())
        let tx = MVCCTransaction(versionManager: versionManager, pageStore: store)
        let firstPages = try tx.write(recordID: firstID, record: BlazeDataRecord(["value": .int(1)]))
        let secondPages = try tx.write(recordID: secondID, record: BlazeDataRecord(["value": .int(2)]))
        XCTAssertNotEqual(firstPages, secondPages)
        try tx.commit()

        let reader = MVCCTransaction(versionManager: versionManager, pageStore: store)
        XCTAssertEqual(try reader.read(recordID: firstID)?.storage["value"]?.intValue, 1)
        XCTAssertEqual(try reader.read(recordID: secondID)?.storage["value"]?.intValue, 2)
    }

    /// Checks the committed pages, then crashes the store, reopens it and checks them again.
    private func assertPages(_ pages: [(index: Int, plaintext: Data)], in store: PageStore, _ message: String) throws {
        for page in pages { XCTAssertEqual(try store.readPage(index: page.index), page.plaintext, message) }
        store.simulateCrashForTests()
        let reopened = try PageStore(fileURL: store.fileURL, key: testKey, walMode: store.walMode)
        defer { reopened.close() }
        for page in pages {
            XCTAssertEqual(try reopened.readPage(index: page.index), page.plaintext, "\(message), after a reopen")
        }
    }

    // MARK: - Legacy mode still works

    func testLegacyModeUnaffected() throws {
        let dbURL = tempDir.appendingPathComponent("test-legacy.db")
        let store = try PageStore(fileURL: dbURL, key: testKey, walMode: .legacy)

        let plaintext = Data(repeating: 0xFF, count: 100)
        try store.writePage(index: 0, plaintext: plaintext)

        let readBack = try store.readPage(index: 0)
        XCTAssertEqual(readBack, plaintext)

        store.close()
    }

    func testNextAvailablePageIndexThrowsOnStatFailure() throws {
        let dbURL = tempDir.appendingPathComponent("test-next-index-failure.db")
        let store = try PageStore(fileURL: dbURL, key: testKey, walMode: .unified)
        try store.writePage(index: 0, plaintext: Data(repeating: 0x11, count: 64))

        // Closing invalidates the backing file descriptor; nextAvailablePageIndex
        // must surface the failure instead of returning page index 0.
        store.close()

        XCTAssertThrowsError(try store.nextAvailablePageIndex())
    }
}
