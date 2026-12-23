import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// Open refuses a database whose catalog is damaged, missing or unreadable, and changes no file.
/// `recoverDatabase` writes what can be read to a new database.
final class DamagedCatalogTests: XCTestCase {
    private let password = "DamagedCatalog-2026!"
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("app.blazedb") }
    private var meta: URL { dir.appendingPathComponent("app.meta") }
    private var wal: URL { dir.appendingPathComponent("app.wal") }
    private var copy: URL { dir.appendingPathComponent("recovered.blazedb") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("damaged-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        BlazeDBClient.clearCachedKey()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        BlazeDBClient.clearCachedKey()
    }

    private func open(_ url: URL, password: String? = nil) throws -> BlazeDBClient {
        BlazeDBClient.clearCachedKey()
        return try BlazeDBClient(name: "app", fileURL: url, password: password ?? self.password)
    }

    private func files() throws -> [String: Data] {
        try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .reduce(into: [:]) { $0[$1.lastPathComponent] = try Data(contentsOf: $1) }
    }

    /// 40 records, the first 15 deleted, one updated, one of several pages. Returns the survivors.
    @discardableResult
    private func seed() throws -> [UUID: BlazeDataRecord] {
        let db = try open(url)
        var ids: [UUID] = []
        for i in 0..<40 {
            ids.append(try db.insert(BlazeDataRecord(["value": .int(i), "status": .string("s\(i % 3)")])))
        }
        try db.collection.createIndex(on: "status")
        for id in ids.prefix(15) { try db.delete(id: id) }
        try db.update(id: ids[20], with: BlazeDataRecord(["value": .int(2000), "status": .string("s1")]))
        try db.insert(BlazeDataRecord(["value": .int(1), "text": .string(String(repeating: "résumé ", count: 2500))]))
        try db.persist()
        let records = try db.fetchAll().reduce(into: [UUID: BlazeDataRecord]()) { $0[$1.storage["id"]!.uuidValue!] = $1 }
        try db.close()
        XCTAssertEqual(records.count, 26)
        return records
    }

    private func assertRefused(_ check: (BlazeDBError) -> Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try files()
        XCTAssertThrowsError(try open(url), file: file, line: line) { error in
            XCTAssertTrue((error as? BlazeDBError).map(check) ?? false, "unexpected error: \(error)", file: file, line: line)
        }
        XCTAssertEqual(try files(), before, "a refused open changed a file", file: file, line: line)
    }

    private func isCorruptCatalog(_ error: BlazeDBError) -> Bool {
        guard case .corruptedData(let location, _) = error else { return false }
        return location.hasSuffix("app.meta")
    }

    func testMissingCatalogIsRefused() throws {
        try seed()
        try FileManager.default.removeItem(at: meta)
        try assertRefused(isCorruptCatalog)
    }

    func testDamagedCatalogIsRefused() throws {
        try seed()
        let original = try Data(contentsOf: meta)
        for damaged in [Data("garbage".utf8), Data(), Data(original.prefix(original.count / 2))] {
            try damaged.write(to: meta)
            try assertRefused(isCorruptCatalog)
        }
    }

    func testMissingOrEmptyDataFileIsRefused() throws {
        try seed()
        let isMissingData: (BlazeDBError) -> Bool = {
            if case .corruptedData(let location, _) = $0 { return location.hasSuffix("app.blazedb") }
            return false
        }
        try Data().write(to: url)
        try assertRefused(isMissingData)
        try FileManager.default.removeItem(at: url)
        try assertRefused(isMissingData)
    }

    func testRefusalLeavesUnreplayedWALAlone() throws {
        let db = try open(url)
        for i in 0..<5 { try db.insert(BlazeDataRecord(["value": .int(i)])) }
        db.collection.store.simulateCrashForTests()
        XCTAssertGreaterThan(try Data(contentsOf: wal).count, 0, "the test needs a WAL to replay")
        try Data("garbage".utf8).write(to: meta)
        try assertRefused(isCorruptCatalog)
    }

    /// `.meta` has complete file protection on iOS, so it cannot be read while the device is locked.
    func testCatalogThatCannotBeReadForNowIsLeftAlone() throws {
        let records = try seed()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: meta.path)
        try XCTSkipIf((try? Data(contentsOf: meta)) != nil, "file permissions do not apply to this user")
        XCTAssertThrowsError(try open(url)) { error in
            guard case BlazeDBError.permissionDenied = error else { return XCTFail("unexpected error: \(error)") }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: meta.path)
        let db = try open(url)
        XCTAssertEqual(Set(try db.fetchAll().compactMap { $0.storage["id"]?.uuidValue }), Set(records.keys))
        try db.close()
    }

    func testRecoveryKeepsEveryLiveRecordAndNoDeletedOne() throws {
        let records = try seed()
        try FileManager.default.removeItem(at: meta)
        let before = try files()

        let report = try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy)
        XCTAssertEqual(report.recoveredRecords, records.count)
        XCTAssertEqual(report.unreadablePages, [])
        XCTAssertEqual(report.recordsWithOlderVersions, [])
        XCTAssertFalse(report.skippedWriteAheadLog)
        let after = try files()
        for (name, data) in before { XCTAssertEqual(after[name], data, "recovery changed \(name)") }

        // Deleting the large record must free its own pages only, and new records must not land on live ones.
        var db = try open(copy)
        XCTAssertEqual(try db.fetchAll().count, records.count)
        for (id, record) in records {
            let recovered = try db.fetch(id: id)?.storage
            for field in ["value", "status", "text"] { XCTAssertEqual(recovered?[field], record.storage[field]) }
            #if !BLAZEDB_LINUX_CORE
            // Linux does not store the schema version yet, so every open migrates there.
            XCTAssertEqual(recovered?.keys.sorted(), record.storage.keys.sorted())
            #endif
        }
        let large = try XCTUnwrap(records.first { $0.value.storage["text"] != nil }?.key)
        try db.delete(id: large)
        for i in 0..<60 { try db.insert(BlazeDataRecord(["value": .int(5000 + i)])) }
        try db.close()
        db = try open(copy)
        XCTAssertEqual(try db.fetchAll().count, records.count - 1 + 60)
        for (id, record) in records where id != large {
            XCTAssertEqual(try db.fetch(id: id)?.storage["value"], record.storage["value"])
        }
        try db.close()
    }

    func testRecoveryReportsWhatItCouldNotRead() throws {
        let records = try seed()
        let layoutDB = try open(url)
        let victim = try XCTUnwrap(layoutDB.collection.indexMap.first { $0.value.count > 1 })
        try layoutDB.close()
        var data = try Data(contentsOf: url)
        let lastPage = victim.value.last! * 4096
        data[lastPage + 100] ^= 0xFF
        try data.write(to: url)
        try Data("garbage".utf8).write(to: meta)

        let report = try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy)
        XCTAssertEqual(report.recoveredRecords, records.count - 1)
        XCTAssertEqual(Set(report.unreadablePages), Set(victim.value))
    }

    func testRecoveryIncludesCommittedWritesStillInTheWAL() throws {
        let db = try open(url)
        for i in 0..<5 { try db.insert(BlazeDataRecord(["value": .int(i)])) }
        db.collection.store.simulateCrashForTests()
        try FileManager.default.removeItem(at: meta)
        let report = try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy)
        XCTAssertEqual(report.recoveredRecords, 5)
    }

    func testRecoveryWithWrongPasswordLeavesNothingBehind() throws {
        try seed()
        try FileManager.default.removeItem(at: meta)
        let before = try files()
        XCTAssertThrowsError(try BlazeDBClient.recoverDatabase(at: url, password: "Another-Password-2026!", to: copy))
        XCTAssertEqual(try files(), before)
    }

    func testRecoveryRefusesToOverwriteOrCopyAnOpenDatabase() throws {
        try seed()
        XCTAssertThrowsError(try BlazeDBClient.recoverDatabase(at: url, password: password, to: url))
        let db = try open(url)
        XCTAssertThrowsError(try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        try db.close()
    }

    func testRecoveryKeepsIndexDefinitionsThatStillDecode() throws {
        try seed()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: meta)) as? [String: Any])
        object.removeValue(forKey: "signedPayload")
        try JSONSerialization.data(withJSONObject: object).write(to: meta)
        try assertRefused(isCorruptCatalog)
        let report = try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy)
        XCTAssertEqual(report.restoredIndexes, ["status"])
        let db = try open(copy)
        let expected = try db.fetchAll().filter { $0.storage["status"]?.stringValue == "s1" }.count
        XCTAssertEqual(try db.collection.fetch(byIndexedField: "status", value: "s1").count, expected)
        XCTAssertGreaterThan(expected, 0)
        try db.close()
    }
}
