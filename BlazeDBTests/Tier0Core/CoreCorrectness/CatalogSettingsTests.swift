import XCTest
@testable import BlazeDBCore

/// The catalog also stores settings. Writing records must not drop them, and a failed save must
/// not replace the catalog.
final class CatalogSettingsTests: XCTestCase {
    private let password = "CatalogSettings-2026!"
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("app.blazedb") }

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        try? FileManager.default.removeItem(at: dir)
    }

    private func open() throws -> BlazeDBClient { try BlazeDBClient(name: "app", fileURL: url, password: password) }

    private func onDisk(_ db: BlazeDBClient) throws -> StorageLayout {
        try StorageLayout.loadSecure(from: db.metaURL, signingKey: db.collection.encryptionKey)
    }

    func testEveryKindOfWriteKeepsTheSettings() throws {
        for mvcc in [false, true] {
            let db = try open()
            if mvcc { db.setMVCCEnabled(true) }
            var meta = try db.collection.fetchMeta()
            meta["custom"] = .string("keep")
            try db.collection.updateMeta(meta)
            try db.collection.createIndex(on: ["status", "value"])
            let row = BlazeDataRecord(["status": .string("open"), "value": .int(1), "title": .string("Engineer")])
            let vacuum: () throws -> Int = db.vacuum
            let writes: [(String, () throws -> Void)] = [
                ("insert", { try db.insert(row) }),
                ("insertMany", { _ = try db.insertMany([row, row, row]) }),
                ("update", { try db.update(id: db.collection.indexMap.keys.first!, with: row) }),
                ("delete", { try db.delete(id: db.collection.indexMap.keys.first!) }),
                ("persist", { try db.persist() }),
                ("vacuum", { _ = try vacuum() }),
            ]
            for (name, write) in writes {
                try write()
                let saved = try onDisk(db)
                XCTAssertEqual(saved.metaData["custom"], .string("keep"), "\(name), mvcc=\(mvcc)")
                XCTAssertEqual(saved.metaData["schemaVersion"], meta["schemaVersion"], "\(name), mvcc=\(mvcc)")
                XCTAssertEqual(saved.secondaryIndexDefinitions.values.map { $0 }, [["status", "value"]], "\(name), mvcc=\(mvcc)")
            }
            try db.close()
            let again = try open()
            XCTAssertEqual(try again.collection.fetchMeta()["custom"], .string("keep"))
            XCTAssertEqual(try again.collection.fetch(byIndexedFields: ["status", "value"], values: ["open", 1]).count, try again.fetchAll().count)
            try again.close()
            try tearDownAndRestart()
        }
    }

    #if !BLAZEDB_LINUX_CORE
    func testSearchSettingsSurviveInsertsAndVacuum() throws {
        var db = try open()
        try db.collection.enableSearch(on: ["title"])
        try db.insert(BlazeDataRecord(["title": .string("alpha")]))
        _ = try db.insertMany([BlazeDataRecord(["title": .string("beta")])])
        let vacuum: () throws -> Int = db.vacuum
        _ = try vacuum()
        try db.close()
        db = try open()
        XCTAssertTrue(try db.collection.isSearchEnabled())
        XCTAssertEqual(try db.collection.getSearchStats()?.totalRecords, 2)
        try db.close()
    }
    #endif

    #if DEBUG
    func testFailedMetadataSaveLeavesTheCatalogAlone() throws {
        let db = try open()
        try db.insert(BlazeDataRecord(["value": .int(1)]))
        try db.persist()
        let before = try Data(contentsOf: db.metaURL)
        setenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE", "1", 1)
        XCTAssertThrowsError(try db.collection.updateMeta(["custom": .int(1)]))
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        XCTAssertEqual(try Data(contentsOf: db.metaURL), before)
        XCTAssertNil(try db.collection.fetchMeta()["custom"])
        XCTAssertEqual(try db.fetchAll().count, 1)
        try db.close()
    }
    #endif

    private func tearDownAndRestart() throws {
        tearDown()
        try setUpWithError()
    }
}
