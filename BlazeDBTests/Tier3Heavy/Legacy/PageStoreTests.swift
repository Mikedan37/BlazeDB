//  PageStoreTests.swift
//  BlazeDB
//  Created by Michael Danylchuk on 6/15/25.
//
//  TIER 3 — Legacy / Internal / Non-blocking
//  This test accesses internal PageStore APIs and storage internals.
//  It is NOT part of production gate tests and may fail without blocking releases.

import XCTest
@testable import BlazeDBCore
#if canImport(CryptoKit)
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#else
import Crypto
#endif

final class PageStoreTests: XCTestCase {

    var directory: URL!
    var tempURL: URL!
    var key: SymmetricKey!
    var store: PageStore!

    override func setUpWithError() throws {
        // Its own directory: a log left next to a shared path belongs to another key, and open refuses it.
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("PageStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempURL = directory.appendingPathComponent("test.blz")
        key = SymmetricKey(size: .bits256)
        store = try PageStore(fileURL: tempURL, key: key)
    }

    override func tearDownWithError() throws {
        store?.close()
        store = nil
        try? FileManager.default.removeItem(at: directory)
    }

    func testWriteAndReadPage() throws {
        let original = "This is a 🔥 test record.".data(using: .utf8)!
        try store.writePage(index: 0, plaintext: original)

        let readBack = try store.readPage(index: 0)
        XCTAssertEqual(readBack, original, "Decrypted data should match original")
    }

    func testInvalidRead() throws {
        let result = try store.readPage(index: 99)
        XCTAssertNil(result, "Reading a non-existent page should return nil")
    }

    func testPageTooLargeThrows() throws {
        let tooBig = Data(repeating: 0x01, count: 4096)
        XCTAssertThrowsError(try store.writePage(index: 1, plaintext: tooBig))
    }
}
