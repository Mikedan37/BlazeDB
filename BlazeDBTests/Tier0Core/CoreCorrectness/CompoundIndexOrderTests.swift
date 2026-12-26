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

/// The signed catalog lists the fields of an index sorted. Their order is only in the name of the
/// index, and everything that fills an index again after a load needs it.
final class CompoundIndexOrderTests: XCTestCase {
    private let password = "CompoundIndexOrder-2026!"
    private let fields = ["status", "priority"]
    private let index = "status+priority"
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("app.blazedb") }
    private var meta: URL { dir.appendingPathComponent("app.meta") }

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("index-order-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        try? FileManager.default.removeItem(at: dir)
    }

    private func open(_ file: URL? = nil) throws -> BlazeDBClient {
        try BlazeDBClient(name: "app", fileURL: file ?? url, password: password)
    }

    private func row(_ status: String, _ priority: Int) -> BlazeDataRecord {
        BlazeDataRecord(["status": .string(status), "priority": .int(priority)])
    }

    private func find(_ status: String, _ priority: Int, in db: BlazeDBClient) throws -> Set<UUID> {
        Set(try db.collection.fetch(byIndexedFields: fields, values: [status, priority]).compactMap { $0.storage["id"]?.uuidValue })
    }

    /// An older version could save an index that it had filled in the wrong order. Open keeps its entries.
    func testVacuumAfterAReopenKeepsTheIndexAndRepairsItsKeys() throws {
        var db = try open()
        try db.createIndex(on: fields)
        let id = try db.insert(row("open", 10))
        try db.close()
        var layout = try StorageLayout.loadSecure(from: meta, signingKey: db.encryptionKey)
        layout.secondaryIndexes = [index: [CompoundIndexKey([.int(10), .string("open")]): [id]]]
        try layout.saveSecure(to: meta, signingKey: db.encryptionKey)
        db = try open()
        defer { try? db.close() }
        XCTAssertEqual(try find("open", 10, in: db), [], "the test needs an index with wrong keys")
        _ = try db.vacuum()
        XCTAssertEqual(db.collection.secondaryIndexes, [index: [CompoundIndexKey([.string("open"), .int(10)]): [id]]])
    }

    // MARK: - Indexes that open fills from the records

    /// Two open records and a closed one. The process dies before the last two are in the catalog.
    private func openAfterACrash(_ check: (BlazeDBClient, _ open: [UUID], _ closed: UUID) throws -> Void) throws {
        var db = try open()
        try db.createIndex(on: fields)
        let first = try db.insert(row("open", 10))
        try db.close()
        db = try open()
        let second = try db.insert(row("open", 10))
        let closed = try db.insert(row("closed", 10))
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            let reopened = try open()
            defer { try? reopened.close() }
            try check(reopened, [first, second], closed)
        }
    }

    func testLookupAfterACrashFindsEveryRecord() throws {
        try openAfterACrash { db, open, closed in
            XCTAssertEqual(try find("open", 10, in: db), Set(open))
            XCTAssertEqual(try find("closed", 10, in: db), [closed])
        }
    }

    /// Both fields hold text, so a key in the wrong order is the right key of the other record.
    func testLookupAfterACrashDoesNotSwapTheValues() throws {
        let db = try open()
        try db.createIndex(on: ["to", "from"])
        let there = try db.insert(BlazeDataRecord(["to": .string("Rome"), "from": .string("Oslo")]))
        _ = try db.insert(BlazeDataRecord(["to": .string("Oslo"), "from": .string("Rome")]))
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            let reopened = try open()
            defer { try? reopened.close() }
            let found = try reopened.collection.fetch(byIndexedFields: ["to", "from"], values: ["Rome", "Oslo"])
            XCTAssertEqual(found.compactMap { $0.storage["id"]?.uuidValue }, [there])
        }
    }

    func testUpdateAndDeleteAfterACrashLeaveNoOldEntry() throws {
        try openAfterACrash { db, open, closed in
            try db.update(id: open[0], with: row("open", 20))
            try db.delete(id: open[1])
            XCTAssertEqual(db.collection.secondaryIndexes[index], [
                CompoundIndexKey([.string("open"), .int(20)]): [open[0]],
                CompoundIndexKey([.string("closed"), .int(10)]): [closed],
            ])
        }
    }

    func testLookupInARecoveredDatabaseFindsTheRecord() throws {
        let db = try open()
        try db.createIndex(on: fields)
        let id = try db.insert(row("open", 10))
        try db.close()
        let copy = dir.appendingPathComponent("copy.blazedb")
        XCTAssertEqual(try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy).restoredIndexes, [index])
        let recovered = try open(copy)
        defer { try? recovered.close() }
        XCTAssertEqual(try find("open", 10, in: recovered), [id])
    }

    /// 2.8.2 could leave an unsigned catalog behind, with the sorted fields of an earlier load.
    func testLookupAfterOpeningAnUnsignedCatalogFindsTheRecord() throws {
        var db = try open()
        try db.createIndex(on: fields)
        let id = try db.insert(row("open", 10))
        try db.close()
        var layout = try StorageLayout.loadSecure(from: meta, signingKey: db.encryptionKey)
        layout.secondaryIndexDefinitions = [index: fields.sorted()]
        try layout.save(to: meta)
        XCTAssertNotNil(StorageLayout.unsignedLayout(at: meta), "the test needs an unsigned catalog")
        db = try open()
        defer { try? db.close() }
        XCTAssertEqual(try find("open", 10, in: db), [id])
    }

    // MARK: - The load itself

    func testTheOrderComesFromTheNameOnlyWhenItHasTheSameFields() throws {
        let cases: [(name: String, saved: [String], expected: [String])] = [
            ("status+priority", ["priority", "status"], ["status", "priority"]),
            ("c+a+b", ["a", "b", "c"], ["c", "a", "b"]),
            ("b+a+b", ["a", "b", "b"], ["b", "a", "b"]), // a field twice
            ("d+c+c", ["c", "d", "d"], ["c", "d", "d"]), // another field twice
            ("z+x+y", ["x+y", "z"], ["x+y", "z"]), // a field name with a plus
            ("f+e", ["e", "g"], ["e", "g"]), // other fields
        ]
        let layout = StorageLayout(secondaryIndexDefinitions: Dictionary(uniqueKeysWithValues: cases.map { ($0.name, $0.saved) }))
        let key = SymmetricKey(size: .bits256)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let signed = try XCTUnwrap(StorageLayout.SecureLayout.create(layout: layout, signingKey: key).signedPayload)
        let forms: [(name: String, save: () throws -> Void)] = [
            ("signed", { try layout.saveSecure(to: self.meta, signingKey: key) }),
            ("signed, read by the tolerant decoder", {
                var object = try XCTUnwrap(JSONSerialization.jsonObject(with: signed) as? [String: Any])
                object["deletedPages"] = nil // the strict decoder needs it
                let payload = try JSONSerialization.data(withJSONObject: object)
                try encoder.encode(StorageLayout.SecureLayout(
                    secureLayoutVersion: 2, layout: layout, signedPayload: payload,
                    signature: Data(HMAC<SHA256>.authenticationCode(for: payload, using: key)), signedAt: Date()
                )).write(to: self.meta)
            }),
            ("unsigned", { try layout.save(to: self.meta) }),
            ("unsigned, with lists of keys and values", { try signed.write(to: self.meta) }),
        ]
        for form in forms {
            try form.save()
            let loaded = try StorageLayout.loadSecure(from: meta, signingKey: key, allowUnsignedLayoutFallback: true)
            for one in cases {
                XCTAssertEqual(loaded.secondaryIndexDefinitions[one.name], one.expected, "\(form.name): \(one.name)")
            }
        }
    }

    /// Version 1 stores no signed bytes. They are computed again from the fields, sorted as they were signed.
    func testACatalogOfVersion1StillVerifies() throws {
        let key = SymmetricKey(size: .bits256)
        func version1(_ fields: [String], signature: Data) -> StorageLayout.SecureLayout {
            StorageLayout.SecureLayout(
                secureLayoutVersion: 1, layout: StorageLayout(secondaryIndexDefinitions: [index: fields]),
                signedPayload: nil, signature: signature, signedAt: Date()
            )
        }
        let signature = try version1(fields.sorted(), signature: Data()).expectedSignature(using: key)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(version1(fields, signature: signature)).write(to: meta)
        XCTAssertEqual(try StorageLayout.loadSecure(from: meta, signingKey: key).secondaryIndexDefinitions, [index: fields])
    }
}
