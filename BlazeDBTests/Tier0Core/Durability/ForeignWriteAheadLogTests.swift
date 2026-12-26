import Foundation
import XCTest
@testable import BlazeDBCore

/// A log that does not belong to the files next to it, and a note in the catalog that must not say too little.
final class ForeignWriteAheadLogTests: XCTestCase {
    private var folder: URL!
    private let password = "Foreign-Log-2026!"
    private typealias Files = [String: Data]
    private typealias Model = [UUID: Int]

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("foreign-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func url(_ name: String, _ ext: String) -> URL { folder.appendingPathComponent(name).appendingPathExtension(ext) }

    private func open(_ name: String) throws -> BlazeDBClient {
        BlazeDBClient.clearCachedKey()
        return try BlazeDBClient(name: "app", fileURL: url(name, "blazedb"), password: password)
    }

    private func files(_ name: String) throws -> Files {
        try ["blazedb", "meta", "wal", "salt"].reduce(into: [:]) { found, ext in
            if FileManager.default.fileExists(atPath: url(name, ext).path) { found[ext] = try Data(contentsOf: url(name, ext)) }
        }
    }

    private func place(_ files: Files, as name: String) throws {
        for ext in ["blazedb", "meta", "wal", "salt"] {
            try? FileManager.default.removeItem(at: url(name, ext))
            try files[ext]?.write(to: url(name, ext))
        }
    }

    private func values(_ db: BlazeDBClient) throws -> Model {
        try db.fetchAll().reduce(into: [:]) { $0[try XCTUnwrap($1.storage["id"]?.uuidValue)] = $1.storage["n"]?.intValue }
    }

    private func insert(_ numbers: Range<Int>, into db: BlazeDBClient) throws {
        for n in numbers { _ = try db.insert(BlazeDataRecord(["n": .int(n)])) }
    }

    /// Runs a session. Without `closing` it is killed. Returns the files, and what was confirmed.
    @discardableResult
    private func session(_ name: String, closing: Bool = false, _ work: (BlazeDBClient) throws -> Void) throws -> (files: Files, model: Model) {
        let db = try open(name)
        try work(db)
        let model = try values(db)
        if closing { try db.close() } else { db.collection.store.simulateCrashForTests() }
        return try withExtendedLifetime(db) { (try files(name), model) }
    }

    /// As 2.8.2 saves a catalog.
    private func withoutNote(_ catalog: Data) throws -> Data {
        let end = try XCTUnwrap(catalog.range(of: Data(#"",""#.utf8))).lowerBound + 2
        return Data("{".utf8) + catalog[end...]
    }

    private func assertRefusedUntouched(_ files: Files, _ what: String, line: UInt = #line) throws {
        try place(files, as: "copy")
        do {
            let db = try open("copy")
            XCTFail("\(what): opens with \(try db.count()) records", line: line)
            try db.close()
        } catch BlazeDBError.corruptedData(let location, let reason) {
            XCTAssertTrue(location.hasSuffix(".wal"), "\(what): \(location)", line: line)
            XCTAssertTrue(reason.contains("no data was changed"), "\(what): \(reason)", line: line)
        }
        XCTAssertTrue(try self.files("copy") == files, "\(what): a file was changed", line: line)
    }

    /// The first record of a log with an id is written after the catalog got its note. Without a note, the catalog was
    /// put there from somewhere else.
    func testALogWithAnIDIsNotReplayedOverACatalogThatNamesNone() throws {
        let closed = try session("app", closing: true) { try insert(0..<30, into: $0) }
        let later = try session("app") { db in
            for record in try db.fetchAll().prefix(10) { try db.delete(id: XCTUnwrap(record.storage["id"]?.uuidValue)) }
            _ = try db.vacuum()
            try insert(100..<108, into: db)
        }
        let other = try session("other") { try insert(500..<540, into: $0) }
        var old = closed.files
        old["meta"] = try withoutNote(XCTUnwrap(old["meta"]))
        old["wal"] = nil
        try place(old, as: "copy")
        XCTAssertEqual(try session("copy", closing: true) { _ in }.model, closed.model, "the old copy alone")
        old["wal"] = later.files["wal"]
        try assertRefusedUntouched(old, "a copy by 2.8.2 next to a newer log of the same database")
        old["wal"] = other.files["wal"]
        try assertRefusedUntouched(old, "a copy by 2.8.2 next to the log of another database")

        // This version saved the catalog, but nothing was written since. Its note is empty.
        old["wal"] = nil
        try place(old, as: "app")
        var read = try session("app", closing: true) { try $0.persist() }.files
        XCTAssertEqual(read["meta"]?.prefix(20), Data(#"{"log":""#.utf8) + Data(repeating: 0x20, count: 12))
        read["wal"] = other.files["wal"]
        try assertRefusedUntouched(read, "a catalog with an empty note next to the log of another database")
    }

    func testARecoveryLeavesOutTheLogOfOtherFiles() throws {
        let closed = try session("app", closing: true) { try insert(0..<30, into: $0) }
        let later = try session("app") { db in
            for record in try db.fetchAll().prefix(10) { try db.delete(id: XCTUnwrap(record.storage["id"]?.uuidValue)) }
            _ = try db.vacuum()
            try insert(100..<108, into: db)
        }
        let other = try session("other") { try insert(500..<540, into: $0) }
        for (what, log) in [("a newer log of the same database", later.files["wal"]), ("the log of another database", other.files["wal"])] {
            var mixed = closed.files
            mixed["wal"] = log
            try place(mixed, as: "copy")
            try place([:], as: "recovered")
            do {
                let report = try BlazeDBClient.recoverDatabase(at: url("copy", "blazedb"), password: password, to: url("recovered", "blazedb"))
                XCTAssertTrue(report.skippedWriteAheadLog, what)
                XCTAssertEqual(try session("recovered", closing: true) { _ in }.model, closed.model, what)
            } catch { XCTFail("\(what): \(error)") }
        }
    }

    /// After an interrupted transaction the catalog says that the log X was undone. Later writes must not go to a log
    /// with that id: when the note about them does not reach the disk, open takes them for the undone ones.
    func testConfirmedWritesAreNotTakenForUndoneOnes() throws {
        try session("app", closing: true) { try insert(0..<10, into: $0) }
        let db = try open("app")
        try db.beginTransaction()
        try insert(50..<54, into: db)
        db.collection.store.simulateCrashForTests()
        let undone = try withExtendedLifetime(db) { try session("app") { _ in }.files["meta"] }
        var killed = try session("app") { try insert(100..<105, into: $0) }.files
        killed["meta"] = undone
        try assertRefusedUntouched(killed, "the note 'needed' did not reach the disk")
    }

    /// A lazy query keeps the collection from before a rollback to a savepoint, and closes it when it goes away.
    func testAnOldQueryDoesNotTakeTheNoteOfALaterLog() throws {
        var files = try session("app") { db in
            try insert(0..<5, into: db)
            try db.beginTransaction()
            try insert(10..<12, into: db)
            try db.savepoint("x")
            var query: LazyQueryIterator? = try db.query().lazy()
            try db.rollbackToSavepoint("x")
            try insert(20..<21, into: db)
            XCTAssertNotNil(query)
            query = nil
            try db.commitTransaction()
            try insert(30..<37, into: db)
        }.files
        files["wal"] = nil
        try assertRefusedUntouched(files, "a log that is gone")
    }
}
