import Foundation
import XCTest
@testable import BlazeDBCore

/// Changes wait for the main queue. In a command line tool, or while the main thread is busy, it does not run: these tests
/// write on the main thread and let it run only where they say so.
final class PendingChangesMemoryTests: XCTestCase {
    private var tempDir: URL!
    private var savedPBKDF2IterationsOverride: Int?
    private var db: BlazeDBClient!
    private let manager = ChangeNotificationManager.shared

    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [UUID] = []
        func add(_ changes: [DatabaseChange], of name: String) {
            lock.lock()
            defer { lock.unlock() }
            for change in changes where change.collectionName == name {
                switch change.type {
                case .insert(let id), .update(let id), .delete(let id): ids.append(id)
                default: break
                }
            }
        }
        var all: [UUID] { lock.lock(); defer { lock.unlock() }; return ids }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedPBKDF2IterationsOverride = KeyManager.currentTestPBKDF2IterationsOverride()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("pending-changes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try BlazeDBClient(name: "pending", fileURL: tempDir.appendingPathComponent("db.blazedb"), password: "Pending-Test-2026!")
        letMainQueueRun()       // what other tests left behind
    }

    override func tearDown() {
        try? db?.close()
        letMainQueueRun()
        KeyManager.setTestPBKDF2IterationsOverride(savedPBKDF2IterationsOverride)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func letMainQueueRun() { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
    private func pastTheBatchDelay() { Thread.sleep(forTimeInterval: 0.06) }
    private func insert(_ n: Int) throws -> UUID { try db.insert(BlazeDataRecord(["n": .int(n)])) }
    private func observe() -> (Received, ObserverToken) {
        let received = Received(), name = db.name
        return (received, db.observe { received.add($0, of: name) })
    }

    /// Waits, without letting the main queue run, until at most `most` changes wait for it.
    private func waitingChanges(atMost most: Int) -> Int {
        let end = Date().addingTimeInterval(5)
        while manager.pendingChangeCount > most, Date() < end { Thread.sleep(forTimeInterval: 0.01) }
        return manager.pendingChangeCount
    }

    func testWritesWithoutObserversAreNotCollectedWhileTheMainQueueDoesNotRun() throws {
        XCTAssertEqual(manager.observerCount, 0, "the test needs a process without observers")
        let id = try insert(0)
        for round in 1...4 {
            for n in 0..<50 { try db.updateFields(id: id, fields: ["n": .int(n)]) }
            XCTAssertEqual(waitingChanges(atMost: 0), 0, "round \(round)")
        }
        _ = try db.insertMany((0..<500).map { BlazeDataRecord(["n": .int($0)]) })
        XCTAssertEqual(waitingChanges(atMost: 0), 0, "one large write, and none after it")
        _ = try insert(1)
        try db.close()
        XCTAssertEqual(waitingChanges(atMost: 0), 0, "closing leaves nothing behind")
    }

    /// `observe` promises each change, so they wait: this is the one case that is not bounded.
    func testAnObserverKeepsEachChangeUntilItIsGone() throws {
        let (received, token) = observe()
        for n in 0..<60 { _ = try insert(n) }
        try db.close()
        Thread.sleep(forTimeInterval: 0.25)
        XCTAssertEqual(manager.pendingChangeCount, 60, "also after the database was closed")
        token.invalidate()
        XCTAssertEqual(waitingChanges(atMost: 0), 0, "released without another write")
        letMainQueueRun()
        XCTAssertEqual(received.all, [], "it unregistered before the main queue ran")
    }

    func testAnObserverThatReplacesAnotherHearsOfTheChangesThatWait() throws {
        let (_, first) = observe()
        let expected = [try insert(1), try insert(2)]
        Thread.sleep(forTimeInterval: 0.25)
        first.invalidate()
        let (received, second) = observe()
        defer { second.invalidate() }
        Thread.sleep(forTimeInterval: 0.25)
        letMainQueueRun()
        XCTAssertEqual(received.all, expected)
    }

    func testALiveQueryKeepsOneChangeAndRefreshes() throws {
        final class Count: @unchecked Sendable { var refreshes = 0 }        // only used on the main thread
        let count = Count()
        let token = db.observeForRefresh { count.refreshes += 1 }
        defer { token.invalidate() }
        for n in 0..<60 { _ = try insert(n) }
        XCTAssertEqual(waitingChanges(atMost: 1), 1)
        Thread.sleep(forTimeInterval: 0.25)
        XCTAssertEqual(manager.pendingChangeCount, 1, "the last one stays: it is what refreshes the query")
        letMainQueueRun()
        XCTAssertEqual(count.refreshes, 1)
    }

    func testALiveQueryDoesNotCostAnObserverItsChanges() throws {
        let query = db.observeForRefresh {}
        let (received, token) = observe()
        defer { token.invalidate(); query.invalidate() }
        let expected = try (0..<60).map { try insert($0) }
        Thread.sleep(forTimeInterval: 0.25)
        letMainQueueRun()
        XCTAssertEqual(received.all, expected)
    }

    func testAnObserverRegisteredRightAfterAWriteHearsOfIt() throws {
        let id = try insert(1)
        let (received, token) = observe()
        defer { token.invalidate() }
        letMainQueueRun()
        XCTAssertEqual(received.all, [id])
    }

    func testAnObserverGetsEveryChangeInOrderOnceTheMainQueueRunsAgain() throws {
        let (received, token) = observe()
        defer { token.invalidate() }
        var expected: [UUID] = []
        for n in 0..<120 {
            expected.append(try insert(n))
            if n % 40 == 39 { pastTheBatchDelay() }
        }
        XCTAssertEqual(received.all, [], "the main queue has not run yet")
        letMainQueueRun()
        XCTAssertEqual(received.all, expected)
    }

    func testTransactionsWhileTheMainQueueDoesNotRun() throws {
        let (received, token) = observe()
        defer { token.invalidate() }
        try db.beginTransaction()
        _ = try insert(1)
        pastTheBatchDelay()
        try db.rollbackTransaction()
        try db.beginTransaction()
        var expected = [try insert(2)]
        pastTheBatchDelay()
        expected.append(try insert(3))
        try db.commitTransaction()
        expected.append(try insert(4))
        letMainQueueRun()
        XCTAssertEqual(received.all, expected, "nothing of the rolled back transaction, the committed one once and in order")
    }

    func testChangesBeforeCloseAreStillDelivered() throws {
        let (received, token) = observe()
        defer { token.invalidate() }
        let id = try insert(1)
        pastTheBatchDelay()
        try db.close()
        letMainQueueRun()
        XCTAssertEqual(received.all, [id])
    }
}
