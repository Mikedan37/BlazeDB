import Foundation
import XCTest
@testable import BlazeDBCore

/// The internal migration runs once: its version is stored in the layout metadata,
/// next to keys that belong to others and must survive the save.
final class InternalMigrationVersionTests: XCTestCase {
    private let password = "InternalMigrationVersion-Test-2026!"
    private var tempDir: URL!
    private var savedPBKDF2IterationsOverride: Int?

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedPBKDF2IterationsOverride = KeyManager.currentTestPBKDF2IterationsOverride()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("internal-migration-version-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(savedPBKDF2IterationsOverride)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func openDatabase() throws -> BlazeDBClient {
        try BlazeDBClient(
            name: "internal-migration-version",
            fileURL: tempDir.appendingPathComponent("db.blazedb"),
            password: password
        )
    }

    func testCurrentVersionIsNotMigratedAgain() throws {
        let first = try openDatabase()
        let id = try first.insert(BlazeDataRecord(["title": .string("a")]))
        try first.close()

        // An insert saves a layout without metadata, so this open migrates and the next one is under test.
        let second = try openDatabase()
        XCTAssertEqual(try second.collection.fetchMeta()["schemaVersion"], .int(1))
        // The migration adds a missing createdAt, so a repeated one would bring it back.
        try second.update(id: id, with: BlazeDataRecord(["title": .string("b")]))
        try second.close()

        let third = try openDatabase()
        defer { try? third.close() }
        let record = try XCTUnwrap(third.fetch(id: id))
        XCTAssertEqual(record.storage["title"], .string("b"))
        XCTAssertNil(record.storage["createdAt"])
    }

    func testMigrationKeepsOtherMetadata() throws {
        let first = try openDatabase()
        try first.setSchemaVersion(SchemaVersion(major: 3, minor: 2))
        var unversioned = try first.collection.fetchMeta()
        unversioned["schemaVersion"] = nil
        unversioned["custom_key"] = .string("keep")
        try first.collection.updateMeta(unversioned)
        try first.close()

        let second = try openDatabase()
        defer { try? second.close() }
        var expected = unversioned
        expected["schemaVersion"] = .int(1)
        XCTAssertEqual(try second.collection.fetchMeta(), expected)
        XCTAssertEqual(try second.getSchemaVersion(), SchemaVersion(major: 3, minor: 2))
    }
}
