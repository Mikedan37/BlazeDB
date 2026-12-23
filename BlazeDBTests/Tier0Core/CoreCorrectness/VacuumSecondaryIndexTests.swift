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
