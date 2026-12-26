import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import BlazeDBCore

/// In the unified mode, a crash can leave an unfinished end in the log. Nothing in it was confirmed, so the store has to
/// open with everything before it. Damage in front of intact entries is still refused.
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

    // MARK: - Damage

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

    /// The store opens with page 0 and without the `missing` ones, and what is written next survives another crash.
    private func assertOpensWithoutTheEnd(
        _ files: [String: Data], log damaged: Data, missing: ClosedRange<Int>, _ what: String
    ) {
        do {
            try place(files, log: damaged)
            let store = try open()
            XCTAssertEqual(try store.readPage(index: 0), page(0), what)
            for index in missing { XCTAssertNil(try store.readPage(index: index), what) }
            try store.writePage(index: 1, plaintext: page(9))
            store.simulateCrashForTests()
            let reopened = try open()
            defer { reopened.close() }
            XCTAssertEqual(try reopened.readPage(index: 0), page(0), what)
            XCTAssertEqual(try reopened.readPage(index: 1), page(9), what)
        } catch { XCTFail("\(what): \(error)") }
    }

    private func assertIsRefused(_ files: [String: Data], log damaged: Data, _ what: String) {
        do {
            try place(files, log: damaged)
            XCTAssertThrowsError(try open(), what) { error in
                guard case WALError.midLogCorruption = error else { return XCTFail("\(what): \(error)") }
            }
            XCTAssertEqual(try Data(contentsOf: log), damaged, "\(what): the refused open changed the log")
        } catch { XCTFail("\(what): \(error)") }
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
