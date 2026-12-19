import Foundation
import XCTest
@testable import BlazeDBCore

/// Regression for #467: afterInsert is post-commit. Failures must not fail the insert API
/// or leave callers thinking a durable write rolled back.
final class AfterInsertPostCommitTests: XCTestCase {
    private let password = "AfterInsert-PostCommit-2026!"
    private var tempDir: URL!
    private var savedPBKDF2IterationsOverride: Int?

    override func setUpWithError() throws {
        try super.setUpWithError()
        // These tests cover trigger semantics, not key derivation; keep each open cheap.
        savedPBKDF2IterationsOverride = KeyManager.currentTestPBKDF2IterationsOverride()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("after-insert-postcommit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(savedPBKDF2IterationsOverride)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testInsertSucceedsWhenAfterInsertTriggerThrows() throws {
        let url = tempDir.appendingPathComponent("insert-after-throw.blazedb")
        let db = try BlazeDBClient(name: "AfterInsertInsert", fileURL: url, password: password)
        defer { try? db.close() }

        db.createTrigger(name: "boom", event: .afterInsert) { _, _ in
            throw NSError(domain: "AfterInsertPostCommit", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "afterInsert boom"
            ])
        }

        let id = try db.insert(BlazeDataRecord(["name": .string("kept")]))
        XCTAssertEqual(try db.count(), 1)
        XCTAssertEqual(try db.fetch(id: id)?.storage["name"]?.stringValue, "kept")
    }

    func testInsertManySucceedsWhenLaterAfterInsertTriggerThrows() throws {
        let url = tempDir.appendingPathComponent("insert-many-after-throw.blazedb")
        let db = try BlazeDBClient(name: "AfterInsertInsertMany", fileURL: url, password: password)
        defer { try? db.close() }

        var seen = 0
        db.createTrigger(name: "boom-second", event: .afterInsert) { _, _ in
            seen += 1
            if seen == 2 {
                throw NSError(domain: "AfterInsertPostCommit", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "second afterInsert boom"
                ])
            }
        }

        let ids = try db.insertMany([
            BlazeDataRecord(["name": .string("a")]),
            BlazeDataRecord(["name": .string("b")]),
        ])
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(try db.count(), 2)
        XCTAssertEqual(seen, 2, "Both afterInsert handlers should still run")
    }

    func testBeforeInsertTriggerFailureStillRejectsWrite() throws {
        let url = tempDir.appendingPathComponent("before-insert-throw.blazedb")
        let db = try BlazeDBClient(name: "BeforeInsertReject", fileURL: url, password: password)
        defer { try? db.close() }

        db.createTrigger(name: "reject", event: .beforeInsert) { _, _ in
            throw NSError(domain: "AfterInsertPostCommit", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "beforeInsert reject"
            ])
        }

        XCTAssertThrowsError(try db.insert(BlazeDataRecord(["name": .string("blocked")])))
        XCTAssertEqual(try db.count(), 0)
    }

    /// `onInsert` is enhanced beforeInsert. This PR changed enhanced BEFORE from
    /// swallow-all to rethrow; lock that intentional behavior change.
    func testEnhancedOnInsertThrowRejectsWrite() throws {
        let url = tempDir.appendingPathComponent("enhanced-oninsert-throw.blazedb")
        let db = try BlazeDBClient(name: "EnhancedOnInsertReject", fileURL: url, password: password)
        defer { try? db.close() }

        db.onInsert { _, _, _ in
            throw NSError(domain: "AfterInsertPostCommit", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "enhanced onInsert reject"
            ])
        }

        XCTAssertThrowsError(try db.insert(BlazeDataRecord(["name": .string("blocked")])))
        XCTAssertEqual(try db.count(), 0)
    }

    func testUpdateSucceedsWhenAfterUpdateTriggerThrows() throws {
        let url = tempDir.appendingPathComponent("update-after-throw.blazedb")
        let db = try BlazeDBClient(name: "AfterUpdatePostCommit", fileURL: url, password: password)
        defer { try? db.close() }

        let id = try db.insert(BlazeDataRecord(["name": .string("before")]))
        var triggerRan = false
        db.createTrigger(name: "boom", event: .afterUpdate) { _, _ in
            triggerRan = true
            throw NSError(domain: "AfterInsertPostCommit", code: 5)
        }

        try db.update(id: id, with: BlazeDataRecord(["name": .string("after")]))
        XCTAssertTrue(triggerRan, "AFTER UPDATE trigger should run before its error is swallowed")
        XCTAssertEqual(try db.fetch(id: id)?.storage["name"]?.stringValue, "after")
    }

    func testDeleteSucceedsWhenAfterDeleteTriggerThrows() throws {
        let url = tempDir.appendingPathComponent("delete-after-throw.blazedb")
        let db = try BlazeDBClient(name: "AfterDeletePostCommit", fileURL: url, password: password)
        defer { try? db.close() }

        let id = try db.insert(BlazeDataRecord(["name": .string("kept")]))
        var triggerRan = false
        db.createTrigger(name: "boom", event: .afterDelete) { _, _ in
            triggerRan = true
            throw NSError(domain: "AfterInsertPostCommit", code: 6)
        }

        try db.delete(id: id)
        XCTAssertTrue(triggerRan, "AFTER DELETE trigger should run before its error is swallowed")
        XCTAssertNil(try db.fetch(id: id))
        XCTAssertEqual(try db.count(), 0)
    }

    func testBeforeUpdateTriggerFailurePreservesRecord() throws {
        let url = tempDir.appendingPathComponent("before-update-throw.blazedb")
        let db = try BlazeDBClient(name: "BeforeUpdateReject", fileURL: url, password: password)
        defer { try? db.close() }

        let id = try db.insert(BlazeDataRecord(["name": .string("original")]))
        db.createTrigger(name: "reject", event: .beforeUpdate) { _, _ in
            throw NSError(domain: "AfterInsertPostCommit", code: 7)
        }

        XCTAssertThrowsError(try db.update(id: id, with: BlazeDataRecord(["name": .string("changed")])))
        XCTAssertEqual(try db.fetch(id: id)?.storage["name"]?.stringValue, "original")
        XCTAssertEqual(try db.count(), 1)
    }

    func testBeforeDeleteTriggerFailurePreservesRecord() throws {
        let url = tempDir.appendingPathComponent("before-delete-throw.blazedb")
        let db = try BlazeDBClient(name: "BeforeDeleteReject", fileURL: url, password: password)
        defer { try? db.close() }

        let id = try db.insert(BlazeDataRecord(["name": .string("original")]))
        db.createTrigger(name: "reject", event: .beforeDelete) { _, _ in
            throw NSError(domain: "AfterInsertPostCommit", code: 8)
        }

        XCTAssertThrowsError(try db.delete(id: id))
        XCTAssertEqual(try db.fetch(id: id)?.storage["name"]?.stringValue, "original")
        XCTAssertEqual(try db.count(), 1)
    }

    // MARK: - Every handler runs and every insert is notified

    func testInsertRunsEveryAfterInsertHandlerAndNotifiesWhenFirstHandlerThrows() throws {
        try assertAfterInsertPostCommitContract(
            dbName: "AfterInsertFirstHandlerThrows",
            entryPoint: .insert,
            throwingHandler: "first"
        )
    }

    func testInsertRunsEveryAfterInsertHandlerAndNotifiesWhenMiddleHandlerThrows() throws {
        try assertAfterInsertPostCommitContract(
            dbName: "AfterInsertMiddleHandlerThrows",
            entryPoint: .insert,
            throwingHandler: "middle"
        )
    }

    func testInsertRunsEveryAfterInsertHandlerAndNotifiesWhenLastHandlerThrows() throws {
        try assertAfterInsertPostCommitContract(
            dbName: "AfterInsertLastHandlerThrows",
            entryPoint: .insert,
            throwingHandler: "last"
        )
    }

    func testInsertWithIDRunsEveryAfterInsertHandlerAndNotifiesWhenMiddleHandlerThrows() throws {
        try assertAfterInsertPostCommitContract(
            dbName: "AfterInsertExplicitIDMiddleHandlerThrows",
            entryPoint: .insertWithExplicitID,
            throwingHandler: "middle"
        )
    }

    func testInsertManyRunsEveryAfterInsertHandlerAndNotifiesWhenHandlerThrowsOnSecondRecord() throws {
        try assertAfterInsertPostCommitContract(
            dbName: "AfterInsertManyMiddleHandlerThrows",
            entryPoint: .insertMany,
            throwingHandler: "middle"
        )
    }

    // MARK: Enhanced afterInsert triggers (registerTrigger(EnhancedTrigger)) have their own catch

    func testInsertRunsEveryAfterInsertHandlerAndNotifiesWhenFirstEnhancedHandlerThrows() throws {
        try assertAfterInsertPostCommitContract(
            dbName: "AfterInsertFirstEnhancedHandlerThrows",
            entryPoint: .insert,
            throwingHandler: "enhancedFirst"
        )
    }

    func testInsertRunsEveryAfterInsertHandlerAndNotifiesWhenLastEnhancedHandlerThrows() throws {
        try assertAfterInsertPostCommitContract(
            dbName: "AfterInsertLastEnhancedHandlerThrows",
            entryPoint: .insert,
            throwingHandler: "enhancedLast"
        )
    }

    func testInsertWithIDRunsEveryAfterInsertHandlerAndNotifiesWhenFirstEnhancedHandlerThrows() throws {
        try assertAfterInsertPostCommitContract(
            dbName: "AfterInsertExplicitIDFirstEnhancedHandlerThrows",
            entryPoint: .insertWithExplicitID,
            throwingHandler: "enhancedFirst"
        )
    }

    func testInsertWithIDRunsEveryAfterInsertHandlerAndNotifiesWhenLastEnhancedHandlerThrows() throws {
        try assertAfterInsertPostCommitContract(
            dbName: "AfterInsertExplicitIDLastEnhancedHandlerThrows",
            entryPoint: .insertWithExplicitID,
            throwingHandler: "enhancedLast"
        )
    }

    func testInsertManyRunsEveryAfterInsertHandlerAndNotifiesWhenFirstEnhancedHandlerThrowsOnSecondRecord() throws {
        try assertAfterInsertPostCommitContract(
            dbName: "AfterInsertManyFirstEnhancedHandlerThrows",
            entryPoint: .insertMany,
            throwingHandler: "enhancedFirst"
        )
    }

    func testInsertManyRunsEveryAfterInsertHandlerAndNotifiesWhenLastEnhancedHandlerThrowsOnSecondRecord() throws {
        try assertAfterInsertPostCommitContract(
            dbName: "AfterInsertManyLastEnhancedHandlerThrows",
            entryPoint: .insertMany,
            throwingHandler: "enhancedLast"
        )
    }

    private enum InsertEntryPoint: String {
        case insert = "insert(_:)"
        case insertWithExplicitID = "insert(_:id:)"
        case insertMany = "insertMany(_:)"
    }

    /// Registered with `createTrigger`.
    private static let plainAfterInsertHandlerNames = ["first", "middle", "last"]
    /// Registered with `registerTrigger(EnhancedTrigger)`; they run after the plain ones.
    private static let enhancedAfterInsertHandlerNames = ["enhancedFirst", "enhancedLast"]

    /// Registers three plain and two enhanced afterInsert handlers, makes `throwingHandler` throw on
    /// one record, inserts through `entryPoint`, then checks the post-commit contract: the call
    /// returns every id, the records are stored, every handler runs exactly once per record (those
    /// after the throwing one included) and each record produces exactly one insert notification.
    private func assertAfterInsertPostCommitContract(
        dbName: String,
        entryPoint: InsertEntryPoint,
        throwingHandler: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let url = tempDir.appendingPathComponent("\(dbName).blazedb")
        let db = try BlazeDBClient(name: dbName, fileURL: url, password: password)
        defer { try? db.close() }

        // A batch throws on its middle record, so records on both sides of the failure are checked.
        let names = entryPoint == .insertMany ? ["a", "b", "c"] : ["a"]
        let throwOnName = entryPoint == .insertMany ? "b" : "a"

        let probe = AfterInsertHandlerProbe(throwingHandler: throwingHandler, throwOnName: throwOnName)
        for handler in Self.plainAfterInsertHandlerNames {
            db.createTrigger(name: handler, event: .afterInsert) { record, _ in
                try probe.handle(handler, record)
            }
        }
        for handler in Self.enhancedAfterInsertHandlerNames {
            db.registerTrigger(EnhancedTrigger(name: handler, event: .afterInsert) { record, _, _ in
                try probe.handle(handler, record)
            })
        }
        let allHandlers = Self.plainAfterInsertHandlerNames + Self.enhancedAfterInsertHandlerNames

        // Standalone expectations: the early return below must not leave test-registered ones unwaited.
        let delivered = XCTestExpectation(description: "one insert notification per inserted record")
        let extraNotification = XCTestExpectation(description: "no further insert notification")
        extraNotification.isInverted = true
        let notifications = InsertNotificationRecorder(
            collectionName: dbName,
            expectedCount: names.count,
            delivered: delivered,
            extraNotification: extraNotification
        )
        let token = db.observe { changes in
            notifications.receive(changes)
        }
        defer { token.invalidate() }

        let records = names.map { BlazeDataRecord(["name": .string($0)]) }
        let returnedIDs: [UUID]
        do {
            switch entryPoint {
            case .insert:
                returnedIDs = try [db.insert(records[0])]
            case .insertWithExplicitID:
                let id = UUID()
                try db.insert(records[0], id: id)
                returnedIDs = [id]
            case .insertMany:
                returnedIDs = try db.insertMany(records)
            }
        } catch {
            XCTFail(
                "\(entryPoint.rawValue) must not fail a committed write because an afterInsert handler threw: \(error)",
                file: file,
                line: line
            )
            return
        }

        XCTAssertEqual(
            returnedIDs.count,
            names.count,
            "\(entryPoint.rawValue) must return one id per record",
            file: file,
            line: line
        )
        XCTAssertEqual(
            Set(returnedIDs).count,
            names.count,
            "\(entryPoint.rawValue) must return distinct ids",
            file: file,
            line: line
        )
        XCTAssertEqual(try db.count(), names.count, "every record must stay committed", file: file, line: line)
        var storedNames: [UUID: String] = [:]
        for id in returnedIDs {
            let stored = try db.fetch(id: id)?.storage["name"]?.stringValue
            XCTAssertNotNil(
                stored,
                "record \(id) must be readable after \(entryPoint.rawValue)",
                file: file,
                line: line
            )
            storedNames[id] = stored
        }
        XCTAssertEqual(
            Set(storedNames.values),
            Set(names),
            "the stored records must be the inserted ones",
            file: file,
            line: line
        )

        for handler in allHandlers {
            let calls = probe.invocations[handler, default: [:]]
            XCTAssertEqual(
                Set(calls.keys),
                Set(returnedIDs),
                "afterInsert handler '\(handler)' must run for every inserted record when '\(throwingHandler)' throws",
                file: file,
                line: line
            )
            for id in returnedIDs {
                let recordName = storedNames[id] ?? "?"
                XCTAssertEqual(
                    calls[id],
                    1,
                    "afterInsert handler '\(handler)' must run exactly once for record '\(recordName)'",
                    file: file,
                    line: line
                )
                let threw = handler == throwingHandler && storedNames[id] == throwOnName
                XCTAssertEqual(
                    probe.sideEffects[handler, default: [:]][id],
                    threw ? nil : storedNames[id],
                    "afterInsert handler '\(handler)' must leave its side effect for '\(recordName)' unless it threw",
                    file: file,
                    line: line
                )
            }
        }

        wait(for: [delivered], timeout: 5.0)
        // Hold a short window after delivery so a duplicate notification would arrive and be counted.
        wait(for: [extraNotification], timeout: 0.3)
        let notifiedIDs = notifications.insertedIDs
        XCTAssertEqual(
            Set(notifiedIDs),
            Set(returnedIDs),
            "\(entryPoint.rawValue) must notify every inserted record although an afterInsert handler threw",
            file: file,
            line: line
        )
        for id in returnedIDs {
            XCTAssertEqual(
                notifiedIDs.filter { $0 == id }.count,
                1,
                "record '\(storedNames[id] ?? "?")' must produce exactly one insert notification",
                file: file,
                line: line
            )
        }
    }
}

/// Shared body of every afterInsert handler: counts invocations per record id, throws for
/// `throwingHandler` on the record named `throwOnName`, and otherwise records the record's name as
/// the handler's visible side effect. Triggers run synchronously on the inserting thread.
private final class AfterInsertHandlerProbe {
    private let throwingHandler: String
    private let throwOnName: String
    private(set) var invocations: [String: [UUID: Int]] = [:]
    private(set) var sideEffects: [String: [UUID: String]] = [:]

    init(throwingHandler: String, throwOnName: String) {
        self.throwingHandler = throwingHandler
        self.throwOnName = throwOnName
    }

    func handle(_ handler: String, _ record: BlazeDataRecord) throws {
        guard let id = record.storage["id"]?.uuidValue else { return }
        let name = record.storage["name"]?.stringValue
        invocations[handler, default: [:]][id, default: 0] += 1
        if handler == throwingHandler && name == throwOnName {
            throw NSError(domain: "AfterInsertPostCommit", code: 9, userInfo: [
                NSLocalizedDescriptionKey: "\(handler) afterInsert boom"
            ])
        }
        sideEffects[handler, default: [:]][id] = name
    }
}

/// Collects the `.insert` ids one database's observer receives. Fulfils `delivered` once
/// `expectedCount` have arrived and `extraNotification` if any arrive beyond that.
private final class InsertNotificationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let collectionName: String
    private let expectedCount: Int
    private let delivered: XCTestExpectation
    private let extraNotification: XCTestExpectation
    private var ids: [UUID] = []

    init(
        collectionName: String,
        expectedCount: Int,
        delivered: XCTestExpectation,
        extraNotification: XCTestExpectation
    ) {
        self.collectionName = collectionName
        self.expectedCount = expectedCount
        self.delivered = delivered
        self.extraNotification = extraNotification
    }

    var insertedIDs: [UUID] {
        lock.lock()
        defer { lock.unlock() }
        return ids
    }

    func receive(_ changes: [DatabaseChange]) {
        lock.lock()
        let before = ids.count
        for change in changes where change.collectionName == collectionName {
            if case .insert(let id) = change.type {
                ids.append(id)
            }
        }
        let after = ids.count
        lock.unlock()
        if before < expectedCount && after >= expectedCount {
            delivered.fulfill()
        }
        if before <= expectedCount && after > expectedCount {
            extraNotification.fulfill()
        }
    }
}
