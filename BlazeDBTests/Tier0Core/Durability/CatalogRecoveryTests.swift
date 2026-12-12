//
//  CatalogRecoveryTests.swift
//  BlazeDB
//
//  A missing or corrupt catalog must not hide records that are still on disk,
//  including records stored past a run of deleted pages.

import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class CatalogRecoveryTests: XCTestCase {
    private let password = "CatalogRecovery-Test-2026!"

    override func setUp() {
        super.setUp()
        BlazeDBClient.clearCachedKey()
        QueryCache.shared.clearAll()
    }

    override func tearDown() {
        BlazeDBClient.clearCachedKey()
        super.tearDown()
    }

    func testMissingCatalogRebuildsRecordsFromPages() throws {
        let url = try makeDatabaseURL()
        defer { removeDatabase(at: url) }

        var ids: [UUID] = []
        var db: BlazeDBClient? = try openDatabase(at: url)
        for value in 0..<3 {
            ids.append(try db!.insert(BlazeDataRecord(["value": .int(value)])))
        }
        try db!.persist()
        try db!.close()
        db = nil

        try FileManager.default.removeItem(at: metaURL(for: url))
        BlazeDBClient.clearCachedKey()

        db = try openDatabase(at: url)
        for (index, id) in ids.enumerated() {
            let record = try XCTUnwrap(db!.fetch(id: id))
            XCTAssertEqual(record.storage["value"]?.intValue, index)
        }
        XCTAssertEqual(try db!.fetchAll().count, ids.count)
        try db?.close()
    }

    func testCorruptCatalogKeepsRecordsPastDeletedPageHoles() throws {
        let url = try makeDatabaseURL()
        defer { removeDatabase(at: url) }

        var db: BlazeDBClient? = try openDatabase(at: url)
        var ids: [UUID] = []
        for value in 0..<16 {
            ids.append(try db!.insert(BlazeDataRecord(["value": .int(value)])))
        }
        for id in ids.prefix(11) {
            try db!.delete(id: id)
        }
        let survivors = Array(ids.dropFirst(11))
        try db!.persist()
        try db!.close()
        db = nil

        // Delete zeros a page, then close replays the older WAL image back onto it.
        // Punch real holes into the leading pages so recovery has to read past them.
        let pageSize = 4096
        let holeBytes = Data(repeating: 0, count: pageSize * 11)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: holeBytes)
        try handle.close()

        try Data(repeating: 0xFF, count: 64).write(to: metaURL(for: url))
        BlazeDBClient.clearCachedKey()

        db = try openDatabase(at: url)
        for id in ids.prefix(11) {
            XCTAssertNil(try db!.fetch(id: id))
        }
        for (offset, id) in survivors.enumerated() {
            let record = try XCTUnwrap(db!.fetch(id: id))
            XCTAssertEqual(record.storage["value"]?.intValue, 11 + offset)
        }
        XCTAssertEqual(try db!.fetchAll().count, survivors.count)
        try db?.close()
    }

    func testRestoreKeepsPasswordSoTheNextInsertStaysSigned() throws {
        let url = try makeDatabaseURL()
        let backupURL = url.deletingLastPathComponent()
            .appendingPathComponent("backup-\(UUID().uuidString).blazedb")
        defer {
            removeDatabase(at: url)
            removeDatabase(at: backupURL)
        }

        var db: BlazeDBClient? = try openDatabase(at: url)
        var ids: [UUID] = []
        for value in 0..<16 {
            ids.append(try db!.insert(BlazeDataRecord(["value": .int(value)])))
        }
        for id in ids.prefix(11) {
            try db!.delete(id: id)
        }
        let survivors = Array(ids.dropFirst(11))
        try db!.persist()
        _ = try db!.backup(to: backupURL)
        _ = try db!.insert(BlazeDataRecord(["value": .int(999)]))
        try db!.persist()

        try db!.restore(from: backupURL)
        XCTAssertEqual(db!.collection.password, password)

        let inserted = try db!.insert(BlazeDataRecord(["value": .int(42)]))
        XCTAssertNoThrow(try StorageLayout.loadSecure(
            from: metaURL(for: url),
            signingKey: db!.encryptionKey,
            password: password,
            salt: db!.kdfSalt
        ))

        try db!.close()
        db = nil
        BlazeDBClient.clearCachedKey()

        db = try openDatabase(at: url)
        for (offset, id) in survivors.enumerated() {
            let record = try XCTUnwrap(db!.fetch(id: id))
            XCTAssertEqual(record.storage["value"]?.intValue, 11 + offset)
        }
        let restoredInsert = try XCTUnwrap(db!.fetch(id: inserted))
        XCTAssertEqual(restoredInsert.storage["value"]?.intValue, 42)
        XCTAssertEqual(try db!.fetchAll().count, survivors.count + 1)
        try db?.close()
    }

    private func makeDatabaseURL() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-recovery-\(UUID().uuidString).blazedb")
        removeDatabase(at: url)
        return url
    }

    private func openDatabase(at url: URL) throws -> BlazeDBClient {
        try BlazeDBClient(name: "CatalogRecovery", fileURL: url, password: password)
    }

    private func metaURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("meta")
    }

    private func removeDatabase(at url: URL) {
        let base = url.deletingPathExtension()
        for suffix in ["blazedb", "meta", "salt", "wal", "indexes"] {
            try? FileManager.default.removeItem(at: base.appendingPathExtension(suffix))
        }
        try? FileManager.default.removeItem(at: url)
    }
}
