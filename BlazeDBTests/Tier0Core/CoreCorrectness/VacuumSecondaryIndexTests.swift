import Foundation
import XCTest
@testable import BlazeDBCore

/// VACUUM rewrites rows into a new collection. Secondary indexes have to be
/// rebuilt there, or indexed lookups return no rows while the records remain.
final class VacuumSecondaryIndexTests: XCTestCase {
    private let password = "VacuumSecondaryIndex-Test-2026!"
    private var databaseURL: URL!

    override func setUp() {
        super.setUp()
        databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("VacuumSecondaryIndex-\(UUID().uuidString).blazedb")
    }

    override func tearDown() {
        if let databaseURL {
            let sidecarBase = databaseURL.deletingPathExtension()
            for ext in ["meta", "wal", "salt", "indexes"] {
                try? FileManager.default.removeItem(at: sidecarBase.appendingPathExtension(ext))
            }
            try? FileManager.default.removeItem(at: databaseURL)
        }
        super.tearDown()
    }

    /// 2.8.2 saved the definitions of the indexes only on `close()`. After a kill, the catalog has the entries of an
    /// index and no definition. The order of the fields counts, and one field can have a plus in its name.
    func testVacuumKeepsAnIndexWithoutADefinition() throws {
        for (fields, before) in [(["area", "status"], "nothing"), (["status", "area"], "nothing"), (["status", "area"], "an open"),
                                 (["status", "area"], "a crash"), (["a+b"], "nothing"), (["a+b"], "a crash")] {
            tearDown()
            setUp()
            func open() throws -> BlazeDBClient { try BlazeDBClient(name: "vacuum-secondary-index", fileURL: databaseURL, password: password) }
            let values = ["status": "open", "area": "west", "a+b": "both"], what = "\(fields), \(before) before the vacuum"
            func found(_ db: BlazeDBClient) throws -> Int {
                try db.collection.fetch(byIndexedFields: fields, values: fields.map { values[$0]! }).count
            }
            let record = BlazeDataRecord(values.mapValues { .string($0) })
            var db = try open()
            for _ in 0..<3 { _ = try db.insert(record) }
            try db.createIndex(on: fields)
            var layout = db.collection.mutationLayoutFromMemory()
            XCTAssertEqual(layout.secondaryIndexes.count, 1)
            layout.secondaryIndexDefinitions = [:]
            try db.close()
            try layout.saveSecure(to: db.collection.metaURL, signingKey: db.collection.encryptionKey)

            db = try open()
            XCTAssertEqual(db.collection.secondaryIndexDefinitions, [fields.joined(separator: "+"): fields], what)
            if before != "nothing" {
                try db.persist()
                let dead = db
                if before == "a crash" { dead.collection.store.simulateCrashForTests() } else { try dead.close() }
                db = try open()
            }
            XCTAssertEqual(try found(db), 3, what)
            _ = try db.vacuum() as Int
            XCTAssertEqual(try found(db), 3, what)
            if fields.count > 1 { _ = try db.insert(record) }
            try db.close()
            let last = try open()
            XCTAssertEqual(try found(last), fields.count > 1 ? 4 : 3, "\(what), opened again")
            try last.close()
        }
    }

    func testVacuumKeepsSecondaryIndexLookups() throws {
        let db = try BlazeDBClient(name: "vacuum-secondary-index", fileURL: databaseURL, password: password)
        defer { try? db.close() }

        try db.createIndex(on: "status")
        let openID = try db.insert(BlazeDataRecord([
            "name": .string("open-row"),
            "status": .string("open")
        ]))
        _ = try db.insert(BlazeDataRecord([
            "name": .string("closed-row"),
            "status": .string("closed")
        ]))

        XCTAssertEqual(try indexedNames(status: "open", in: db), ["open-row"])

        _ = try db.vacuum()

        XCTAssertEqual(try indexedNames(status: "open", in: db), ["open-row"])
        XCTAssertEqual(try indexedNames(status: "closed", in: db), ["closed-row"])
        XCTAssertEqual(try db.fetch(id: openID)?.storage["name"]?.stringValue, "open-row")

        _ = try db.insert(BlazeDataRecord([
            "name": .string("open-after"),
            "status": .string("open")
        ]))
        XCTAssertEqual(try indexedNames(status: "open", in: db), ["open-after", "open-row"])

        try db.close()
        let reopened = try BlazeDBClient(name: "vacuum-secondary-index", fileURL: databaseURL, password: password)
        defer { try? reopened.close() }
        XCTAssertEqual(try indexedNames(status: "open", in: reopened), ["open-after", "open-row"])
    }

    private func indexedNames(status: String, in db: BlazeDBClient) throws -> [String] {
        try db.collection.fetch(byIndexedField: "status", value: status)
            .compactMap { $0.storage["name"]?.stringValue }
            .sorted()
    }
}
