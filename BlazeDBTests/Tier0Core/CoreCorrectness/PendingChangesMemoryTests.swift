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

    func testWritesWithoutObserversAreNotCollectedWhileTheMainQueueDoesNotRun() throws {
        XCTAssertEqual(manager.observerCount, 0, "the test needs a process without observers")
        let id = try insert(0)
        for round in 1...10 {
            for n in 0..<50 { try db.updateFields(id: id, fields: ["n": .int(n)]) }
            pastTheBatchDelay()
            try db.updateFields(id: id, fields: ["n": .int(-round)])
            XCTAssertEqual(manager.pendingChangeCount, 1, "round \(round): only what an observer registered now would still hear of")
        }
        try db.close()
        XCTAssertLessThanOrEqual(manager.pendingChangeCount, 1, "closing leaves nothing behind")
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
