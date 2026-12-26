import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import BlazeDBCore

/// Two `MVCCTransaction`s are open on one `PageStore`. How one of them ends must not change what the other one saves,
/// and nothing of an open or rolled back transaction may reach the disk.
///
/// Every test runs with small records and with records of several pages, except the four that call `check`.
final class MVCCRollbackIsolationTests: XCTestCase {
    private struct Stop: Error {}

    // MARK: - The other transaction is rolled back

    func testCommitAfterOtherRollbackLegacyWAL() throws { try check(walMode: .legacy, rollBackOther: true) }
    func testCommitAfterOtherRollbackUnifiedWAL() throws { try check(walMode: .unified, rollBackOther: true) }
    func testCommitWithoutRollbackLegacyWAL() throws { try check(walMode: .legacy, rollBackOther: false) }
    func testCommitWithoutRollbackUnifiedWAL() throws { try check(walMode: .unified, rollBackOther: false) }

    private func check(walMode: WALMode, rollBackOther: Bool) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try PageStore(
            fileURL: dir.appendingPathComponent("test.db"), key: SymmetricKey(size: .bits256), walMode: walMode)
        defer { store.close() }

        let versions = VersionManager()
        let a = MVCCTransaction(versionManager: versions, pageStore: store)
        let b = MVCCTransaction(versionManager: versions, pageStore: store)
        let id = UUID()
        let pagesA = try a.write(recordID: UUID(), record: BlazeDataRecord(["n": .int(1)]))
        let pagesB = try b.write(recordID: id, record: BlazeDataRecord(["n": .int(2)]))
        if rollBackOther { try a.rollback() }
        XCTAssertNoThrow(try b.commit(), "commit() of b threw")

        let reader = MVCCTransaction(versionManager: versions, pageStore: store)
        do {
            let record = try reader.read(recordID: id)
            XCTAssertEqual(record?.storage["n"], .int(2), "pages a: \(pagesA), b: \(pagesB)")
        } catch {
            XCTFail("reading b's record threw \(String(reflecting: error)): \(error.localizedDescription); pages a: \(pagesA), b: \(pagesB)")
        }
        withExtendedLifetime(a) {}  // a stays open until here: its deinit rolls back
    }

    func testCommitAfterOtherRollbackInBothSizes() throws { try commitOneOfTwo(rollBackOther: true) }
    func testCommitWithoutRollbackInBothSizes() throws { try commitOneOfTwo(rollBackOther: false) }

    private func commitOneOfTwo(rollBackOther: Bool) throws {
        try each { db in
            let a = db.begin(), b = db.begin(), id = UUID()
            try db.write(1, in: a)
            try db.write(2, to: id, in: b)
            if rollBackOther { try a.rollback() }
            XCTAssertNoThrow(try b.commit(), db.label)
            db.assertRecord(id, is: 2)
            withExtendedLifetime(a) {}  // a stays open until here: its deinit rolls back
        }
    }

    func testCommitAfterTheOtherWasOnlyLetGo() throws {
        try each { db in
            let b = db.begin(), id = UUID()
            do {
                let a = db.begin()
                try db.write(2, to: id, in: b)
                try db.write(1, in: a)
            }
            XCTAssertNoThrow(try b.commit(), db.label)
            db.assertRecord(id, is: 2)
        }
    }

    func testCommitAfterTheOtherEndedInAWriteConflict() throws {
        try each { db in
            let shared = UUID(), id = UUID(), b: MVCCTransaction
            do {
                let loser = db.begin(), winner = db.begin()
                try db.write(5, to: shared, in: winner)
                try winner.commit()
                b = db.begin()
                try db.write(1, in: loser)
                try db.write(2, to: id, in: b)
                XCTAssertThrowsError(try db.write(6, to: shared, in: loser), "\(db.label): no conflict")
            }
            XCTAssertNoThrow(try b.commit(), db.label)
            db.assertRecord(id, is: 2)
            db.assertRecord(shared, is: 5)
        }
    }

    func testCommitAfterTheOperationOfTheOtherThrewOnAnotherThread() throws {
        try each { db in
            let id = UUID(), ended = DispatchSemaphore(value: 0)
            nonisolated(unsafe) let shared = db
            nonisolated(unsafe) var stopped = false
            try RetryableTransaction(versionManager: db.versions, pageStore: db.store).execute { b in
                try db.write(2, to: id, in: b)
                Thread.detachNewThread {
                    do {
                        try RetryableTransaction(versionManager: shared.versions, pageStore: shared.store).execute { a in
                            try shared.write(1, in: a)
                            throw Stop()
                        }
                    } catch { stopped = error is Stop }
                    ended.signal()
                }
                ended.wait()
                XCTAssertNoThrow(try b.commit(), db.label)
            }
            XCTAssertTrue(stopped, db.label)
            db.assertRecord(id, is: 2)
        }
    }

    func testUpdateOfAConfirmedRecordAfterOtherRollback() throws {
        try each { db in
            let id = UUID()
            try db.commit(7, to: id)
            let a = db.begin(), b = db.begin()
            try db.write(8, to: id, in: b)
            try db.write(1, in: a)
            try a.rollback()
            XCTAssertNoThrow(try b.commit(), db.label)
            db.assertRecord(id, is: 8)
        }
    }

    func testPageThatWaitsWithoutATransactionSurvivesARollback() throws {
        try each { db in
            let a = db.begin(), waiting = Data("waiting".utf8)
            try db.write(1, in: a)
            let page = try db.store.nextAvailablePageIndex() + 3
            try db.store.writePageUnsynchronized(index: page, plaintext: waiting)
            try a.rollback()
            try db.store.synchronize()
            XCTAssertEqual(try db.store.readPage(index: page), waiting, db.label)
            try db.reopen()
            XCTAssertEqual(try db.store.readPage(index: page), waiting, "\(db.label), after a crash")
        }
    }

    // MARK: - What reaches the disk

    func testRolledBackPagesDoNotComeBackWithALaterCommit() throws {
        try each { db in
            let a = db.begin(), id = UUID()
            let pages = try db.write(1, in: a)
            try a.rollback()
            try db.commit(2, to: id)
            try db.reopen()
            db.assertEmpty(pages)
            db.assertRecord(id, is: 2)
        }
    }

    func testNothingOfAnOpenTransactionIsSavedByOtherWrites() throws {
        let writes: [(name: String, run: (Database) throws -> Void)] = [
            ("commit()", { try $0.commit(2, to: UUID()) }),
            ("synchronize()", { try $0.store.synchronize() }),
            ("writePage", { try $0.store.writePage(index: $0.store.nextAvailablePageIndex(), plaintext: Data("other".utf8)) }),
            ("checkpoint()", { try $0.store.checkpoint() }),
        ]
        for write in writes {
            for closing in [false, true] {
                try each { db in
                    let a = db.begin()
                    let pages = try db.write(1, in: a)
                    try write.run(db)
                    try db.reopen(closing: closing)
                    db.assertEmpty(pages, "\(write.name), then \(closing ? "close()" : "a crash")")
                    withExtendedLifetime(a) {}
                }
            }
        }
    }

    func testFailedCommitThatIsRolledBackStaysAway() throws {
        for closing in [false, true] {
            try each { db in
                let a = db.begin(), b = db.begin(), id = UUID()
                let pages = try db.write(1, in: a)
                try db.write(2, to: id, in: b)
                db.assertCommitFails(a)
                try b.commit()
                try a.rollback()
                try db.reopen(closing: closing)
                db.assertEmpty(pages, "After \(closing ? "close()" : "a crash")")
                db.assertRecord(id, is: 2)
            }
        }
    }

    func testFailedCommitCanBeRepeated() throws {
        try each { db in
            let a = db.begin(), b = db.begin(), first = UUID(), second = UUID()
            try db.write(1, to: first, in: a)
            try db.write(2, to: second, in: b)
            db.assertCommitFails(a)
            try b.commit()
            XCTAssertNoThrow(try a.commit(), db.label)
            try db.reopen()
            db.assertRecord(first, is: 1)
            db.assertRecord(second, is: 2)
        }
    }

    /// The log has the pages by then. A commit that throws could still be rolled back, and would come back later.
    func testCommitCountsWhenTheDataFileCannotBeWritten() throws {
        defer { PageStore.mainFileWriteForTests = nil }
        for closing in [false, true] {
            try each { db in
                let a = db.begin(), id = UUID()
                try db.write(1, to: id, in: a)
                PageStore.mainFileWriteForTests = { throw Stop() }
                XCTAssertNoThrow(try a.commit(), db.label)
                db.assertRecord(id, is: 1)
                PageStore.mainFileWriteForTests = nil
                // The store tries the data file again here.
                try db.store.writePage(index: db.store.nextAvailablePageIndex(), plaintext: Data("other".utf8))
                db.assertRecord(id, is: 1)
                try db.reopen(closing: closing)
                db.assertRecord(id, is: 1)
            }
        }
    }

    func testTwoOpenTransactionsGetDifferentPages() throws {
        try each([.legacy, .unified, nil]) { db in
            let a = db.begin(), b = db.begin(), ids = [UUID(), UUID(), UUID()]
            let pages = try db.write(0, to: ids[0], in: a) + db.write(1, to: ids[1], in: b) + db.write(2, to: ids[2], in: a)
            XCTAssertEqual(Set(pages).count, pages.count, "\(db.label): \(pages)")
            try b.commit()
            try a.commit()
            try db.reopen(closing: true)
            for (n, id) in ids.enumerated() { db.assertRecord(id, is: n) }
        }
    }

    // MARK: - Helpers

    /// Runs `body` on a new store for each log mode (nil is a store without a log) and record size.
    private func each(_ modes: [WALMode?] = [.legacy, .unified], _ body: (Database) throws -> Void) throws {
        for mode in modes {
            for textLength in [10, 10_000] {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mvcc-isolation-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: dir) }
                let db = try Database(url: dir.appendingPathComponent("test.db"), mode: mode, textLength: textLength)
                defer { db.store.close() }
                do { try body(db) } catch { XCTFail("\(db.label): \(error)") }
            }
        }
    }

    /// A store that can be opened again. The versions stay, so they still name the pages of every committed record.
    private final class Database {
        let label: String
        let versions = VersionManager()
        private(set) var store: PageStore
        private let url: URL, mode: WALMode?, textLength: Int
        private let key = SymmetricKey(size: .bits256)

        init(url: URL, mode: WALMode?, textLength: Int) throws {
            label = "\(mode.map { "\($0)" } ?? "no log"), text of \(textLength)"
            (self.url, self.mode, self.textLength) = (url, mode, textLength)
            store = try PageStore(fileURL: url, key: key, enableWAL: mode != nil, walMode: mode ?? .legacy)
        }

        func begin() -> MVCCTransaction { MVCCTransaction(versionManager: versions, pageStore: store) }

        private func record(_ n: Int) -> BlazeDataRecord {
            BlazeDataRecord(["n": .int(n), "text": .string(String(repeating: "x", count: textLength))])
        }

        @discardableResult
        func write(_ n: Int, to id: UUID = UUID(), in transaction: MVCCTransaction) throws -> [Int] {
            let pages = try transaction.write(recordID: id, record: record(n))
            XCTAssertEqual(pages.count, textLength > 4096 ? 3 : 1, "\(label): pages of one record")
            return pages
        }

        func commit(_ n: Int, to id: UUID) throws {
            let transaction = begin()
            try write(n, to: id, in: transaction)
            try transaction.commit()
        }

        /// The log cannot be synced during this commit.
        func assertCommitFails(_ transaction: MVCCTransaction, line: UInt = #line) {
            if mode == .legacy { WriteAheadLog.syncsToFailForTests = 1 } else { DurabilityManager._setSyncFailureForTests(true) }
            defer {
                WriteAheadLog.syncsToFailForTests = 0
                DurabilityManager._setSyncFailureForTests(false)
            }
            XCTAssertThrowsError(try transaction.commit(), label, line: line)
        }

        /// Kills the process, or closes the store, and opens the files again.
        func reopen(closing: Bool = false) throws {
            if closing { store.close() } else { store.simulateCrashForTests() }
            store = try PageStore(fileURL: url, key: key, enableWAL: mode != nil, walMode: mode ?? .legacy)
        }

        func assertRecord(_ id: UUID, is n: Int, line: UInt = #line) {
            do {
                let found = try begin().read(recordID: id)
                XCTAssertTrue(found == record(n), "\(label): found \(found?.storage["n"].map { "\($0)" } ?? "nothing")", line: line)
            } catch { XCTFail("\(label): \(error)", line: line) }
        }

        /// Call it after `reopen`, which writes everything that was committed to the data file.
        func assertEmpty(_ pages: [Int], _ message: String = "", line: UInt = #line) {
            do {
                let file = try Data(contentsOf: url)
                let used = pages.filter { file.dropFirst($0 * 4096).prefix(4096).contains { $0 != 0 } }
                XCTAssertEqual(used, [], "\(label): pages in the data file. \(message)", line: line)
            } catch { XCTFail("\(label): \(error)", line: line) }
        }
    }
}
