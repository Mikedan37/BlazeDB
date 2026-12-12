//
//  OverflowDegradedReadTests.swift
//  BlazeDBTests
//
//  After repeated overflow corruption, the read circuit breaker used to return
//  nil for every catalogued id. vacuum() compacts whatever fetch returns and
//  then deletes the pre-vacuum backup, so an unreadable store became an empty
//  database. Reads must fail closed and leave the files in place.
//

import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class OverflowDegradedReadTests: XCTestCase {
    private var databaseURL: URL!

    override func setUp() {
        super.setUp()
        databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("OverflowDegraded-\(UUID().uuidString).blazedb")
    }

    override func tearDown() {
        if let databaseURL {
            let base = databaseURL.deletingPathExtension()
            for ext in ["blazedb", "meta", "wal", "salt", "indexes", "vacuum.blazedb", "vacuum.meta", "vacuum_backup.blazedb", "vacuum_backup.meta", "vacuum_in_progress"] {
                try? FileManager.default.removeItem(at: base.appendingPathExtension(ext))
            }
            try? FileManager.default.removeItem(at: databaseURL)
        }
        super.tearDown()
    }

    func testDegradedOverflowReadsDoNotReportOrCompactRecordsAsMissing() throws {
        let db = try BlazeDBClient(
            name: "overflow-degraded",
            fileURL: databaseURL,
            password: UUID().uuidString + "aA1!"
        )
        defer { try? db.close() }

        let first = try db.insert(BlazeDataRecord(["marker": .string("keep-a")]))
        let second = try db.insert(BlazeDataRecord(["marker": .string("keep-b")]))
        try db.persist()

        setOverflowReadsDegraded(true, on: db)

        XCTAssertThrowsError(try db.fetch(id: first)) { error in
            XCTAssertTrue(isDegradedReadError(error), "fetch of a live id returned \(error)")
        }
        XCTAssertNil(try db.fetch(id: UUID()), "An id that was never inserted is still missing")
        XCTAssertThrowsError(try db.fetchAll()) { error in
            XCTAssertTrue(isDegradedReadError(error), "fetchAll returned \(error)")
        }
        XCTAssertThrowsError(try db.vacuum()) { error in
            XCTAssertTrue(isDegradedReadError(error), "vacuum returned \(error)")
        }

        setOverflowReadsDegraded(false, on: db)

        XCTAssertEqual(try marker(of: first, in: db), "keep-a")
        XCTAssertEqual(try marker(of: second, in: db), "keep-b")
        XCTAssertEqual(try db.fetchAll().count, 2)
    }

    private func setOverflowReadsDegraded(_ degraded: Bool, on db: BlazeDBClient) {
        let store = db.collection.store
        store.overflowCorruptionLock.lock()
        store.overflowReadDegradedMode = degraded
        store.overflowCorruptionLock.unlock()
    }

    private func isDegradedReadError(_ error: Error) -> Bool {
        let description = String(describing: error).lowercased()
        return description.contains("degraded") || description.contains("corrupted")
    }

    private func marker(of id: UUID, in db: BlazeDBClient) throws -> String? {
        guard let record = try db.fetch(id: id) else { return nil }
        if case let .string(value)? = record.storage["marker"] {
            return value
        }
        return nil
    }
}
