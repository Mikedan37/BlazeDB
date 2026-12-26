import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

final class SecureLayoutSignatureTests: XCTestCase {
    private func tempMetaURL(_ name: String = UUID().uuidString) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("secure-layout-\(name).meta")
    }

    private func makeLayout() -> StorageLayout {
        StorageLayout(
            indexMap: [
                UUID(uuidString: "00000000-0000-0000-0000-000000000001")!: [1],
                UUID(uuidString: "00000000-0000-0000-0000-000000000002")!: [2],
                UUID(uuidString: "00000000-0000-0000-0000-000000000003")!: [3],
            ],
            nextPageIndex: 4,
            secondaryIndexes: [:],
            version: 1,
            encodingFormat: "blazeBinary",
            metaData: ["schemaVersion": .int(1)],
            fieldTypes: [:],
            secondaryIndexDefinitions: [:],
            searchIndex: nil,
            searchIndexedFields: []
        )
    }

    #if canImport(Darwin)
    /// A caller without an autorelease pool of its own (a command line tool, a loop on the main thread) must not
    /// collect memory with every save of the catalog. Before, about three objects per record stayed until its pool ended.
    func testRepeatedSavesLeaveNoTemporaryObjectsWithTheCaller() throws {
        func bytesInUse() -> Int {
            var statistics = malloc_statistics_t()
            malloc_zone_statistics(nil, &statistics)
            return Int(statistics.size_in_use)
        }
        let key = SymmetricKey(data: Data(repeating: 0x42, count: 32))
        let url = tempMetaURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var layout = makeLayout()
        for page in 0..<2_000 { layout.indexMap[UUID()] = [page + 10] }

        try autoreleasepool {       // stands for the caller's pool: it ends after all saves, not after each
            for _ in 0..<3 { try layout.saveSecure(to: url, signingKey: key) }      // what is created once
            // The whole process is measured, so other work in it counts too, and once it was 7 MB on CI. That does not come
            // back in every round. What a save leaves behind does.
            let rounds = try (0..<5).map { _ in
                let before = bytesInUse()
                for _ in 0..<30 { try layout.saveSecure(to: url, signingKey: key) }
                return Double(bytesInUse() - before) / 1_048_576
            }
            print("30 saves of a catalog with 2,000 records left these MB behind: \(rounds)")
            XCTAssertLessThan(rounds.min() ?? 99, 1.5, "without a pool of its own it was 12 MB in every round")
        }
        XCTAssertEqual(try StorageLayout.loadSecure(from: url, signingKey: key).indexMap.count, 2_003)
    }
    #endif

    func testLoadSecureUsesVerifiedSignedPayloadAsSourceOfTruth() throws {
        let key = SymmetricKey(data: Data(repeating: 0x42, count: 32))
        let layout = makeLayout()
        let secure = try StorageLayout.SecureLayout.create(layout: layout, signingKey: key)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(secure)) as? [String: Any])
        var tamperedLayout = try XCTUnwrap(object["layout"] as? [String: Any])
        tamperedLayout["nextPageIndex"] = 0
        tamperedLayout["indexMap"] = []
        object["layout"] = tamperedLayout
        let tamperedData = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])

        let url = tempMetaURL("signed-payload-source-of-truth")
        defer { try? FileManager.default.removeItem(at: url) }
        try tamperedData.write(to: url, options: .atomic)

        let loaded = try StorageLayout.loadSecure(from: url, signingKey: key)
        XCTAssertEqual(loaded.nextPageIndex, 4, "Verified signed payload must be authoritative over tampered wrapper layout.")
        XCTAssertEqual(loaded.indexMap.count, 3)
    }

    func testLoadSecureReadsLegacyV1WithoutSignedPayload() throws {
        let key = SymmetricKey(data: Data(repeating: 0x24, count: 32))
        // Keep v1 compatibility test deterministic by using an empty index map.
        let layout = StorageLayout(
            indexMap: [:],
            nextPageIndex: 0,
            secondaryIndexes: [:],
            version: 1,
            encodingFormat: "blazeBinary",
            metaData: [:],
            fieldTypes: [:],
            secondaryIndexDefinitions: [:],
            searchIndex: nil,
            searchIndexedFields: []
        )
        let unsignedV1 = StorageLayout.SecureLayout(
            secureLayoutVersion: 1,
            layout: layout,
            signedPayload: nil,
            signature: Data(),
            signedAt: Date()
        )
        let signature = try unsignedV1.expectedSignature(using: key)
        let secure = StorageLayout.SecureLayout(
            secureLayoutVersion: 1,
            layout: layout,
            signedPayload: nil,
            signature: signature,
            signedAt: Date()
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(secure)) as? [String: Any])
        // Simulate true legacy v1 payload shape (no explicit version or payload fields).
        object.removeValue(forKey: "secureLayoutVersion")
        object.removeValue(forKey: "signedPayload")
        let legacyData = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])

        let url = tempMetaURL("legacy-v1-compat")
        defer { try? FileManager.default.removeItem(at: url) }
        try legacyData.write(to: url, options: .atomic)

        let loaded = try StorageLayout.loadSecure(from: url, signingKey: key)
        XCTAssertEqual(loaded.nextPageIndex, layout.nextPageIndex)
        XCTAssertEqual(loaded.indexMap.count, layout.indexMap.count)
    }

    func testLoadSecureRejectsUnsignedPlainLayoutByDefault() throws {
        let key = SymmetricKey(data: Data(repeating: 0x11, count: 32))
        let layout = makeLayout()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let unsignedData = try encoder.encode(layout)

        let url = tempMetaURL("unsigned-default-reject")
        defer { try? FileManager.default.removeItem(at: url) }
        try unsignedData.write(to: url, options: .atomic)

        XCTAssertThrowsError(try StorageLayout.loadSecure(from: url, signingKey: key))
    }

    func testLoadSecureCanAllowUnsignedPlainLayoutForMigration() throws {
        let key = SymmetricKey(data: Data(repeating: 0x12, count: 32))
        let layout = makeLayout()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let unsignedData = try encoder.encode(layout)

        let url = tempMetaURL("unsigned-allowed-explicit")
        defer { try? FileManager.default.removeItem(at: url) }
        try unsignedData.write(to: url, options: .atomic)

        let loaded = try StorageLayout.loadSecure(
            from: url,
            signingKey: key,
            allowUnsignedLayoutFallback: true
        )
        XCTAssertEqual(loaded.nextPageIndex, layout.nextPageIndex)
        XCTAssertEqual(loaded.indexMap.count, layout.indexMap.count)
    }
}

