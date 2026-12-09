import Foundation
import XCTest
@testable import BlazeDBCore

/// Legacy insert rebuilds the catalog from the in-memory record map. That layout
/// used to be saved with empty metadata, so schema version and ordering flags
/// disappeared after a successful insert and the next open treated the database
/// as unversioned.
final class InsertPreservesLayoutMetadataTests: XCTestCase {
    private let password = "InsertPreservesLayoutMetadata-2026!"
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("insert-preserves-metadata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testInsertKeepsSchemaVersionOrderingAndIndexDefinitions() throws {
        let url = tempDir.appendingPathComponent("records.blazedb")
        let db = try BlazeDBClient(name: "Metadata", fileURL: url, password: password)

        var meta = try db.collection.fetchMeta()
        meta["schema_version_major"] = .int(3)
        meta["schema_version_minor"] = .int(2)
        meta["supportsOrdering"] = .bool(true)
        meta["orderingFieldName"] = .string("position")
        try db.collection.updateMeta(meta)
        try db.collection.createIndex(on: "status")

        let first = try db.insert(BlazeDataRecord(["status": .string("open"), "position": .double(1)]))
        let second = try db.insert(BlazeDataRecord(["status": .string("closed"), "position": .double(2)]))
        try db.close()

        let reopened = try BlazeDBClient(name: "Metadata", fileURL: url, password: password)
        defer { try? reopened.close() }

        let saved = try reopened.collection.fetchMeta()
        XCTAssertEqual(saved["schema_version_major"]?.intValue, 3)
        XCTAssertEqual(saved["schema_version_minor"]?.intValue, 2)
        XCTAssertEqual(saved["supportsOrdering"]?.boolValue, true)
        XCTAssertEqual(saved["orderingFieldName"]?.stringValue, "position")
        XCTAssertEqual(try reopened.getSchemaVersion(), SchemaVersion(major: 3, minor: 2))
        XCTAssertEqual(reopened.collection.secondaryIndexDefinitions["status"], ["status"])

        let open = try reopened.collection.fetch(byIndexedField: "status", value: "open")
        XCTAssertEqual(open.count, 1)
        XCTAssertEqual(open.first?.storage["id"]?.uuidValue, first)

        let closed = try reopened.fetch(id: second)
        XCTAssertEqual(closed?.storage["status"]?.stringValue, "closed")
        XCTAssertEqual(try reopened.fetchAll().count, 2)
    }
}
