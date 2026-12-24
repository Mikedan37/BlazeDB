import Foundation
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

/// Before ed458a9d the signed catalog listed each record's pages sorted. The chain order was only
/// in the unsigned copy next to it, and has to be taken from there when such a file is opened.
final class Build48PageOrderTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("build48-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // An app wrote the files, so derive the key as an app does. XCTest uses fewer iterations.
        KeyManager.setTestPBKDF2IterationsOverride(KeyManager.productionPBKDF2Iterations)
        BlazeDBClient.clearSessionKeys()
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearSessionKeys()
        try? FileManager.default.removeItem(at: dir)
    }

    /// See Tests/CompatibilityFixtures/seeker-ios-build-48/README.md for how the files were made.
    func testLongRecordOfBuild48CanBeReadAndStaysReadableAfterASave() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Tests/CompatibilityFixtures/seeker-ios-build-48")
        for ext in ["blazedb", "meta", "salt"] {
            try FileManager.default.copyItem(
                at: fixture.appendingPathComponent("build48.\(ext)"), to: dir.appendingPathComponent("build48.\(ext)")
            )
        }
        let small = try XCTUnwrap(UUID(uuidString: "D2AE1EEA-C16D-4BFF-923F-9709391FEDD3"))
        let long = try XCTUnwrap(UUID(uuidString: "1FB282A3-1E2D-419A-A71A-839434FA5A1E"))
        let text = "HEAD" + (0..<1_000).map { String(format: "%05d", $0) }.joined() + "TAIL"

        for open in 1...3 {
            let db = try BlazeDBClient(
                name: "build48", fileURL: dir.appendingPathComponent("build48.blazedb"), password: "Build48-Fixture-2026!"
            )
            XCTAssertEqual(try db.fetch(id: long)?.storage["text"]?.stringValue, text, "open \(open)")
            XCTAssertEqual(try db.fetch(id: small)?.storage["n"]?.intValue, 0, "open \(open)")
            XCTAssertEqual(try db.fetchAll().count, 1 + open, "open \(open)")
            // This save writes both page lists again.
            _ = try db.insert(BlazeDataRecord(["n": .int(open)]))
            try db.persist()
            try db.close()
        }
    }

    func testOnlyTheOrderComesFromTheUnsignedList() throws {
        let cases: [(signed: [Int], unsigned: [Int], expected: [Int])] = [
            ([2, 3, 5], [5, 2, 3], [5, 2, 3]),
            ([2, 3, 5], [5, 2], [2, 3, 5]), // a page is missing
            ([2, 3, 5], [5, 2, 4], [2, 3, 5]), // another page
            ([2, 3, 5], [5, 2, 3, 4], [2, 3, 5]), // one page more
            ([2, 3, 5], [5, 2, 3, 3], [2, 3, 5]), // a page twice
            ([2, 2, 5], [5, 2, 2], [2, 2, 5]), // a page twice in both lists
            ([0, 2, 5], [5, 0, 2], [0, 2, 5]), // page 0 cut the chain
            ([5, 2, 3], [2, 3, 5], [5, 2, 3]), // not sorted, so signed with its order
            ([4], [7], [4]),
        ]
        let ids = cases.map { _ in UUID() }
        let extra = UUID()
        let signed = StorageLayout(indexMap: Dictionary(uniqueKeysWithValues: zip(ids, cases.map(\.signed))))
        var unsigned = StorageLayout(indexMap: Dictionary(uniqueKeysWithValues: zip(ids, cases.map(\.unsigned))))
        unsigned.indexMap[extra] = [8, 6]

        let key = SymmetricKey(size: .bits256)
        let secure = try StorageLayout.SecureLayout.create(layout: signed, signingKey: key)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let meta = dir.appendingPathComponent("rules.meta")
        try encoder.encode(StorageLayout.SecureLayout(
            secureLayoutVersion: 2, layout: unsigned, signedPayload: secure.signedPayload,
            signature: secure.signature, signedAt: secure.signedAt
        )).write(to: meta)

        let loaded = try StorageLayout.loadSecure(from: meta, signingKey: key)
        for (id, one) in zip(ids, cases) {
            XCTAssertEqual(loaded.indexMap[id], one.expected, "signed \(one.signed), unsigned \(one.unsigned)")
        }
        XCTAssertNil(loaded.indexMap[extra], "a record that was not signed")
    }
}
