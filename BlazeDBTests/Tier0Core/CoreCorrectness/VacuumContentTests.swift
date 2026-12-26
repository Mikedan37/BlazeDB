import Foundation
import XCTest
@testable import BlazeDBCore

#if !canImport(Darwin)
private func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }
#endif

/// `vacuum()` copies every record into a new file. The copy has to have the same fields.
final class VacuumContentTests: XCTestCase {
    private var dir: URL!
    private let password = "Vacuum-Content-2026!"

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vacuum-content-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func open(project: String = "Default") throws -> BlazeDBClient {
        try BlazeDBClient(name: "app", fileURL: dir.appendingPathComponent("app.blazedb"), password: password, project: project)
    }
    private func contents(_ db: BlazeDBClient) throws -> [UUID: [String: BlazeDocumentField]] {
        Dictionary(uniqueKeysWithValues: try db.collection.fetchAll().map { ($0.storage["id"]!.uuidValue!, $0.storage) })
    }
    private func differences(_ a: [UUID: [String: BlazeDocumentField]], _ b: [UUID: [String: BlazeDocumentField]]) -> [String] {
        var out: [String] = []
        for id in Set(a.keys).union(b.keys) {
            guard let x = a[id], let y = b[id] else { out.append("record \(a[id] == nil ? "added" : "lost")"); continue }
            for key in Set(x.keys).union(y.keys) where x[key] != y[key] {
                out.append("\(key): \(x[key].map { "\($0)" } ?? "none") became \(y[key].map { "\($0)" } ?? "none")")
            }
        }
        return out.sorted()
    }

    /// `update(id:with:)` replaces the whole record. A record without `createdAt` has none, and must not get one.
    func testVacuumDoesNotAddACreationDate() throws {
        let db = try open()
        let id = try db.insert(BlazeDataRecord(["title": .string("a")]))
        try db.update(id: id, with: BlazeDataRecord(["title": .string("b")]))
        let before = try contents(db)
        XCTAssertNil(before[id]?["createdAt"])
        _ = try db.vacuum() as Int
        XCTAssertEqual(differences(before, try contents(db)), [])
        try db.close()
    }

    /// `insert` puts the project of the database into the field `project`. An app can change it afterwards.
    func testVacuumKeepsAFieldNamedProject() throws {
        let db = try open()
        let id = try db.insert(BlazeDataRecord(["title": .string("a")]))
        try db.updateFields(id: id, fields: ["project": .string("Apollo")])
        let before = try contents(db)
        XCTAssertEqual(before[id]?["project"], .string("Apollo"))
        _ = try db.vacuum() as Int
        XCTAssertEqual(differences(before, try contents(db)), [])
        try db.close()
    }

    /// The same when the file is opened under another project than the one that wrote the record.
    func testVacuumKeepsTheProjectOfEachRecord() throws {
        var db = try open(project: "one")
        _ = try db.insert(BlazeDataRecord(["title": .string("a")]))
        try db.close()
        db = try open(project: "two")
        _ = try db.insert(BlazeDataRecord(["title": .string("b")]))
        let before = try contents(db)
        XCTAssertEqual(try db.collection.fetchAll(byProject: "one").count, 1)
        _ = try db.vacuum() as Int
        XCTAssertEqual(try db.collection.fetchAll(byProject: "one").count, 1)
        XCTAssertEqual(differences(before, try contents(db)), [])
        try db.close()
    }

    /// Every type, empty values, nested values, a large record, a soft-deleted one.
    func testVacuumKeepsEveryTypeOfValue() async throws {
        let db = try open()
        var ids: [UUID] = []
        let values: [String: BlazeDocumentField] = [
            "text": .string("ä 日本 🙂"), "empty": .string(""), "int": .int(-7), "whole": .double(3), "tiny": .double(0.1 + 0.2),
            "yes": .bool(true), "no": .bool(false), "date": .date(Date(timeIntervalSinceReferenceDate: 1234.56789)), "uuid": .uuid(UUID()),
            "data": .data(Data([0, 1, 0, 255])), "noData": .data(Data()), "vector": .vector([1, 0.5, -2]), "nothing": .null,
            "list": .array([.int(1), .string(""), .null, .array([.double(2)])]), "emptyList": .array([]),
            "map": .dictionary(["a": .int(1), "b": .dictionary(["c": .bool(false)])]), "emptyMap": .dictionary([:])
        ]
        ids.append(try { try db.insert(BlazeDataRecord(values)) }())
        ids.append(try { try db.insert(BlazeDataRecord(["big": .data(Data((0..<30_000).map { UInt8($0 % 251) }))])) }())
        ids.append(try { try db.insert(BlazeDataRecord(["title": .string("soft")])) }())
        try { try db.softDelete(id: ids[2]) }()
        _ = try { try db.insertMany([BlazeDataRecord(["title": .string("many")])]) }()
        let before = try contents(db)
        XCTAssertEqual(before.count, 4)
        _ = try { try db.vacuum() as Int }()
        XCTAssertEqual(differences(before, try contents(db)), [])
        let _: VacuumStats = try await db.vacuum()
        XCTAssertEqual(differences(before, try contents(db)), [])
        try { try db.close() }()
        let again = try open()
        XCTAssertEqual(differences(before, try contents(again)), [])
        try { try again.close() }()
    }

    /// Only `BlazeDBManager` gives apps lookups in an index, and it has no `vacuum()`. So its users open the database with
    /// `BlazeDBClient` for that. The records carry the name under which the manager mounted it.
    func testADatabaseOfTheManagerKeepsItsProject() throws {
        let url = dir.appendingPathComponent("managed.blazedb")
        for project in ["notes", "Default"] {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let manager = BlazeDBManager()
            try autoreleasepool {
                let notes = try manager.mountDatabase(named: "notes", fileURL: url, password: password)
                try notes.createIndex(on: "tag")
                for i in 0..<6 { _ = try notes.insert(BlazeDataRecord(["tag": .string("t\(i % 2)")])) }
                XCTAssertEqual(try notes.fetchAll(byProject: "notes").count, 6)
                try notes.persist()
            }
            manager.unmountAllDatabases()

            let db = try BlazeDBClient(name: "notes", fileURL: url, password: password, project: project)
            _ = try db.vacuum() as Int
            try db.close()

            try autoreleasepool {
                let notes = try manager.mountDatabase(named: "notes", fileURL: url, password: password)
                XCTAssertEqual(try notes.fetch(byIndexedField: "tag", value: "t1").count, 3)
                XCTAssertEqual(try notes.fetchAll(byProject: "notes").count, 6, "vacuumed with project \(project)")
            }
            manager.unmountAllDatabases()
        }
    }
}
