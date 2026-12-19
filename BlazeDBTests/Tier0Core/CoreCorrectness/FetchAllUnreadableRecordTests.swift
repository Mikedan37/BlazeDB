import Foundation
import XCTest
@testable import BlazeDBCore

/// A catalogued record that cannot be decoded must not disappear from
/// `fetchAll()` or be rewritten away by `vacuum()`.
final class FetchAllUnreadableRecordTests: XCTestCase {
    private let password = "FetchAllUnreadable-Test-2026!"
    private var databaseURL: URL!

    override func setUp() {
        super.setUp()
        BlazeDBClient.clearCachedKey()
        RecordCache.shared.clear()
        databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("FetchAllUnreadable-\(UUID().uuidString).blazedb")
    }

    override func tearDown() {
        BlazeDBClient.clearCachedKey()
        RecordCache.shared.clear()
        if let databaseURL {
            let sidecarBase = databaseURL.deletingPathExtension()
            for ext in ["meta", "wal", "salt", "backup"] {
                try? FileManager.default.removeItem(at: sidecarBase.appendingPathExtension(ext))
            }
            try? FileManager.default.removeItem(at: databaseURL)
        }
        super.tearDown()
    }

    func testFetchAllAndVacuumFailClosedWhenACataloguedPageIsCorrupt() throws {
        let db = try BlazeDBClient(name: "fetchall-unreadable", fileURL: databaseURL, password: password)
        let keepID = try db.insert(BlazeDataRecord([
            "marker": .string("keep"),
            "createdAt": .date(Date())
        ]))
        let corruptID = try db.insert(BlazeDataRecord([
            "marker": .string("corrupt-me"),
            "createdAt": .date(Date())
        ]))
        try db.persist()

        guard let pageIndex = db.collection.indexMap[corruptID]?.first else {
            XCTFail("Corrupt target was not catalogued")
            return
        }
        let metaURL = databaseURL.deletingPathExtension().appendingPathExtension("meta")
        try db.close()

        try corruptPage(at: pageIndex, in: databaseURL)

        do {
            let reopened = try BlazeDBClient(name: "fetchall-unreadable", fileURL: databaseURL, password: password)
            defer { try? reopened.close() }

            XCTAssertEqual(try reopened.fetch(id: keepID)?.storage["marker"]?.stringValue, "keep")

            XCTAssertThrowsError(try reopened.fetchAll()) { error in
                guard case BlazeDBError.corruptedData = error else {
                    XCTFail("fetchAll should fail closed on an unreadable catalogued record, got \(error)")
                    return
                }
            }

            XCTAssertThrowsError(try reopened.vacuum())

            XCTAssertEqual(reopened.collection.indexMap.count, 2)
            XCTAssertNotNil(reopened.collection.indexMap[keepID])
            XCTAssertNotNil(reopened.collection.indexMap[corruptID])
            XCTAssertEqual(try reopened.fetch(id: keepID)?.storage["marker"]?.stringValue, "keep")
        } catch {
            // Linux open runs field migration through fetchAll, so a corrupt
            // catalogued page fails closed before a client is returned.
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: databaseURL.path),
                "Fail-closed open must leave the live database file in place"
            )
            let metaAfter = try Data(contentsOf: metaURL)
            let metaText = String(decoding: metaAfter, as: UTF8.self)
            XCTAssertTrue(metaText.contains(keepID.uuidString), "Catalog must still name the intact record")
            XCTAssertTrue(metaText.contains(corruptID.uuidString), "Catalog must still name the unreadable record")
        }
    }

    func testOpenClientFetchAllAndVacuumFailClosedAfterPageCorruption() throws {
        let db = try BlazeDBClient(name: "fetchall-unreadable-open", fileURL: databaseURL, password: password)
        defer { try? db.close() }

        let keepID = try db.insert(BlazeDataRecord([
            "marker": .string("keep"),
            "createdAt": .date(Date())
        ]))
        let corruptID = try db.insert(BlazeDataRecord([
            "marker": .string("corrupt-me"),
            "createdAt": .date(Date())
        ]))
        try db.persist()

        guard let pageIndex = db.collection.indexMap[corruptID]?.first else {
            XCTFail("Corrupt target was not catalogued")
            return
        }

        try corruptPage(at: pageIndex, in: databaseURL)
        db.collection.store.pageCache.clear()
        db.collection.recordCache.remove(id: corruptID)
        db.collection.recordCache.remove(id: keepID)

        XCTAssertEqual(try db.fetch(id: keepID)?.storage["marker"]?.stringValue, "keep")
        XCTAssertThrowsError(try db.fetchAll()) { error in
            guard case BlazeDBError.corruptedData = error else {
                XCTFail("fetchAll should fail closed on an unreadable catalogued record, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try db.vacuum())
        XCTAssertEqual(db.collection.indexMap.count, 2)
        XCTAssertNotNil(db.collection.indexMap[keepID])
        XCTAssertNotNil(db.collection.indexMap[corruptID])
        XCTAssertEqual(try db.fetch(id: keepID)?.storage["marker"]?.stringValue, "keep")
    }

    private func corruptPage(at pageIndex: Int, in url: URL) throws {
        let pageSize = 4096
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(pageIndex * pageSize))
        try handle.write(contentsOf: Data(repeating: 0xFF, count: pageSize))
        try handle.synchronize()
    }
}
