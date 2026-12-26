import Foundation
import XCTest
#if canImport(Combine)
import Combine
#endif
@testable import BlazeDBCore

/// Live queries end up showing what is stored, whatever transactions, rollbacks, starts and stops did meanwhile.
final class LiveQueryRollbackTests: XCTestCase {
    private struct Note: BlazeStorable {
        var id = UUID()
        var title: String
    }

    /// A live query and the last result it delivered. Used on the main thread, except for `query`.
    private final class Screen: @unchecked Sendable {
        let query: BlazeLiveQuery<Note>
        private(set) var titles: Set<String>?
        private(set) var deliveries = 0
        init(_ db: BlazeDBClient, sortBy: String? = nil, then: @escaping () -> Void = {}) {
            query = BlazeLiveQuery<Note>(db: db, sortBy: sortBy)
            query.onResults = { [weak self] result in
                self?.titles = (try? result.get()).map { Set($0.map(\.title)) }
                self?.deliveries += 1
                then()
            }
        }
    }

    private var tempDir: URL!
    private var db: BlazeDBClient!

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("live-stress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try BlazeDBClient(name: "live-stress", fileURL: tempDir.appendingPathComponent("db.blazedb"), password: "Live-Stress-2026!")
    }

    override func tearDown() {
        try? db?.close()
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func pump(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    }

    private func stored() throws -> Set<String> {
        Set(try db.fetchAll(Note.self).map(\.title))
    }

    /// The refresh after a rollback runs while the next transaction hides every note, so sorting by the title fails.
    /// That transaction is rolled back too, and the error has to go away again.
    func testAnErrorFromTheNextTransactionDoesNotStay() throws {
        _ = try db.insert(BlazeDataRecord(["name": .string("no title")]))
        let kept = Note(title: "kept")
        _ = try db.put(kept)
        pump(0.2)
        let screen = Screen(db, sortBy: "title")
        screen.query.start()
        try db.beginTransaction()
        _ = try db.put(Note(title: "gone"))
        screen.query.refresh()
        XCTAssertEqual(screen.titles, ["kept", "gone"])
        try db.rollbackTransaction()
        try db.beginTransaction()
        try db.delete(id: kept.id)
        pump(0.2)
        XCTAssertNil(screen.titles, "the refresh has to fail in this transaction, or the test shows nothing")
        try db.rollbackTransaction()
        pump(0.3)
        XCTAssertEqual(screen.titles, ["kept"])
        screen.query.stop()
    }

    private func rollBackAWrite(title: String? = "never stored") {
        guard (try? db.beginTransaction()) != nil else { return }
        if let title { _ = try? db.put(Note(title: title)) }
        try? db.rollbackTransaction()
    }

    /// Runs the refresh on another thread and returns when it has read. Its result still waits for the main thread.
    private func refreshInBackground(_ screen: Screen) {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            screen.query.refresh()
            done.signal()
        }
        done.wait()
    }

    // MARK: - Rows that were taken back do not stay

    /// The older result is shown last. The query was refreshed after the rollback, but it does not show that.
    func testAResultThatWaitedForTheMainThreadIsReplacedAfterTheRollback() throws {
        let screen = Screen(db)
        screen.query.start()
        try db.beginTransaction()
        _ = try db.put(Note(title: "gone"))
        refreshInBackground(screen)
        try db.rollbackTransaction()
        screen.query.refresh()
        XCTAssertEqual(screen.titles, [])
        pump(0.4)
        XCTAssertEqual(screen.titles, [])
        XCTAssertEqual(screen.deliveries, 4, "started, refreshed, the waiting result, and once more for the rollback")
        screen.query.stop()
    }

    /// The failed batch takes "first" back, and the rollback of the transaction in it restores it.
    func testARowThatTheRollbackBringsBackIsShown() async throws {
        struct Forced: Error {}
        let db = self.db!
        let screen = Screen(db)
        await MainActor.run { screen.query.start() }
        db.createTrigger(name: "rejects", event: .beforeInsert) { record, _ in
            if record.storage["title"]?.stringValue == "rejected" { throw Forced() }
        }
        db.createTrigger(name: "begins", event: .afterInsert) { [weak db] _, _ in
            db?.unregisterTrigger(name: "begins")
            try db?.beginTransaction()
        }
        let batch = try ["first", "rejected"].map { (id: UUID(), record: try Note(title: $0).toBlazeRecord()) }
        do {
            _ = try await db.upsertMany(batch)
            XCTFail("the second record must be rejected")
        } catch is Forced {}
        try db.rollbackTransaction()
        try await Task.sleep(nanoseconds: 400_000_000)
        let expected = try await db.fetchAll(Note.self).map(\.title)
        XCTAssertEqual(expected, ["first"])
        let shown = await MainActor.run { screen.titles }
        XCTAssertEqual(shown, ["first"])
        await MainActor.run { screen.query.stop() }
    }

    /// The closure that picks the records begins a transaction after the first record was changed.
    func testAChangeMadeBeforeTheTransactionIsShownAfterItsRollback() throws {
        for title in ["one", "two"] { _ = try db.put(Note(title: title)) }
        pump(0.2)
        for rollsBackInside in [true, false] {
            let screen = Screen(db)
            screen.query.start()
            let db = self.db!
            let title = "changed \(rollsBackInside)"
            var calls = 0
            _ = try db.updateMany(where: { _ in
                calls += 1
                guard calls == 2 else { return calls == 1 }
                do {
                    try db.beginTransaction()
                    if rollsBackInside { try db.rollbackTransaction() }
                } catch { XCTFail("\(error)") }
                return false
            }, set: ["title": .string(title)])
            if !rollsBackInside { try db.rollbackTransaction() }
            pump(0.4)
            let expected = try stored()
            XCTAssertTrue(expected.contains(title))
            XCTAssertEqual(screen.titles, expected)
            screen.query.stop()
        }
    }

    /// The handler ignores the error and keeps the rows it got before, which the rollback took back.
    func testAFailedRefreshAfterTheRollbackDoesNotPreventTheNextOne() throws {
        let db = self.db!
        _ = try db.put(Note(title: "kept"))
        pump(0.2)
        let query = BlazeLiveQuery<Note>(db: db)
        var titles: Set<String> = []
        var failures = 0
        query.onResults = { result in
            switch result {
            case .success(let rows): titles = Set(rows.map(\.title))
            case .failure: failures += 1
            }
        }
        query.start()
        try db.beginTransaction()
        _ = try db.put(Note(title: "gone"))
        query.refresh()
        XCTAssertEqual(titles, ["kept", "gone"])
        try db.rollbackTransaction()

        // A closed collection, as the refresh meets it while vacuum() replaces the file.
        let other = try BlazeDBClient(name: "closed", fileURL: tempDir.appendingPathComponent("closed.blazedb"), password: "Live-Stress-2026!")
        let closed = other.collection
        try other.close()
        let open = db.collection
        db.collection = closed
        query.refresh()
        db.collection = open
        XCTAssertEqual(failures, 1)
        pump(0.4)
        XCTAssertEqual(titles, ["kept"])
        query.stop()
    }

    /// The transaction begins and ends while the query reads, so it is open neither before nor after.
    func testAResultCanBeStaleWhenATransactionCameAndWentDuringTheRead() {
        let rows = UncommittedRows()
        let reads = UncommittedReads()
        let read = reads.begin(rows)
        rows.begin()
        rows.end()
        read.end()
        read.show()
        XCTAssertTrue(reads.takeStale())

        let next = reads.begin(rows)
        next.end()
        next.show()
        XCTAssertFalse(reads.takeStale())
    }

    /// The rollback asks while the query still reads. It has shown nothing yet, but it will.
    func testAResultCanBeStaleUntilARunningReadIsShown() {
        let rows = UncommittedRows()
        let reads = UncommittedReads()
        let read = reads.begin(rows)
        XCTAssertTrue(reads.takeStale())
        read.end()
        XCTAssertTrue(reads.takeStale())
        read.drop()
        XCTAssertFalse(reads.takeStale())
    }

    // MARK: - A rollback in the handler does not start a loop

    func testHandlersThatRollBackAreCalledOnce() throws {
        let screens = (0..<2).map { _ in Screen(db) { [unowned self] in rollBackAWrite() } }
        screens.forEach { $0.query.start() }
        pump(0.5)
        XCTAssertEqual(screens.map(\.deliveries), [1, 1])
        _ = try db.put(Note(title: "kept"))
        pump(0.5)
        XCTAssertEqual(screens.map(\.deliveries), [2, 2])
        XCTAssertEqual(screens.map(\.titles), [["kept"], ["kept"]])
        screens.forEach { $0.query.stop() }
    }

    /// After the rollback no record has the field to sort by, so the query fails from then on. Its handler rolls back
    /// a transaction for each error.
    func testAHandlerThatRollsBackAfterAnErrorIsNotCalledForever() throws {
        let db = self.db!
        _ = try db.insert(BlazeDataRecord(["name": .string("no title")]))
        pump(0.2)
        let query = BlazeLiveQuery<Note>(db: db, sortBy: "title")
        var titles: [String] = [], errors = 0, inTransaction = true
        query.onResults = { [unowned self] result in
            switch result {
            case .success(let rows): titles = rows.map(\.title)
            case .failure:
                errors += 1
                if !inTransaction { rollBackAWrite(title: nil) }
            }
        }
        query.start()
        try db.beginTransaction()
        _ = try db.put(Note(title: "gone"))
        query.refresh()
        XCTAssertEqual(titles, ["gone"])
        inTransaction = false
        try db.rollbackTransaction()
        pump(0.4)
        let after = errors
        XCTAssertGreaterThan(after, 0, "the query has to fail")
        pump(0.4)
        XCTAssertEqual(errors, after)
        query.stop()
    }

    /// The handler refreshes its query while its own transaction is open: that has to be undone, once.
    func testARefreshInsideTheTransactionIsUndoneOnce() throws {
        let screen = Screen(db)
        screen.query.start()
        try db.beginTransaction()
        _ = try db.put(Note(title: "gone"))
        screen.query.refresh()
        XCTAssertEqual(screen.titles, ["gone"])
        try db.rollbackTransaction()
        pump(0.4)
        XCTAssertEqual(screen.titles, [])
        XCTAssertEqual(screen.deliveries, 3)
        screen.query.stop()
    }

    #if canImport(SwiftUI) && canImport(Combine) && !BLAZEDB_LINUX_CORE
    /// The same for the two observers behind the SwiftUI property wrappers.
    @MainActor
    func testSwiftUIObserversRefreshOnlyForWhatTheyShow() throws {
        let observer = BlazeQueryObserver(db: db, filters: [], sortField: nil, sortDescending: false, limitCount: nil)
        var published = 0
        let looping = observer.$results.dropFirst().sink { [unowned self] _ in
            published += 1
            rollBackAWrite()
        }
        pump(0.6)
        XCTAssertEqual(published, 1)
        looping.cancel()

        try db.beginTransaction()
        _ = try db.put(Note(title: "gone"))
        observer.refresh()
        pump(0.2)
        XCTAssertEqual(observer.results.count, 1)
        try db.rollbackTransaction()
        pump(0.4)
        XCTAssertEqual(observer.results.count, 0)
    }

    /// The same query as in `testAHandlerThatRollsBackAfterAnErrorIsNotCalledForever`.
    @MainActor
    func testASwiftUIObserverWhoseErrorsRollBackIsNotRefreshedForever() throws {
        _ = try db.insert(BlazeDataRecord(["name": .string("no title")]))
        pump(0.2)
        let observer = BlazeQueryObserver(db: db, filters: [], sortField: "title", sortDescending: false, limitCount: nil)
        pump(0.2)
        try db.beginTransaction()
        _ = try db.put(Note(title: "gone"))
        observer.refresh()
        pump(0.2)
        XCTAssertEqual(observer.results.count, 2)
        var errors = 0
        let looping = observer.$error.dropFirst().sink { [unowned self] error in
            guard error != nil else { return }
            errors += 1
            rollBackAWrite(title: nil)
        }
        try db.rollbackTransaction()
        pump(0.4)
        let after = errors
        XCTAssertGreaterThan(after, 0, "the query has to fail")
        pump(0.4)
        XCTAssertEqual(errors, after)
        looping.cancel()
    }
    #endif

    // MARK: - Everything at once

    /// One thread runs transactions that end in a commit, a rollback, or a rollback to a savepoint. Another writes
    /// single records, which then belong to whichever transaction is open. The main thread refreshes the queries,
    /// and stops and starts them, at any moment in between.
    func testLiveQueriesShowWhatIsStoredAfterConcurrentTransactions() throws {
        nonisolated(unsafe) let db = self.db!
        let screens = (0..<4).map { _ in Screen(db) }
        screens.forEach { $0.query.start() }
        for round in 0..<rounds {
            let end = Date().addingTimeInterval(0.35)
            let group = DispatchGroup()
            DispatchQueue.global().async(group: group) {
                var n = 0
                while Date() < end {
                    n += 1
                    guard (try? db.beginTransaction()) != nil else { continue }
                    _ = try? db.put(Note(title: "t\(round)-\(n)"))
                    if n % 3 == 1 { _ = try? db.savepoint("s") }
                    _ = try? db.put(Note(title: "u\(round)-\(n)"))
                    switch n % 3 {
                    case 0: _ = try? db.commitTransaction()
                    case 1:
                        _ = try? db.rollbackToSavepoint("s")
                        _ = try? db.commitTransaction()
                    default: _ = try? db.rollbackTransaction()
                    }
                }
            }
            DispatchQueue.global().async(group: group) {
                var n = 0
                while Date() < end {
                    n += 1
                    _ = try? db.put(Note(title: "w\(round)-\(n)"))
                    Thread.sleep(forTimeInterval: 0.002)
                }
            }
            var step = round
            while Date() < end {
                step += 1
                let screen = screens[step % screens.count]
                switch step % 5 {
                case 0: screen.query.stop()
                case 1, 2: screen.query.start()
                case 3: DispatchQueue.global().async(group: group) { screen.query.refresh() }
                default: screen.query.refresh()
                }
                pump(0.003)
            }
            group.wait()
            screens.forEach { $0.query.start() }
            // Deliver what is still waiting. It would refresh every query after the rollback below, needed or not.
            pump(0.2)
            // Three queries read the open transaction, one of them on another thread and then again after the
            // rollback. The fourth shows an older result. No change follows the rollback.
            try db.beginTransaction()
            _ = try db.put(Note(title: "gone\(round)"))
            screens[round % 4].query.start()
            screens[(round + 1) % 4].query.refresh()
            refreshInBackground(screens[(round + 2) % 4])
            try db.rollbackTransaction()
            screens[(round + 2) % 4].query.refresh()
            pump(0.25)

            let expected = try stored()
            for (n, screen) in screens.enumerated() {
                XCTAssertEqual(screen.titles?.subtracting(expected), [], "round \(round), query \(n) shows rows that are not stored")
                XCTAssertEqual(screen.titles.map { expected.subtracting($0) }, [], "round \(round), query \(n) misses rows")
            }
        }
        // Nothing changes any more, so nothing may be delivered any more.
        let before = screens.map(\.deliveries)
        pump(0.3)
        XCTAssertEqual(screens.map(\.deliveries), before)
        screens.forEach { $0.query.stop() }
    }

    private var rounds: Int { Int(ProcessInfo.processInfo.environment["LIVE_STRESS_ROUNDS"] ?? "") ?? 3 }
}
