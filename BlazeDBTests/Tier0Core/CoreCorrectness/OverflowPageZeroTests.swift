//
//  OverflowPageZeroTests.swift
//  BlazeDB_Tier0 — page 0 is a real page and the overflow end-of-chain sentinel.
//

import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class OverflowPageZeroTests: XCTestCase {
    private var dbURL: URL!
    private var password: String { "OverflowPageZero-Pass_123!" }

    override func setUpWithError() throws {
        try super.setUpWithError()
        dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("OverflowPageZero-\(UUID().uuidString).blazedb")
        try? FileManager.default.removeItem(at: dbURL)
    }

    override func tearDownWithError() throws {
        if let dbURL {
            let base = dbURL.deletingPathExtension()
            for ext in ["blazedb", "meta", "wal", "salt", "indexes"] {
                try? FileManager.default.removeItem(at: base.appendingPathExtension(ext))
            }
            try? FileManager.default.removeItem(at: dbURL)
        }
        try super.tearDownWithError()
    }

    func testPageStore_chainStartsAtPageZero_roundTrips() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("page-zero-start-\(UUID().uuidString).blazedb")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try PageStore(fileURL: url, key: SymmetricKey(size: .bits256))
        defer { store.close() }

        let payload = Data(repeating: 0xAB, count: 5_000)
        let pages = try store.writePageWithOverflow(index: 1, plaintext: payload, allocatePage: { 0 })
        XCTAssertEqual(pages, [1, 0])

        let read = try store.readPageWithOverflow(index: 1)
        XCTAssertEqual(read, payload)
        XCTAssertEqual(store.validateOverflowChain(rootPageID: 1), .valid)
    }

    func testPageStore_chainContinuesAtPageZero_roundTrips() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("page-zero-continue-\(UUID().uuidString).blazedb")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try PageStore(fileURL: url, key: SymmetricKey(size: .bits256))
        defer { store.close() }

        // Main page plus two overflow pages. The second overflow page is page 0,
        // which is also the on-disk end-of-chain sentinel.
        let payload = Data(repeating: 0xCD, count: 12_000)
        var allocation = 0
        let pages = try store.writePageWithOverflow(index: 1, plaintext: payload) {
            allocation += 1
            return allocation == 2 ? 0 : 2
        }
        XCTAssertEqual(pages, [1, 2, 0])

        let read = try store.readPageWithOverflow(index: 1)
        XCTAssertEqual(read, payload)
        XCTAssertEqual(store.validateOverflowChain(rootPageID: 1), .valid)
        XCTAssertFalse(store.scanForOrphanOverflowPages().contains(0))
    }

    func testReusedPageZeroOverflow_roundTripsAndSurvivesReopen() throws {
        var db = try openDB()
        let first = try db.insert(smallRecord(name: "first"))
        let second = try db.insert(smallRecord(name: "second"))
        let kept = try db.insert(smallRecord(name: "kept"))
        try db.delete(id: second)
        try db.delete(id: first)

        let payload = String(repeating: "Z", count: 12_000)
        let largeID = try db.insert(BlazeDataRecord([
            "name": .string("large"),
            "payload": .string(payload),
        ]))
        let pages = try XCTUnwrap(db.collection.indexMap[largeID])
        XCTAssertTrue(pages.contains(0), "reused page 0 was not part of the overflow chain: \(pages)")
        try db.persist()

        let fetched = try XCTUnwrap(db.fetch(id: largeID))
        XCTAssertEqual(fetched.storage["payload"]?.stringValue, payload)
        XCTAssertEqual(try XCTUnwrap(db.fetch(id: kept)).storage["name"]?.stringValue, "kept")
        try db.close()

        db = try openDB()
        XCTAssertEqual(db.collection.indexMap[largeID], pages, "reopen reordered the overflow chain")
        let reopened = try XCTUnwrap(db.fetch(id: largeID))
        XCTAssertEqual(reopened.storage["payload"]?.stringValue, payload)
        XCTAssertEqual(try XCTUnwrap(db.fetch(id: kept)).storage["name"]?.stringValue, "kept")
        XCTAssertNil(try db.fetch(id: first))
        XCTAssertNil(try db.fetch(id: second))
        try db.close()
    }

    private func openDB() throws -> BlazeDBClient {
        try BlazeDBClient(name: "overflow_page_zero", fileURL: dbURL, password: password)
    }

    private func smallRecord(name: String) -> BlazeDataRecord {
        BlazeDataRecord(["name": .string(name)])
    }
}
