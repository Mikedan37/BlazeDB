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
        for path in WritePath.allCases where path.runsTriggers {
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

    // MARK: - Writes of several records

    /// The trigger runs after the first of the two writes.
    func testABatchIsDeliveredAfterItsLastWrite() async throws {
        let (db, other) = (self.db!, self.other!)
        let (first, second, marker) = (UUID(), UUID(), UUID())
        afterNextInsert { _ in _ = try other.insert(makeRecord(id: marker)) }
        _ = try await db.upsertMany([(id: first, record: makeRecord()), (id: second, record: makeRecord())])
        try await assertDelivered([.insert(marker), .insert(first), .insert(second)])
    }

    /// Outside a transaction a failed batch takes back what it added, and its updates of existing records stay.
    /// In a transaction everything before the failure stays.
    func testAFailedUpsertManyDeliversWhatStays() async throws {
        rejectRecords()
        for inTransaction in [false, true] {
            for idsInRecords in [false, true] {
                let existing = try insert(into: db)
                let added = UUID()
                if inTransaction { try db.beginTransaction() }
                try await upsertManyAndFail(
                    [(id: added, record: makeRecord(value: 2)), (id: existing, record: makeRecord(value: 2))],
                    idsInRecords: idsInRecords
                )
                if inTransaction { try db.commitTransaction() }

                XCTAssertEqual(try value(of: existing), 2)
                XCTAssertEqual(try value(of: added), inTransaction ? 2 : nil)
                var expected: [Change] = [.insert(existing)]
                if inTransaction { expected.append(.insert(added)) }
                expected.append(.update(existing))
                try await assertDelivered(expected, "in transaction: \(inTransaction), ids in records: \(idsInRecords)")
            }
        }
    }

    func testAFailedUpdateManyByIDsDeliversTheUpdatesThatStay() async throws {
        let db = self.db!
        let existing = try await db.insertMany([makeRecord(), makeRecord()])
        db.createTrigger(name: "rejects", event: .beforeUpdate) { record, _ in
            if record.storage["id"]?.uuidValue == existing[1] { throw Forced() }
        }
        do {
            _ = try await db.updateMany(ids: existing, set: ["value": .int(2)])
            XCTFail("the second update must be rejected")
        } catch is Forced {}
        XCTAssertEqual(try existing.map { try value(of: $0) }, [2, 1])
        try await assertDelivered([.insert(existing[0]), .insert(existing[1]), .update(existing[0])])
    }

    /// The trigger deletes the second record right before its update, which then fails in the storage layer.
    func testAFailedWriteInsideABatchKeepsTheChangesBeforeIt() async throws {
        let db = self.db!
        let existing = try await db.insertMany([makeRecord(), makeRecord()])
        db.createTrigger(name: "deletes the record first", event: .beforeUpdate) { [weak db] record, _ in
            if record.storage["id"]?.uuidValue == existing[1] { try db?.delete(id: existing[1]) }
        }
        do {
            _ = try await db.updateMany(ids: existing, set: ["value": .int(2)])
            XCTFail("the second update must fail")
        } catch {}
        XCTAssertEqual(try existing.map { try value(of: $0) }, [2, nil])
        try await assertDelivered([
            .insert(existing[0]), .insert(existing[1]), .update(existing[0]), .delete(existing[1]),
        ])
    }

    func testAnUpdateManyThatFailsHalfWayDeliversTheUpdatesThatStay() throws {
        let checks = Counter()
        db.rls.addPolicy(SecurityPolicy(name: "read", operation: .select, type: .permissive) { _, _ in true })
        // Checked before and after the change of each record, so the third one is refused.
        db.rls.addPolicy(SecurityPolicy(name: "update", operation: .update, type: .permissive) { _, _ in
            checks.value += 1
            return checks.value <= 4
        })
        db.setRLSContext(userID: UUID(), teamIDs: [], roles: ["member"])
        // Not in the loop: every change of these settings clears the query cache.
        db.enableRLS()

        for inTransaction in [false, true] {
            let existing = try db.insertMany([makeRecord(), makeRecord(), makeRecord()])
            _ = try delivered()
            if inTransaction { try db.beginTransaction() }
            let countBefore = try cachedCountOfUpdatedRecords()

            XCTAssertGreaterThan(QueryCache.shared.stats().entries, 0, "the count must still be cached here")
            checks.value = 0
            XCTAssertThrowsError(try db.updateMany(
                where: { record in existing.contains { record.storage["id"]?.uuidValue == $0 } },
                set: ["value": .int(2)]
            ))
            if inTransaction { try db.commitTransaction() }

            let changed = try existing.filter { try value(of: $0) == 2 }
            XCTAssertEqual(changed.count, 2)
            XCTAssertEqual(try cachedCountOfUpdatedRecords(), countBefore + 2, "in transaction: \(inTransaction)")
            try assertDeliveredInAnyOrder(changed.map(Change.update), "in transaction: \(inTransaction)")
        }
    }

    /// Only with MVCC does deleting a record that is already gone throw. The predicate deletes the second match
    /// after it was chosen, so `deleteMany` deletes the first one and fails at the second.
    func testADeleteManyThatFailsHalfWayDeliversTheDeletes() throws {
        let db = self.db!
        db.setMVCCEnabled(true)
        let existing = try db.insertMany([makeRecord(), makeRecord(), makeRecord()])
        var matches: [UUID] = []
        let predicate: (BlazeDataRecord) -> Bool = { record in
            guard let id = record.storage["id"]?.uuidValue else { return false }
            matches.append(id)
            if matches.count == 3 {
                do { try db.delete(id: matches[1]) } catch { XCTFail("\(error)") }
            }
            return true
        }
        XCTAssertThrowsError(try db.deleteMany(where: predicate))
        XCTAssertEqual(matches.count, 3)
        XCTAssertEqual(Array(db.collection.indexMap.keys), [matches[2]])
        var expected = existing.map(Change.insert)
        expected += [.delete(matches[1]), .delete(matches[0])]
        try assertDelivered(expected)
    }

    /// With row-level security on, `purge()` checks every record before it deletes the first one.
    func testAPurgeWithRowLevelSecurityDeliversItsDeletesOrNothing() throws {
        let ids = try db.insertMany([makeRecord(), makeRecord()])
        for id in ids { try db.softDelete(id: id) }
        _ = try delivered()
        let checks = Counter()
        db.rls.addPolicy(SecurityPolicy(name: "delete", operation: .delete, type: .permissive) { _, _ in
            checks.value += 1
            return checks.value != 2
        })
        db.setRLSContext(userID: UUID(), teamIDs: [], roles: ["member"])
        db.enableRLS()

        XCTAssertThrowsError(try db.purge(), "the second record must be refused")
        XCTAssertEqual(Set(db.collection.indexMap.keys), Set(ids))
        try assertDelivered([])

        try db.purge()
        XCTAssertEqual(db.collection.indexMap.count, 0)
        try assertDeliveredInAnyOrder(ids.map(Change.delete))
    }

    /// `purge()` deletes what it can and then reports the record it could not read.
    func testAPurgeThatFailsHalfWayDeliversTheDeletes() throws {
        let ids = try db.insertMany([makeRecord(), makeRecord(), makeRecord()])
        for id in ids.prefix(2) { try db.softDelete(id: id) }
        let page = try XCTUnwrap(db.collection.indexMap[ids[2]]?.first)
        let (name, fileURL) = (db.name, db.fileURL)
        try db.close()
        let file = try FileHandle(forUpdating: fileURL)
        try file.seek(toOffset: UInt64(page * 4096 + 60))
        file.write(Data(repeating: 0xAB, count: 16))
        try file.close()
        db = try BlazeDBClient(name: name, fileURL: fileURL, password: password)
        _ = try delivered()

        XCTAssertThrowsError(try db.purge())
        XCTAssertEqual(Array(db.collection.indexMap.keys), [ids[2]])
        try assertDeliveredInAnyOrder(ids.prefix(2).map(Change.delete))
    }

    /// The trigger that ends the transaction runs between the two writes of the batch.
    func testATransactionThatEndsInsideUpsertManyLosesAndRepeatsNothing() async throws {
        let db = self.db!
        let cases: [(name: String, beganBefore: Bool, firstStays: Bool, trigger: (BlazeDBClient) throws -> Void)] = [
            ("begun and rolled back inside", false, true, { db in
                try db.beginTransaction()
                _ = try db.insert(makeRecord())
                try db.rollbackTransaction()
            }),
            ("committed inside", true, true, { db in try db.commitTransaction() }),
            ("rolled back inside", true, false, { db in try db.rollbackTransaction() }),
        ]
        for (name, beganBefore, firstStays, trigger) in cases {
            let (first, second) = (UUID(), UUID())
            if beganBefore { try db.beginTransaction() }
            afterNextInsert(trigger)
            _ = try await db.upsertMany([(id: first, record: makeRecord()), (id: second, record: makeRecord())])
            XCTAssertEqual(try value(of: first), firstStays ? 1 : nil, name)
            XCTAssertEqual(try value(of: second), 1, name)
            try await assertDelivered(firstStays ? [.insert(first), .insert(second)] : [.insert(second)], name)
        }
    }

    /// The failed batch takes back what it added, also what a transaction inside it has committed.
    func testAFailedUpsertManyDeliversNoInsertThatWasCommittedInsideIt() async throws {
        let db = self.db!
        let existing = try insert(into: db)
        rejectRecords()
        afterNextInsert { db in
            try db.beginTransaction()
            _ = try db.insert(makeRecord())
            try db.commitTransaction()
        }
        try await upsertManyAndFail([(id: UUID(), record: makeRecord()), (id: existing, record: makeRecord(value: 2))])
        XCTAssertEqual(Array(db.collection.indexMap.keys), [existing])
        try await assertDelivered([.insert(existing), .update(existing)])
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
        // Changes that earlier tests left behind would refresh the query while the transaction is open.
        try assertDelivered([])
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

    func testLiveQueryRefreshedDuringATransactionDropsTheRowsAfterTheRollback() throws {
        try assertDelivered([])
        let (live, results) = startLiveQuery(on: db)
        defer { live.stop() }
        try db.beginTransaction()
        try db.put(Note(title: "rolled back"))
        // Any change refreshes a live query, also one in another database.
        _ = try insert(into: other)
        pumpMainRunLoop(atMost: 5) { results.all.last == ["rolled back"] }
        XCTAssertEqual(results.all.last, ["rolled back"], "the query must have read the open transaction")

        try db.rollbackTransaction()
        pumpMainRunLoop(atMost: 5) { results.all.last == [] }
        XCTAssertEqual(results.all.last, [])
    }

    func testLiveQueryRefreshedDuringATransactionDropsTheRowsAfterARollbackToASavepoint() throws {
        try assertDelivered([])
        let (live, results) = startLiveQuery(on: db)
        defer { live.stop() }
        try db.beginTransaction()
        try db.savepoint("s")
        try db.put(Note(title: "rolled back"))
        live.refresh()
        XCTAssertEqual(results.all.last, ["rolled back"], "the query must have read the open transaction")

        try db.rollbackToSavepoint("s")
        try db.commitTransaction()
        pumpMainRunLoop(atMost: 5) { results.all.last == [] }
        XCTAssertEqual(results.all.last, [])
    }

    func testLiveQueryRefreshedDuringAFailedBatchDropsTheRowsItTookBack() async throws {
        let db = self.db!
        try await assertDelivered([])
        let (live, results) = startLiveQuery(on: db)
        defer { live.stop() }
        rejectRecords()
        afterNextInsert { db in
            try db.put(Note(title: "taken back"))
            live.refresh()
        }
        try await upsertManyAndFail([(id: UUID(), record: makeRecord())])
        try await wait(atMost: 5) { results.all.count >= 3 }
        XCTAssertEqual(results.all, [[], ["taken back"], []])
    }

    func testARollbackRefreshesTheLiveQueriesOfItsDatabaseOnceAndCallsNoObserver() throws {
        // Delivers what earlier tests wrote, so that the counts below start from a known state.
        try assertDelivered([])
        let calls = recorder.callCount
        let (live, results) = startLiveQuery(on: db)
        defer { live.stop() }
        let (otherLive, otherResults) = startLiveQuery(on: other)
        defer { otherLive.stop() }
        let (stopped, stoppedResults) = startLiveQuery(on: db)
        stopped.stop()
        // Reads nothing while the transaction is open, so it shows nothing that the rollback takes back.
        let (idle, idleResults) = startLiveQuery(on: db)
        defer { idle.stop() }

        try db.beginTransaction()
        try db.savepoint("s")
        _ = try insert(into: db)
        live.refresh()
        try db.rollbackToSavepoint("s")
        try db.rollbackTransaction()
        // Observers and live queries of one batch are all called in one go.
        pumpMainRunLoop(atMost: 5) { results.all.count == 3 }
        XCTAssertEqual([results, otherResults, stoppedResults, idleResults].map(\.all.count), [3, 1, 1, 1])
        XCTAssertEqual(recorder.callCount, calls)

        try assertDelivered([])
        XCTAssertEqual([results, otherResults, stoppedResults, idleResults].map(\.all.count), [4, 2, 1, 2])
    }

    func testAFailedWriteThatTookNothingBackRefreshesNoLiveQuery() throws {
        let existing = try insert(into: db)
        try assertDelivered([.insert(existing)])
        // Without `reads`, so that a rollback always refreshes it, whatever it has read.
        nonisolated(unsafe) var refreshes = 0
        let token = db.observeForRefresh { refreshes += 1 }
        defer { token.invalidate() }
        XCTAssertThrowsError(try db.insertMany([makeRecord(id: existing)]))
        // A later write would refresh the query itself, so only waiting can show this.
        pumpMainRunLoop(atMost: 0.3) { false }
        XCTAssertEqual(refreshes, 0)
    }

    /// `close()` rolls the transaction back, but a query could only fail after it.
    func testCloseWithAnOpenTransactionRefreshesNoLiveQuery() throws {
        try assertDelivered([])
        let (live, results) = startLiveQuery(on: db)
        defer { live.stop() }
        try db.beginTransaction()
        _ = try insert(into: db)
        // It can show the open transaction now, so any other rollback would refresh it.
        live.refresh()
        try db.close()
        pumpMainRunLoop(atMost: 0.3) { false }
        XCTAssertEqual(results.all.count, 2)
    }

    /// The closure can be the last owner of its client. Freeing it closes the client, which rolls back.
    func testRemovingTheObserverThatKeepsAClientAliveRollsItsTransactionBack() throws {
        // Changes that earlier tests left behind would be delivered during the wait, with a copy of the closure.
        try assertDelivered([])
        final class Owner: @unchecked Sendable {
            var token: ObserverToken?
            weak var client: BlazeDBClient?
        }
        let owner = Owner()
        func openWithTransaction() throws {
            let client = try openDatabase("kept alive by its observer")
            owner.client = client
            owner.token = client.observe { _ in _ = client.name }
            try client.beginTransaction()
            _ = try insert(into: client)
        }
        try openWithTransaction()
        XCTAssertNotNil(owner.client)

        // On a thread of its own, so that a deadlock fails the test.
        let removed = expectation(description: "the observer is removed")
        Thread.detachNewThread {
            owner.token = nil
            removed.fulfill()
        }
        wait(for: [removed], timeout: 5)
        XCTAssertNil(owner.client)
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

    private func value(of id: UUID) throws -> Int? {
        try db.fetch(id: id)?.storage["value"]?.intValue
    }

    private func cachedCountOfUpdatedRecords() throws -> Int {
        try db.query().where("value", equals: .int(2)).execute(withCache: 60).records.count
    }

    /// Makes inserts of records with `rejectedValue` throw `Forced`.
    private func rejectRecords() {
        db.createTrigger(name: "rejects", event: .beforeInsert) { record, _ in
            if record.storage["value"]?.intValue == rejectedValue { throw Forced() }
        }
    }

    /// Runs `action` once, after the next insert into `db` was stored and before the call returns.
    private func afterNextInsert(_ action: @escaping (BlazeDBClient) throws -> Void) {
        let db = self.db!
        let name = "after next insert"
        db.createTrigger(name: name, event: .afterInsert) { [weak db] _, _ in
            guard let db else { return }
            db.unregisterTrigger(name: name)
            do { try action(db) } catch { XCTFail("\(error)") }
        }
    }

    /// Upserts `records` and one more that `rejectRecords()` rejects.
    private func upsertManyAndFail(
        _ records: [(id: UUID, record: BlazeDataRecord)],
        idsInRecords: Bool = false
    ) async throws {
        let batch = records + [(id: UUID(), record: makeRecord(value: rejectedValue))]
        do {
            if idsInRecords {
                let withIDs = batch.map { entry -> BlazeDataRecord in
                    var record = entry.record
                    record.storage["id"] = .uuid(entry.id)
                    return record
                }
                _ = try await db.upsertMany(withIDs)
            } else {
                _ = try await db.upsertMany(batch)
            }
            XCTFail("the last record must be rejected")
        } catch is Forced {}
    }

    /// Returns a started live query and its results so far. On the main thread the first one is already there.
    private func startLiveQuery(on client: BlazeDBClient) -> (live: BlazeLiveQuery<Note>, results: LiveResults) {
        let live = BlazeLiveQuery<Note>(db: client)
        let results = LiveResults()
        live.onResults = { result in
            do { results.append(try result.get().map(\.title)) } catch { XCTFail("\(error)") }
        }
        live.start()
        return (live, results)
    }

    private func pumpMainRunLoop(atMost seconds: TimeInterval, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    /// The same for async tests, which do not run on the main thread.
    private func wait(atMost seconds: TimeInterval, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Everything delivered since the last call, in order.
    private func delivered(file: StaticString = #filePath, line: UInt = #line) throws -> [Change] {
        let last = Change.insert(try insert(into: other))
        pumpMainRunLoop(atMost: 5) { recorder.contains(last) }
        let changes = recorder.drain()
        XCTAssertEqual(changes.last, last, file: file, line: line)
        return Array(changes.dropLast())
    }

    /// For methods that go through the records in no fixed order.
    private func assertDeliveredInAnyOrder(
        _ expected: [Change],
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let changes = try delivered(file: file, line: line)
        XCTAssertEqual(
            changes.map { "\($0)" }.sorted(), expected.map { "\($0)" }.sorted(), message, file: file, line: line
        )
    }

    /// Checks everything delivered since the last call, in order.
    private func assertDelivered(
        _ expected: [Change],
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(try delivered(file: file, line: line), expected, message, file: file, line: line)
    }

    /// The same for async tests.
    private func assertDelivered(
        _ expected: [Change],
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let last = Change.insert(try insert(into: other))
        try await wait(atMost: 5) { recorder.contains(last) }
        XCTAssertEqual(recorder.drain(), expected + [last], message, file: file, line: line)
    }
}

private let rejectedValue = 3

private func makeRecord(id: UUID? = nil, value: Int = 1) -> BlazeDataRecord {
    var record = BlazeDataRecord(["value": .int(value)])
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
    case updateManyWhere = "updateMany(where:set:)"
    case deleteManyWhere = "deleteMany(where:)"
    // Before softDelete, whose record it would delete too.
    case purge = "softDelete(id:) and purge()"
    case softDelete = "softDelete(id:)"

    var runsTriggers: Bool {
        switch self {
        case .deleteMany, .updateManyWhere, .deleteManyWhere, .purge, .softDelete: return false
        default: return true
        }
    }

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
        case .updateManyWhere:
            _ = try db.updateMany(where: { $0.storage["id"]?.uuidValue == existing[0] }, set: ["value": .int(2)])
            return [.update(existing[0])]
        case .deleteManyWhere:
            _ = try db.deleteMany(where: { $0.storage["id"]?.uuidValue == existing[0] })
            return [.delete(existing[0])]
        case .purge:
            try db.softDelete(id: existing[0])
            try db.purge()
            return [.update(existing[0]), .delete(existing[0])]
        case .softDelete:
            try db.softDelete(id: existing[0])
            return [.update(existing[0])]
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
    private var calls = 0

    /// How often it was called, also with nothing or with changes of other databases.
    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    init(collectionNames: Set<String>) {
        self.collectionNames = collectionNames
    }

    func receive(_ received: [DatabaseChange]) {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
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

private final class Counter: @unchecked Sendable {
    var value = 0
}

/// Collects the titles in each result of a live query, in delivery order.
private final class LiveResults: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [[String]] = []

    var all: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return results
    }

    func append(_ titles: [String]) {
        lock.lock()
        defer { lock.unlock() }
        results.append(titles)
    }
}
