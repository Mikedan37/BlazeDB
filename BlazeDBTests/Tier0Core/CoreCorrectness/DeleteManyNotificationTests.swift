import Foundation
import XCTest
@testable import BlazeDBCore

/// `deleteMany(ids:)` counts and announces the records it removed, and no other id it was given.
final class DeleteManyNotificationTests: XCTestCase {
    private var tempDir: URL!
    private var savedPBKDF2IterationsOverride: Int?
    private var db: BlazeDBClient!
    /// Its inserts are the last change of every wait: what was not delivered before them never comes.
    private var other: BlazeDBClient!
    private var recorder: ChangeRecorder!
    private var token: ObserverToken!
    /// Three records of `db`. Their inserts are already delivered when a test starts.
    private var ids: [UUID] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedPBKDF2IterationsOverride = KeyManager.currentTestPBKDF2IterationsOverride()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("delete-many-notifications-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try openDatabase("db")
        other = try openDatabase("other")
        let recorder = ChangeRecorder(collectionNames: [db.name, other.name])
        self.recorder = recorder
        token = db.observe { changes in recorder.receive(changes) }
        ids = try db.insertMany((0..<3).map { BlazeDataRecord(["value": .int($0)]) })
        _ = try delivered()
    }

    override func tearDown() {
        token?.invalidate()
        try? db?.close()
        try? other?.close()
        KeyManager.setTestPBKDF2IterationsOverride(savedPBKDF2IterationsOverride)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testAnIDThatWasNeverStoredIsNotAnnounced() throws {
        XCTAssertEqual(try db.deleteMany(ids: [UUID()]), 0)
        XCTAssertEqual(try delivered(), [])
    }

    func testMissingAndAlreadyDeletedIDsBetweenRecordsAreNotAnnounced() throws {
        let gone = try db.insert(BlazeDataRecord(["value": .int(3)]))
        try db.delete(id: gone)
        _ = try delivered()

        XCTAssertEqual(try db.deleteMany(ids: [ids[1], UUID(), gone, ids[0]]), 2)
        XCTAssertEqual(try delivered(), deletes([ids[1], ids[0]]))
        XCTAssertEqual(Array(db.collection.indexMap.keys), [ids[2]])
    }

    func testARepeatedIDIsCountedAndAnnouncedOnceAtItsFirstPosition() throws {
        XCTAssertEqual(try db.deleteMany(ids: [ids[2], ids[0], ids[2], ids[1]]), 3)
        XCTAssertEqual(try delivered(), deletes([ids[2], ids[0], ids[1]]))
    }

    func testRepeatedAndMissingIDsWithRowLevelSecurity() throws {
        db.rls.addPolicy(SecurityPolicy(name: "delete", operation: .delete, type: .permissive) { _, _ in true })
        db.setRLSContext(userID: UUID(), teamIDs: [], roles: ["member"])
        db.enableRLS()
        XCTAssertTrue(db.shouldEnforceRLS)

        XCTAssertEqual(try db.deleteMany(ids: [ids[1], UUID(), ids[0], ids[1]]), 2)
        XCTAssertEqual(try delivered(), deletes([ids[1], ids[0]]))
        XCTAssertEqual(Array(db.collection.indexMap.keys), [ids[2]])
    }

    func testDeleteBatchReturnsTheNumberOfDeletedRecords() throws {
        XCTAssertEqual(try db.collection.deleteBatch([ids[1], UUID(), ids[0], ids[1]]), 2)
        XCTAssertEqual(Array(db.collection.indexMap.keys), [ids[2]])
    }

    // MARK: - Helpers

    private func openDatabase(_ name: String) throws -> BlazeDBClient {
        // Observers are process-global, so the name must not match a database of another test.
        try BlazeDBClient(
            name: "DeleteManyNotify-\(name)-\(UUID().uuidString)",
            fileURL: tempDir.appendingPathComponent("\(name).blazedb"),
            password: "DeleteManyNotify-Test-2026!"
        )
    }

    private func deletes(_ ids: [UUID]) -> [String] {
        ids.map { describe(.delete($0)) }
    }

    /// Everything delivered since the last call, in order.
    private func delivered(file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        let last = describe(.insert(try other.insert(BlazeDataRecord(["value": .int(0)]))))
        let deadline = Date().addingTimeInterval(5)
        while !recorder.contains(last), Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        let changes = recorder.drain()
        XCTAssertEqual(changes.last, last, file: file, line: line)
        return Array(changes.dropLast())
    }
}

/// `ChangeType` is not `Equatable`. Its description names the kind of change and the id.
private func describe(_ type: DatabaseChange.ChangeType) -> String {
    "\(type)"
}

/// Collects the changes of the named databases in delivery order.
private final class ChangeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let collectionNames: Set<String>
    private var changes: [String] = []

    init(collectionNames: Set<String>) {
        self.collectionNames = collectionNames
    }

    func receive(_ received: [DatabaseChange]) {
        lock.lock()
        defer { lock.unlock() }
        for change in received where collectionNames.contains(change.collectionName ?? "") {
            changes.append(describe(change.type))
        }
    }

    func contains(_ change: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return changes.contains(change)
    }

    func drain() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        defer { changes = [] }
        return changes
    }
}
