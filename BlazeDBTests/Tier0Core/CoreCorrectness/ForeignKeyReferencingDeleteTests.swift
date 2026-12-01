//
//  ForeignKeyReferencingDeleteTests.swift
//  BlazeDBTests
//
//  A foreign key's ON DELETE action applies to the referenced row.
//  Deleting the referencing row must still remove that row.
//

import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class ForeignKeyReferencingDeleteTests: XCTestCase {
    private var dbURL: URL!
    private var db: BlazeDBClient!

    override func setUp() {
        super.setUp()
        dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("FKReferencingDelete-\(UUID().uuidString).blazedb")
        db = try! BlazeDBClient(
            name: "FKReferencingDelete",
            fileURL: dbURL,
            password: UUID().uuidString + "aA1!"
        )
    }

    override func tearDown() {
        try? db.close()
        let base = dbURL.deletingPathExtension()
        for ext in ["blazedb", "meta", "wal", "salt", "indexes"] {
            try? FileManager.default.removeItem(at: base.appendingPathExtension(ext))
        }
        try? FileManager.default.removeItem(at: dbURL)
        db = nil
        dbURL = nil
        super.tearDown()
    }

    func testDeleteReferencingRow_DefaultRestrict_RemovesTheRow() throws {
        db.addForeignKey(ForeignKey(
            name: "bug_user_fk",
            field: "userId",
            referencedCollection: "users"
        ))
        let userId = UUID()
        let bugId = try db.insert(BlazeDataRecord([
            "title": .string("orphan-candidate"),
            "userId": .uuid(userId)
        ]))

        try db.delete(id: bugId)

        XCTAssertNil(try db.fetch(id: bugId))
    }

    func testDeleteReferencingRow_Cascade_RemovesTheRow() throws {
        db.addForeignKey(ForeignKey(
            name: "bug_user_fk",
            field: "userId",
            referencedCollection: "users",
            onDelete: .cascade
        ))
        let bugId = try db.insert(BlazeDataRecord([
            "title": .string("cascade-child"),
            "userId": .uuid(UUID())
        ]))

        try db.delete(id: bugId)

        XCTAssertNil(try db.fetch(id: bugId))
        XCTAssertEqual(try db.fetchAll().count, 0)
    }
}
