import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import BlazeDBCore

/// In the unified mode, a crash can leave an unfinished end in the log. Nothing in it was confirmed, so the store has to
/// open with everything before it. Damage in front of intact entries is still refused, and so is an end that held several
/// confirmed writes. When an end is left out, the damaged log is kept under another name.
final class UnifiedWALTornTailTests: XCTestCase {
    private var tempDir: URL!
    private var file: URL { tempDir.appendingPathComponent("app.blazedb") }
    private var log: URL { tempDir.appendingPathComponent("app.wal") }
    private let key = SymmetricKey(size: .bits256)
    private let block = 4096
    /// A BEGIN or COMMIT entry.
    private let shortEntry = WALEntry.headerSize + WALEntry.trailerSize
    private let pageEntry = WALEntry.headerSize + 4096 + WALEntry.trailerSize

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("unified-torn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        DurabilityManager._setSyncFailureForTests(false)
        DurabilityManager.renameFailsForTests = false
        PageStore._setReplayFsyncFailureForTests(false)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - An unfinished end

    func testTheLastEntryCanBeCutOffAnywhere() throws {
        try assertOpensWithEveryPartOfTheLastEntry(waiting: 1...1)
    }

    /// The entries before the last one are intact, but without a commit they do not count either.
    func testATransactionWhoseLastPageIsCutOffIsLeftOut() throws {
        try assertOpensWithEveryPartOfTheLastEntry(waiting: 1...3)
    }

    /// The disk noted the new length of the log, and nothing of the last transaction from one of its pages on. The
    /// commit is missing too, so the sync did not return and the data file has none of the pages.
    func testTheEndOfTheLastTransactionCanBeMissing() throws {
        for isCheckpointed in [false, true] {
            let store = try storeWithWaitingPages(1...3, isCheckpointed: isCheckpointed)
            let files = try contents()
            try store.synchronize()
            let full = try Data(contentsOf: log)
            store.simulateCrashForTests()
            for page in 1...3 {
                let start = full.count - shortEntry - (4 - page) * pageEntry
                assertOpensWithoutTheEnd(files, log: full.replacing(start..<full.count), missing: 1...3,
                                         "\(isCheckpointed ? "no commit" : "a commit") in front, zeros from page \(page) on")
            }
        }
    }

    /// The size of a write has no limit, so the size of the damage alone says nothing.
    func testALostUnfinishedWriteOfAnySizeIsLeftOut() throws {
        for isCheckpointed in [false, true] {
            for count in [1, 3, 100] {
                let store = try storeWithWaitingPages(1...count, isCheckpointed: isCheckpointed)
                let files = try contents()
                try store.synchronize()
                let withCommit = try Data(contentsOf: log)
                store.simulateCrashForTests()
                let withoutCommit = try XCTUnwrap(files["app.wal"])
                let begin = withoutCommit.count - count * pageEntry - shortEntry
                for full in [withoutCommit, withCommit] {
                    for start in [begin, begin + shortEntry] {
                        assertOpensWithoutTheEnd(files, log: full.replacing(start..<full.count), missing: 1...count,
                                                 "\(count) pages, zeros from \(start) to \(full.count)")
                    }
                }
            }
        }
    }

    /// A write that was given up leaves its pages in the log without a commit. The next one lies behind them.
    func testAWriteThatWasGivenUpInFrontOfAnUnfinishedOneIsLeftOut() throws {
        let store = try storeWithWaitingPages(1...1, isCheckpointed: false)
        store.abortUncommittedWALGroup()
        try store.writePageUnsynchronized(index: 2, plaintext: page(2))
        let files = try contents()
        try store.synchronize()
        let full = try Data(contentsOf: log)
        store.simulateCrashForTests()
        let begin = full.count - 2 * (shortEntry + pageEntry) - shortEntry
        for start in [begin, begin + shortEntry] {
            assertOpensWithoutTheEnd(files, log: full.replacing(start..<full.count), missing: 1...2,
                                     "zeros from \(start) on")
        }
    }

    /// The disk noted the length of a large write only up to the end of a block. This length is also that of 1365 page
    /// entries and 2731 short ones, but nothing here was confirmed.
    func testALogThatStopsAtTheEndOfABlockIsNotTakenForSeveralWrites() throws {
        try storeWithWaitingPages(1...1, isCheckpointed: true).simulateCrashForTests()
        let files = try contents()
        let length = 1406 * block
        XCTAssertEqual(length, 1365 * pageEntry + 2731 * shortEntry)
        let begin = try XCTUnwrap(files["app.wal"]).prefix(shortEntry)
        assertOpensWithoutTheEnd(files, log: begin + Data(count: length - shortEntry), missing: 1...1, "zeros behind BEGIN")
    }

    // MARK: - Damage

    /// One unfinished write has one BEGIN and at most one COMMIT. A longer end held confirmed writes, whatever the data
    /// file still has of them.
    func testSeveralLostWritesAreRefused() throws {
        let eight = try confirmedWrites((0..<8).map { $0...$0 })
        let two = try confirmedWrites([0...1, 2...4])
        let waiting = try confirmedWrites([0...0, 1...1], waiting: 2...2)
        let cases: [(String, [String: Data], (Data) -> Int)] = [
            ("the last 16 KiB of eight writes", eight, { $0.count - 16 * 1024 }),
            ("eight writes from byte 200 on", eight, { _ in 200 }),
            ("two writes of two and three pages", two, { _ in 0 }),
            ("two writes of two and three pages behind the first BEGIN", two, { _ in self.shortEntry }),
            ("two writes and a waiting page", waiting, { _ in self.shortEntry }),
        ]
        for (what, files, start) in cases {
            let full = try XCTUnwrap(files["app.wal"])
            let damaged = full.replacing(start(full)..<full.count)
            assertIsRefused(files, log: damaged, asLostWrites: true, "\(what), data file as it was")
            assertIsRefused(withEmptyDataFile(files), log: damaged, asLostWrites: true, "\(what), data file empty")
        }
    }

    func testDamageInFrontOfIntactEntriesIsStillRefused() throws {
        let store = try open()
        for index in 0..<3 { try store.writePage(index: index, plaintext: page(index)) }
        let files = try contents()
        store.simulateCrashForTests()
        let full = try XCTUnwrap(files["app.wal"])
        let transaction = shortEntry + pageEntry + shortEntry
        XCTAssertEqual(full.count, 3 * transaction)

        // The page of the second transaction again, as the last entry: it is intact, but its number goes backwards.
        let repeated = (transaction + shortEntry)..<(transaction + shortEntry + pageEntry)
        assertIsRefused(files, log: full + full[repeated], "a repeated page entry at the end")
        // Behind the page of the last transaction there is only its commit.
        for index in 0..<3 {
            let entry = index * transaction + shortEntry
            let length = (entry + 33)..<(entry + 37)
            let cases: [(String, Data)] = [
                ("the length points past the end", full.replacing(length, with: Data([0, 0, 1, 0]))),
                ("the length points inside", full.replacing(length, with: Data([100, 0, 0, 0]))),
                ("a changed byte", full.replacing((entry + 100)..<(entry + 101), with: Data([full[entry + 100] ^ 0x40]))),
                ("a cut piece", full.replacing((entry + 100)..<(entry + pageEntry), with: Data())),
                ("zeros", full.replacing(entry..<(entry + pageEntry))),
            ]
            for (what, damaged) in cases { assertIsRefused(files, log: damaged, "page \(index), \(what)") }
        }
    }

    /// The two modes must not be mixed. A log of the legacy mode holds confirmed writes, but no entry of this one.
    func testALogOfTheLegacyModeIsStillRefused() throws {
        let store = try PageStore(fileURL: file, key: key)
        try store.writePageUnsynchronized(index: 0, plaintext: page(0))
        try store.synchronize()
        let files = try contents()
        store.simulateCrashForTests()
        assertIsRefused(files, log: try XCTUnwrap(files["app.wal"]), "a legacy log")

        let reopened = try PageStore(fileURL: file, key: key)
        defer { reopened.close() }
        XCTAssertEqual(try reopened.readPage(index: 0), page(0))
    }

    /// The log of a client belongs to a catalog, so it begins with two blocks of its own in front of the records.
    func testTheLogOfAClientIsRefused() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        defer {
            KeyManager.setTestPBKDF2IterationsOverride(nil)
            BlazeDBClient.clearCachedKey()
        }
        func openClient() throws -> BlazeDBClient {
            BlazeDBClient.clearCachedKey()
            return try BlazeDBClient(name: "app", fileURL: file, password: "Torn-Tail-2026!")
        }
        let db = try openClient()
        let id = try db.insert(BlazeDataRecord(["n": .int(1)]))
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            let files = try contents()
            let clientLog = try XCTUnwrap(files["app.wal"])
            XCTAssertEqual(WriteAheadLog.firstRecord(in: clientLog), WriteAheadLog.startSize)
            XCTAssertGreaterThan(clientLog.count, WriteAheadLog.startSize, "the record is not in the log")
            assertIsRefused(files, log: clientLog, "the log of a client")

            let reopened = try openClient()
            defer { try? reopened.close() }
            XCTAssertEqual(try reopened.fetch(id: id)?.storage["n"]?.intValue, 1)
        }
    }

    // MARK: - The kept log

    /// The end that is left out can be a confirmed write, and only the log shows it.
    func testTheOriginalLogIsKept() throws {
        let eight = try confirmedWrites((0..<8).map { $0...$0 })
        let full = try XCTUnwrap(eight["app.wal"])
        let damages: [(String, Data)] = [
            ("the last 4 KiB are zeros", full.replacing((full.count - 4 * 1024)..<full.count)),
            ("40 bytes of the last COMMIT", Data(full.prefix(full.count - 1))),
            ("the last COMMIT is zeros", full.replacing((full.count - shortEntry)..<full.count)),
        ]
        for (what, damaged) in damages {
            assertOpensWithoutTheEnd(eight, log: damaged, confirmed: 0...7, missing: 8...8, keepsLog: true,
                                     "\(what), data file as it was")
            assertOpensWithoutTheEnd(withEmptyDataFile(eight), log: damaged, confirmed: 0...6, missing: 7...7,
                                     keepsLog: true, "\(what), data file empty")
        }

        // Without a commit in the log.
        let store = try storeWithWaitingPages(1...1, isCheckpointed: true)
        let files = try contents()
        try store.synchronize()
        let single = try Data(contentsOf: log)
        store.simulateCrashForTests()
        let logs: [(String, Data)] = [
            ("40 bytes of the page", Data(single.prefix(shortEntry + 40))),
            ("the page is zeros", single.replacing(shortEntry..<single.count)),
            ("the only COMMIT is zeros", single.replacing((single.count - shortEntry)..<single.count)),
        ]
        for (what, damaged) in logs {
            assertOpensWithoutTheEnd(files, log: damaged, missing: 1...1, keepsLog: true, what)
        }
    }

    func testASecondCrashDoesNotReplaceTheKeptLog() throws {
        let files = try confirmedWrites([0...0, 1...1])
        let first = Data(try XCTUnwrap(files["app.wal"]).dropLast())
        try place(files, log: first)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: log.path)

        let store = try open()
        let permissions = try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o640, "the new log has other permissions")
        try store.writePage(index: 2, plaintext: page(2))
        store.simulateCrashForTests()
        let second = Data(try Data(contentsOf: log).dropLast())
        try second.write(to: log)

        try open().simulateCrashForTests()
        XCTAssertEqual(try keptLogs(), ["app.wal-kept-1": first, "app.wal-kept-2": second])
    }

    /// Whole entries that wait for a commit were never confirmed, so nothing is lost with them.
    func testALogWithoutDamageIsNotKept() throws {
        let confirmed = try confirmedWrites([0...0, 1...1])
        try place(confirmed, log: try XCTUnwrap(confirmed["app.wal"]))
        try open().simulateCrashForTests()
        XCTAssertEqual(try keptLogs(), [:], "confirmed writes")
        for isCheckpointed in [false, true] {
            try storeWithWaitingPages(1...3, isCheckpointed: isCheckpointed).simulateCrashForTests()
            try open().simulateCrashForTests()
            XCTAssertEqual(try keptLogs(), [:], "waiting pages, \(isCheckpointed ? "no commit" : "a commit") in front")
        }
    }

    func testAnOpenThatCannotKeepTheLogThrows() throws {
        let confirmed = withEmptyDataFile(try confirmedWrites([0...0, 1...1]))
        try storeWithWaitingPages(1...1, isCheckpointed: true).simulateCrashForTests()
        let waiting = try contents()
        for (what, files) in [("a commit in the log", confirmed), ("no commit in the log", waiting)] {
            let damaged = Data(try XCTUnwrap(files["app.wal"]).dropLast())
            try place(files, log: damaged)
            DurabilityManager.renameFailsForTests = true
            XCTAssertThrowsError(try open(), what) { error in
                guard case WALError.recoveryFailed = error else { return XCTFail("\(what): \(error)") }
            }
            DurabilityManager.renameFailsForTests = false
            XCTAssertEqual(try Data(contentsOf: log), damaged, "\(what): the failed open changed the log")
            XCTAssertEqual(try keptLogs(), [:], what)

            try open().simulateCrashForTests()
            XCTAssertEqual(try keptLogs(), ["app.wal-kept-1": damaged], what)
            // A crash right behind the rename leaves no log. The data file has every commit by then.
            try FileManager.default.removeItem(at: log)
            let store = try open()
            XCTAssertEqual(try store.readPage(index: 0), page(0), what)
            XCTAssertNil(try store.readPage(index: 1), what)
            store.simulateCrashForTests()
        }
    }

    /// Until then, only the log has the confirmed writes for certain, and the next open does not read a kept one.
    func testTheLogIsNotSetAsideBeforeTheDataFileIsSynced() throws {
        let files = try confirmedWrites([0...0, 1...1])
        let damaged = Data(try XCTUnwrap(files["app.wal"]).dropLast())
        try place(files, log: damaged)
        PageStore._setReplayFsyncFailureForTests(true)
        XCTAssertThrowsError(try open())
        XCTAssertEqual(try Data(contentsOf: log), damaged)
        XCTAssertEqual(try keptLogs(), [:])
    }

    /// A `DurabilityManager` can be created before the store has the lock. The owner can set the log aside in between, and
    /// then close.
    func testARecoveryDoesNotWriteToALogThatWasSetAside() throws {
        let files = try confirmedWrites([0...0])
        let full = try XCTUnwrap(files["app.wal"])
        let manager = try DurabilityManager(walURL: log)
        defer { try? manager.close() }
        try FileManager.default.moveItem(at: log, to: tempDir.appendingPathComponent("app.wal-kept-1"))

        XCTAssertEqual(try manager.readForRecovery().entries, [])
        try manager.appendCommit(transactionID: UUID())
        XCTAssertEqual(try keptLogs(), ["app.wal-kept-1": full])
        XCTAssertEqual(try Data(contentsOf: log).count, shortEntry)
    }

    // MARK: - Entries without a commit

    /// No sync covered what the dead process wrote. After a failed sync the system may drop it, whatever a later sync
    /// reports, and then it must not lie in front of a confirmed page.
    func testWhatADeadProcessLeftInTheLogDoesNotCountAsSynced() throws {
        try storeWithWaitingPages(1...1, isCheckpointed: true).simulateCrashForTests()
        do {
            let store = try open()
            try store.writePageUnsynchronized(index: 1, plaintext: page(2))
            DurabilityManager._setSyncFailureForTests(true)
            XCTAssertThrowsError(try store.synchronize())
            let unsynced = try Data(contentsOf: log).count
            DurabilityManager._setSyncFailureForTests(false)
            try store.synchronize()
            store.simulateCrashForTests()
            try Data(contentsOf: log).replacing(0..<unsynced).write(to: log)

            let reopened = try open()
            defer { reopened.close() }
            XCTAssertEqual(try reopened.readPage(index: 0), page(0))
            XCTAssertEqual(try reopened.readPage(index: 1), page(2))
        } catch { XCTFail("\(error)") }
    }

    /// The owner of the store is alive and will still commit them.
    func testARefusedOpenLeavesTheWaitingEntriesOfTheOwnerAlone() throws {
        let owner = try storeWithWaitingPages(1...1, isCheckpointed: true)
        let before = try Data(contentsOf: log)
        XCTAssertEqual(before.count, shortEntry + pageEntry)
        XCTAssertThrowsError(try open()) { error in
            guard case BlazeDBError.concurrentProcessAccessNotSupported = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: log), before, "the refused open changed the log")

        try owner.synchronize()
        owner.simulateCrashForTests()
        let reopened = try open()
        defer { reopened.close() }
        XCTAssertEqual(try reopened.readPage(index: 1), page(1))
    }

    // MARK: - Helpers

    private func open() throws -> PageStore { try PageStore(fileURL: file, key: key, walMode: .unified) }

    /// Fills the page, because the encrypted page of a short text ends with zeros anyway.
    private func page(_ number: Int) -> Data { Data((0..<block - 37).map { UInt8(($0 + number) % 250 + 1) }) }

    /// Page 0 is confirmed, and the log has its commit unless there was a checkpoint. The pages in `waiting` are in the
    /// log without a commit.
    private func storeWithWaitingPages(_ waiting: ClosedRange<Int>, isCheckpointed: Bool) throws -> PageStore {
        try place([:], log: Data())
        let store = try open()
        try store.writePage(index: 0, plaintext: page(0))
        if isCheckpointed { try store.checkpoint() }
        for index in waiting { try store.writePageUnsynchronized(index: index, plaintext: page(index)) }
        return store
    }

    /// The files after a crash behind these writes. Every range of pages is one confirmed write; the pages in `waiting`
    /// are in the log without a commit.
    private func confirmedWrites(_ writes: [ClosedRange<Int>], waiting: ClosedRange<Int>? = nil) throws -> [String: Data] {
        try place([:], log: Data())
        let store = try open()
        for pages in writes {
            for index in pages { try store.writePageUnsynchronized(index: index, plaintext: page(index)) }
            try store.synchronize()
        }
        if let waiting {
            for index in waiting { try store.writePageUnsynchronized(index: index, plaintext: page(index)) }
        }
        store.simulateCrashForTests()
        return try contents()
    }

    /// Nothing that was written to the data file had reached the disk.
    private func withEmptyDataFile(_ files: [String: Data]) -> [String: Data] {
        var files = files
        files["app.blazedb"] = Data()
        return files
    }

    private func assertOpensWithEveryPartOfTheLastEntry(waiting: ClosedRange<Int>) throws {
        for isCheckpointed in [false, true] {
            try storeWithWaitingPages(waiting, isCheckpointed: isCheckpointed).simulateCrashForTests()
            let files = try contents()
            let full = try XCTUnwrap(files["app.wal"])
            let start = full.count - pageEntry
            var logs = [1, 40, 41, 81, 82, 100, block, pageEntry - 1].map { ("\($0) bytes", Data(full.prefix(start + $0))) }
            logs.append(("second half zeros", full.replacing((start + pageEntry / 2)..<full.count)))
            logs.append(("all zeros", full.replacing(start..<full.count)))
            for (what, damaged) in logs {
                assertOpensWithoutTheEnd(files, log: damaged, missing: waiting,
                                         "\(isCheckpointed ? "no commit" : "a commit") in front, last entry: \(what)")
            }
        }
    }

    /// The store opens with the `confirmed` pages and without the `missing` ones, and what is written next survives another
    /// crash. With `keepsLog`, the first open sets the damaged log aside, and the second one has nothing to set aside.
    private func assertOpensWithoutTheEnd(
        _ files: [String: Data], log damaged: Data, confirmed: ClosedRange<Int> = 0...0, missing: ClosedRange<Int>,
        keepsLog: Bool = false, _ what: String
    ) {
        do {
            try place(files, log: damaged)
            let store = try open()
            for index in confirmed { XCTAssertEqual(try store.readPage(index: index), page(index), what) }
            for index in missing { XCTAssertNil(try store.readPage(index: index), what) }
            try store.writePage(index: 1, plaintext: page(9))
            store.simulateCrashForTests()
            let reopened = try open()
            defer { reopened.close() }
            XCTAssertEqual(try reopened.readPage(index: 0), page(0), what)
            XCTAssertEqual(try reopened.readPage(index: 1), page(9), what)
            if keepsLog { XCTAssertEqual(try keptLogs(), ["app.wal-kept-1": damaged], what) }
        } catch { XCTFail("\(what): \(error)") }
    }

    /// Every open is refused, not only the first. With `asLostWrites`, the error is the one for confirmed writes that
    /// may be missing, and it names the log.
    private func assertIsRefused(
        _ files: [String: Data], log damaged: Data, asLostWrites: Bool = false, _ what: String
    ) {
        do {
            try place(files, log: damaged)
            for _ in 1...2 {
                XCTAssertThrowsError(try open(), what) { error in
                    if asLostWrites {
                        guard case BlazeDBError.corruptedData(let location, let reason) = error else {
                            return XCTFail("\(what): \(error)")
                        }
                        XCTAssertEqual(location, log.path, what)
                        XCTAssertTrue(reason.contains("confirmed"), "\(what): \(reason)")
                    } else {
                        guard case WALError.midLogCorruption = error else { return XCTFail("\(what): \(error)") }
                    }
                }
                XCTAssertEqual(try Data(contentsOf: log), damaged, "\(what): the refused open changed the log")
            }
            XCTAssertEqual(try keptLogs(), [:], what)
        } catch { XCTFail("\(what): \(error)") }
    }

    private func keptLogs() throws -> [String: Data] {
        try contents().filter { $0.key.contains(".wal-kept-") }
    }

    private func contents() throws -> [String: Data] {
        try FileManager.default.contentsOfDirectory(atPath: tempDir.path).reduce(into: [:]) {
            $0[$1] = try Data(contentsOf: tempDir.appendingPathComponent($1))
        }
    }

    private func place(_ files: [String: Data], log: Data) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: tempDir.path) {
            try FileManager.default.removeItem(at: tempDir.appendingPathComponent(name))
        }
        for (name, data) in files { try (name == "app.wal" ? log : data).write(to: tempDir.appendingPathComponent(name)) }
    }
}

private extension Data {
    /// The same bytes with `bytes` in place of `range`, or zeros of the same length.
    func replacing(_ range: Range<Int>, with bytes: Data? = nil) -> Data {
        var copy = Data(self)
        copy.replaceSubrange(range, with: bytes ?? Data(count: range.count))
        return copy
    }
}
