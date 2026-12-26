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
    /// index and no definition.
    func testVacuumKeepsAnIndexWithoutADefinition() throws {
        func open() throws -> BlazeDBClient { try BlazeDBClient(name: "vacuum-secondary-index", fileURL: databaseURL, password: password) }
        func found(_ db: BlazeDBClient) throws -> Int {
            try db.collection.fetch(byIndexedFields: ["area", "status"], values: ["west", "open"]).count
        }
        let db = try open()
        try db.createIndex(on: ["area", "status"])
        let record = BlazeDataRecord(["area": .string("west"), "status": .string("open")])
        for _ in 0..<3 { _ = try db.insert(record) }
        var layout = db.collection.mutationLayoutFromMemory()
        XCTAssertEqual(layout.secondaryIndexes.count, 1)
        layout.secondaryIndexDefinitions = [:]
        try db.close()
        try layout.saveSecure(to: db.collection.metaURL, signingKey: db.collection.encryptionKey)

        let reopened = try open()
        XCTAssertEqual(reopened.collection.secondaryIndexDefinitions, ["area+status": ["area", "status"]])
        XCTAssertEqual(try found(reopened), 3)
        _ = try reopened.vacuum() as Int
        XCTAssertEqual(try found(reopened), 3)
        _ = try reopened.insert(record)
        try reopened.close()
        let last = try open()
        defer { try? last.close() }
        XCTAssertEqual(try found(last), 4)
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
