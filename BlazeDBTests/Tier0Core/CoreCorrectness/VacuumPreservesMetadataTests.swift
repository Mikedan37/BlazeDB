import Foundation
import XCTest
@testable import BlazeDBCore

/// Synchronous vacuum rewrites rows into a new collection. That collection's
/// catalog must keep the source metadata, or schema version and ordering flags
/// disappear and a later migration treats the database as unversioned.
final class VacuumPreservesMetadataTests: XCTestCase {
    private let password = "VacuumPreservesMetadata-Test-2026!"
    private var databaseURL: URL!

    override func setUp() {
        super.setUp()
        databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("VacuumPreservesMetadata-\(UUID().uuidString).blazedb")
    }

    override func tearDown() {
        if let databaseURL {
            let sidecarBase = databaseURL.deletingPathExtension()
            for ext in ["meta", "wal", "salt", "backup"] {
                try? FileManager.default.removeItem(at: sidecarBase.appendingPathExtension(ext))
            }
            try? FileManager.default.removeItem(at: databaseURL)
        }
        super.tearDown()
    }

    func testSyncVacuumKeepsSchemaVersion() throws {
        let db = try BlazeDBClient(name: "vacuum-metadata", fileURL: databaseURL, password: password)
        defer { try? db.close() }

        let id = try db.insert(BlazeDataRecord(["title": .string("keep")]))
        // Set the version after the insert. A version written earlier can be
        // replaced by the insert catalog save; vacuum must still keep the
        // version that is on disk when compaction starts.
        try db.setSchemaVersion(SchemaVersion(major: 3, minor: 2))
        XCTAssertEqual(try db.getSchemaVersion(), SchemaVersion(major: 3, minor: 2))

        _ = try db.vacuum()

        XCTAssertEqual(try db.getSchemaVersion(), SchemaVersion(major: 3, minor: 2))
        let record = try db.fetch(id: id)
        XCTAssertEqual(record?.storage["title"]?.stringValue, "keep")
    }
}
