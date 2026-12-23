import Foundation
import XCTest
@testable import BlazeDBCore

/// JSON dumps encode `Data` as a string. Decoding that string as text made
/// `export` / `import` drop every blob: `dataValue` was nil after restore.
final class DumpDataRoundTripTests: XCTestCase {
    private let password = "DumpDataRoundTrip-2026!"

    func testDumpCodecPreservesDataFields() throws {
        let payload = Data([0x00, 0xFF, 0xFE, 0x01, 0x80])
        let record = BlazeDataRecord([
            "blob": .data(payload),
            "empty": .data(Data()),
            "name": .string("notes"),
            "token": .string("YQ=="),
            "meta": .dictionary(["k": .string("v")]),
            "parts": .array([.data(Data([0x0A])), .string("tail")])
        ])
        let header = DumpHeader(
            schemaVersion: SchemaVersion(major: 1, minor: 0),
            databaseId: UUID(),
            databaseName: "dump-data"
        )

        let encoded = try DatabaseDump.encode(header: header, records: [record])
        let dump = try DatabaseDump.decodeAndVerify(encoded)
        let restored = try XCTUnwrap(dump.records.first)

        XCTAssertEqual(restored.storage["blob"], .data(payload))
        XCTAssertEqual(restored.storage["empty"], .data(Data()))
        XCTAssertEqual(restored.storage["name"], .string("notes"))
        XCTAssertEqual(restored.storage["token"], .string("YQ=="))
        XCTAssertEqual(restored.storage["meta"], .dictionary(["k": .string("v")]))
        XCTAssertEqual(restored.storage["parts"], .array([.data(Data([0x0A])), .string("tail")]))
    }

    func testExportImportPreservesDataFields() throws {
        let payload = Data([0x00, 0xFF, 0x10, 0x7F])
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dump-data-roundtrip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("source.blazedb")
        let dumpURL = directory.appendingPathComponent("backup.blazedump")
        let targetURL = directory.appendingPathComponent("target.blazedb")

        let source = try BlazeDBClient(name: "dump-source", fileURL: sourceURL, password: password)
        let id = try source.insert(BlazeDataRecord([
            "blob": .data(payload),
            "empty": .data(Data()),
            "name": .string("notes")
        ]))
        let stored = try source.fetch(id: id)
        XCTAssertEqual(stored?.storage["blob"], .data(payload))
        try source.export(to: dumpURL)
        try source.close()

        let target = try BlazeDBClient(name: "dump-target", fileURL: targetURL, password: password)
        try BlazeDBImporter.restore(from: dumpURL, to: target, allowSchemaMismatch: false)
        let restored = try target.fetch(id: id)
        XCTAssertEqual(restored?.storage["blob"], .data(payload))
        XCTAssertEqual(restored?.storage["empty"], .data(Data()))
        XCTAssertEqual(restored?.storage["name"]?.stringValue, "notes")
        try target.close()
    }
}
