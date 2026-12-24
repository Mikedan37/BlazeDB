import Foundation
import XCTest
@testable import BlazeDBCore

/// Observers and live queries hear of a transaction's writes when it commits, and never if it does not.
///
/// Changes reach observers in the order they were published. Almost every test therefore ends with a write that
/// is certain to be delivered, and compares everything received up to it: what is missing there never comes.
final class TransactionChangeNotificationTests: XCTestCase {
    private struct Forced: Error {}

    private struct Note: BlazeStorable {
        var id = UUID()
        var title: String
    }

    private let password = "TxnNotify-Test-2026!"
    private var tempDir: URL!
    private var savedPBKDF2IterationsOverride: Int?
    private var db: BlazeDBClient!
    /// Never in a transaction. Its writes show where in the order something happened.
    private var other: BlazeDBClient!
    private var recorder: ChangeRecorder!
    private var token: ObserverToken!

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedPBKDF2IterationsOverride = KeyManager.currentTestPBKDF2IterationsOverride()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("txn-notifications-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try openDatabase("db")
        other = try openDatabase("other")
        let recorder = ChangeRecorder(collectionNames: [db.name, other.name])
        self.recorder = recorder
        token = db.observe { changes in recorder.receive(changes) }
    }

    override func tearDown() {
        token?.invalidate()
        try? db?.close()
        try? other?.close()
        KeyManager.setTestPBKDF2IterationsOverride(savedPBKDF2IterationsOverride)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - Commit and rollback

    func testChangesAreDeliveredAtCommitAndNeverAfterRollback() throws {
        for path in WritePath.allCases {
            let existing = try db.insertMany([makeRecord(), makeRecord()])
            var expected = existing.map(Change.insert)

            try db.beginTransaction()
            _ = try path.write(to: db, existing: existing)
            expected.append(.insert(try insert(into: other)))
            try db.rollbackTransaction()
            expected.append(.insert(try insert(into: db)))

            try db.beginTransaction()
            var committed: [Change] = [.insert(try insert(into: db))]
            committed += try path.write(to: db, existing: existing)
            committed.append(.insert(try insert(into: db)))
            expected.append(.insert(try insert(into: other)))
            try db.commitTransaction()

            try assertDelivered(expected + committed, path.rawValue)
        }
    }

    func testEveryPathIsDeliveredOnceOutsideATransactionAlsoWhenAnAfterTriggerThrows() throws {
        for event in [TriggerEvent.afterInsert, .afterUpdate, .afterDelete] {
            db.createTrigger(name: "throws \(event)", event: event) { _, _ in throw Forced() }
        }
        for path in WritePath.allCases {
            let existing = try db.insertMany([makeRecord(), makeRecord()])
            let written = try path.write(to: db, existing: existing)
            try assertDelivered(existing.map(Change.insert) + written, path.rawValue)
        }
    }

    func testThrowingTransactionBlockDeliversNothing() throws {
        XCTAssertThrowsError(try db.transaction {
            _ = try insert(into: db)
            throw Forced()
        }) { XCTAssertTrue($0 is Forced, "\($0)") }

        var expected: [Change] = []
        try db.transaction {
            let inside = try insert(into: db)
            expected.append(.insert(try insert(into: other)))
            expected.append(.insert(inside))
        }
        try assertDelivered(expected)
    }

    func testAsyncTransactionsDeliverAtCommitAndNothingWhenTheyThrow() async throws {
        let (db, other) = (self.db!, self.other!)
        let existing = try await db.insertMany([makeRecord(), makeRecord(), makeRecord()])
        let (inserted, batched, upserted, marker) = (UUID(), UUID(), UUID(), UUID())

        do {
            try await db.transaction {
                _ = try await db.insert(makeRecord())
                throw Forced()
            }
            XCTFail("the block's error must reach the caller")
        } catch is Forced {}
        do {
            try await db.performTransaction {
                _ = try db.insert(makeRecord())
                throw Forced()
            }
            XCTFail("the closure's error must reach the caller")
        } catch is Forced {}

        try await db.transaction {
            _ = try await db.insert(makeRecord(id: inserted))
            _ = try await db.insertMany([makeRecord(id: batched)])
            try await db.update(id: existing[0], data: makeRecord())
            _ = try await db.upsert(id: upserted, data: makeRecord())
            try await db.delete(id: existing[1])
            _ = try await db.deleteMany(ids: [existing[2]])
            _ = try await other.insert(makeRecord(id: marker))
        }

        var expected = existing.map(Change.insert)
        expected.append(.insert(marker))
        expected += [.insert(inserted), .insert(batched), .update(existing[0]), .insert(upserted)]
        expected += [.delete(existing[1]), .delete(existing[2])]
        try await assertDelivered(expected)
    }

    func testCloseWithAnOpenTransactionDeliversNothing() throws {
        try db.beginTransaction()
        _ = try insert(into: db)
        try db.close()
        try assertDelivered([])
    }

    #if DEBUG
    func testFailedCommitKeepsTheChangesForTheNextOne() throws {
        defer { PageStore._setSynchronizeFailureForTests(false) }
        try db.beginTransaction()
        let inside = try insert(into: db)
        PageStore._setSynchronizeFailureForTests(true)
        XCTAssertThrowsError(try db.commitTransaction())
        PageStore._setSynchronizeFailureForTests(false)
        let marker = try insert(into: other)
        try db.commitTransaction()
        try assertDelivered([.insert(marker), .insert(inside)])
    }
    #endif

    /// Every write here fails in the storage layer, after all checks of the client.
    func testAFailedWriteInATransactionIsNotDelivered() throws {
        let db = self.db!
        // Only with MVCC does deleting a record that is already gone throw.
        db.setMVCCEnabled(true)
        let existing = try db.insertMany([makeRecord(), makeRecord(), makeRecord()])
        var vanishing: UUID?
        for event in [TriggerEvent.beforeUpdate, .beforeDelete] {
            db.createTrigger(name: "deletes the record first \(event)", event: event) { [weak db] _, _ in
                guard let id = vanishing else { return }
                vanishing = nil
                try db?.delete(id: id)
            }
        }

        try db.beginTransaction()
        XCTAssertThrowsError(try db.insert(makeRecord(id: existing[0])))
        XCTAssertThrowsError(try db.insert(makeRecord(), id: existing[0]))
        XCTAssertThrowsError(try db.insertMany([makeRecord(id: existing[0])]))
        vanishing = existing[1]
        XCTAssertThrowsError(try db.update(id: existing[1], with: makeRecord()))
        vanishing = existing[2]
        XCTAssertThrowsError(try db.delete(id: existing[2]))
        #if DEBUG
        defer { PageStore._setSynchronizeFailureForTests(false) }
        PageStore._setSynchronizeFailureForTests(true)
        XCTAssertThrowsError(try db.deleteMany(ids: [UUID()]))
        PageStore._setSynchronizeFailureForTests(false)
        #endif
        let written = try insert(into: db)
        try db.commitTransaction()

        // The two deletes are the triggers' own.
        let committed: [Change] = [.delete(existing[1]), .delete(existing[2]), .insert(written)]
        try assertDelivered(existing.map(Change.insert) + committed)
    }

    /// `upsertMany` starts outside a transaction, and its first insert's trigger begins one.
    func testATransactionBegunInsideUpsertManyHoldsBackTheRest() async throws {
        let db = self.db!
        db.createTrigger(name: "begins transaction", event: .afterInsert) { [weak db] _, _ in
            guard let db, db.transactionIndexMapSnapshot == nil else { return }
            try db.beginTransaction()
        }
        let (before, inside) = (UUID(), UUID())
        _ = try await db.upsertMany([(id: before, record: makeRecord()), (id: inside, record: makeRecord())])
        let marker = try insert(into: other)
        try db.commitTransaction()
        try await assertDelivered([.insert(before), .insert(marker), .insert(inside)])
    }

    /// A trigger runs after the write has released the write lock and before the call returns. Ending the
    /// transaction there gives the order that another thread could produce, without depending on timing.
    func testAChangeBelongsToTheTransactionItWasWrittenIn() throws {
        let db = self.db!
        var afterWrite: (() throws -> Void)?
        for event in [TriggerEvent.afterInsert, .afterUpdate, .afterDelete] {
            db.createTrigger(name: "ends transaction \(event)", event: event) { _, _ in
                guard let action = afterWrite else { return }
                afterWrite = nil
                do { try action() } catch { XCTFail("\(error)") }
            }
        }
        // deleteMany(ids:) runs no triggers.
        for path in WritePath.allCases where path != .deleteMany {
            let existing = try db.insertMany([makeRecord(), makeRecord()])

            try db.beginTransaction()
            afterWrite = { try db.rollbackTransaction() }
            _ = try path.write(to: db, existing: existing)

            try db.beginTransaction()
            afterWrite = {
                try db.commitTransaction()
                try db.beginTransaction()
            }
            let committed = try path.write(to: db, existing: existing)
            try db.rollbackTransaction()

            try assertDelivered(existing.map(Change.insert) + committed, path.rawValue)
        }
    }

    // MARK: - Savepoints

    func testRollbackToSavepointDropsOnlyTheChangesAfterIt() throws {
        try db.beginTransaction()
        let before = try insert(into: db)
        try db.savepoint("s")
        _ = try insert(into: db)
        try db.rollbackToSavepoint("s")
        let after = try insert(into: db)
        let marker = try insert(into: other)
        try db.commitTransaction()
        try assertDelivered([.insert(marker), .insert(before), .insert(after)])
    }

    /// Rolling back to "b" releases the savepoints whose names sort after it, so "a" is still there although it
    /// is newer, and rolling back to it brings the second record back.
    func testRollbackToANewerSavepointBringsItsChangesBack() throws {
        try db.beginTransaction()
        let first = try insert(into: db)
        try db.savepoint("b")
        let second = try insert(into: db)
        try db.savepoint("a")
        _ = try insert(into: db)
        try db.rollbackToSavepoint("b")
        try db.rollbackToSavepoint("a")
        try db.commitTransaction()
        XCTAssertEqual(Set(try db.fetchAll().compactMap { $0.storage["id"]?.uuidValue }), [first, second])
        try assertDelivered([.insert(first), .insert(second)])
    }

    func testRollbackAfterASavepointRollbackDeliversNothing() throws {
        try db.beginTransaction()
        _ = try insert(into: db)
        try db.savepoint("s")
        _ = try insert(into: db)
        try db.rollbackToSavepoint("s")
        _ = try insert(into: db)
        try db.rollbackTransaction()

        try db.beginTransaction()
        let next = try insert(into: db)
        try db.commitTransaction()
        try assertDelivered([.insert(next)])
    }

    // MARK: - Live query

    func testLiveQueryNeverShowsARolledBackRow() throws {
        var results: [[String]] = []
        let live = BlazeLiveQuery<Note>(db: db)
        live.onResults = { result in
            do { results.append(try result.get().map(\.title)) } catch { XCTFail("\(error)") }
        }
        live.start()
        defer { live.stop() }

        try db.beginTransaction()
        try db.put(Note(title: "rolled back"))
        // No write to the other database here: a live query refreshes on any change and reads the open transaction.
        pumpMainRunLoop(atMost: 0.3) { false }
        try db.rollbackTransaction()

        try db.put(Note(title: "kept"))
        pumpMainRunLoop(atMost: 5) { results.last == ["kept"] }
        XCTAssertEqual(results.last, ["kept"])
        XCTAssertFalse(results.joined().contains("rolled back"), "\(results)")
    }

    // MARK: - Helpers

    private func openDatabase(_ name: String) throws -> BlazeDBClient {
        // Observers are process-global, so the name must not match a database of another test.
        try BlazeDBClient(
            name: "TxnNotify-\(name)-\(UUID().uuidString)",
            fileURL: tempDir.appendingPathComponent("\(name).blazedb"),
            password: password
        )
    }

    private func insert(into client: BlazeDBClient) throws -> UUID {
        try client.insert(makeRecord())
    }

    private func pumpMainRunLoop(atMost seconds: TimeInterval, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    /// Checks everything delivered since the last call, in order.
    private func assertDelivered(
        _ expected: [Change],
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let last = Change.insert(try insert(into: other))
        pumpMainRunLoop(atMost: 5) { recorder.contains(last) }
        XCTAssertEqual(recorder.drain(), expected + [last], message, file: file, line: line)
    }

    /// The same for async tests, which do not run on the main thread.
    private func assertDelivered(
        _ expected: [Change],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let last = Change.insert(try insert(into: other))
        let deadline = Date().addingTimeInterval(5)
        while !recorder.contains(last), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(recorder.drain(), expected + [last], file: file, line: line)
    }
}

private func makeRecord(id: UUID? = nil) -> BlazeDataRecord {
    var record = BlazeDataRecord(["value": .int(1)])
    if let id { record.storage["id"] = .uuid(id) }
    return record
}

/// The client's own methods that notify observers.
private enum WritePath: String, CaseIterable {
    case insert = "insert(_:)"
    case insertWithID = "insert(_:id:)"
    case insertMany = "insertMany(_:)"
    case update = "update(id:with:)"
    case updateFields = "updateFields(id:fields:)"
    case upsertNew = "upsert(id:data:), new record"
    case upsertExisting = "upsert(id:data:), existing record"
    case delete = "delete(id:)"
    case deleteMany = "deleteMany(ids:)"

    /// Returns the changes in write order. `existing` are records of `db`.
    func write(to db: BlazeDBClient, existing: [UUID]) throws -> [Change] {
        let new = UUID()
        switch self {
        case .insert:
            return [.insert(try db.insert(makeRecord()))]
        case .insertWithID:
            try db.insert(makeRecord(), id: new)
            return [.insert(new)]
        case .insertMany:
            return try db.insertMany([makeRecord(), makeRecord(), makeRecord()]).map(Change.insert)
        case .update:
            try db.update(id: existing[0], with: makeRecord())
            return [.update(existing[0])]
        case .updateFields:
            try db.updateFields(id: existing[0], fields: ["value": .int(2)])
            return [.update(existing[0])]
        case .upsertNew:
            try db.upsert(id: new, data: makeRecord())
            return [.insert(new)]
        case .upsertExisting:
            try db.upsert(id: existing[0], data: makeRecord())
            return [.update(existing[0])]
        case .delete:
            try db.delete(id: existing[0])
            return [.delete(existing[0])]
        case .deleteMany:
            _ = try db.deleteMany(ids: existing)
            return existing.map(Change.delete)
        }
    }
}

private enum Change: Equatable {
    case insert(UUID)
    case update(UUID)
    case delete(UUID)
    case batch

    init(_ type: DatabaseChange.ChangeType) {
        switch type {
        case .insert(let id): self = .insert(id)
        case .update(let id): self = .update(id)
        case .delete(let id): self = .delete(id)
        case .batchInsert, .batchUpdate, .batchDelete: self = .batch
        }
    }
}

/// Collects the changes of the named databases in delivery order.
private final class ChangeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let collectionNames: Set<String>
    private var changes: [Change] = []

    init(collectionNames: Set<String>) {
        self.collectionNames = collectionNames
    }

    func receive(_ received: [DatabaseChange]) {
        lock.lock()
        defer { lock.unlock() }
        for change in received where collectionNames.contains(change.collectionName ?? "") {
            changes.append(Change(change.type))
        }
    }

    func contains(_ change: Change) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return changes.contains(change)
    }

    func drain() -> [Change] {
        lock.lock()
        defer { lock.unlock() }
        defer { changes = [] }
        return changes
    }
}
