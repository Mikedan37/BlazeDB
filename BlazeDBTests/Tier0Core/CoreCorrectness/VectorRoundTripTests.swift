import XCTest
@testable import BlazeDBCore

/// `.vector` values keep their numbers on disk, including those written by versions up to 2.8.2.
final class VectorRoundTripTests: XCTestCase {
    private let values: [Double] = [1.5, -2.25, 0.1, 0, -0.0, 1e-300, -1e300, .greatestFiniteMagnitude, .infinity, Double(Float.pi)]

    private func assertClose(_ stored: BlazeDocumentField?, file: StaticString = #filePath, line: UInt = #line) {
        guard case .vector(let read) = stored else { return XCTFail("not a vector: \(String(describing: stored))", file: file, line: line) }
        XCTAssertEqual(read.count, values.count, file: file, line: line)
        for (a, b) in zip(read, values) {
            if b.isInfinite || b == 0 {
                XCTAssertEqual(a.bitPattern, b.bitPattern, file: file, line: line)
            } else {
                XCTAssertLessThan(abs(a - b) / abs(b), 1e-6, "\(b) was read as \(a)", file: file, line: line)
            }
        }
    }

    func testEveryEncoderAndDecoderAgree() throws {
        let record = BlazeDataRecord(["embedding": .vector(values)])
        let encoded = [try BlazeBinaryEncoder.encode(record), try BlazeBinaryEncoder.encodeOptimized(record), try BlazeBinaryEncoder.encodeARM(record)]
        XCTAssertEqual(Set(encoded).count, 1)
        for data in encoded {
            assertClose(try BlazeBinaryDecoder.decode(data).storage["embedding"])
            assertClose(try BlazeBinaryDecoder.decodeARM(data).storage["embedding"])
        }
    }

    /// Bytes as 2.8.2 wrote them: tag, count, and the upper half of each Double.
    func testVectorsStoredByOlderVersionsAreReadCorrectly() throws {
        var old = Data([0x0A, 0, 0, 0, 3])
        for value in [1.5, -2.25, 0.1] {
            var bits = value.bitPattern.bigEndian
            old.append(Data(bytes: &bits, count: 4))
        }
        let encoded = try BlazeBinaryEncoder.encode(BlazeDataRecord(["v": .vector([1.5, -2.25, 0.1])]))
        let range = try XCTUnwrap(encoded.range(of: old.prefix(13)), "the layout of exact values must not change")
        var bytes = encoded
        bytes.replaceSubrange(range.lowerBound..<(range.lowerBound + old.count), with: old)
        guard case .vector(let read)? = try decodeIgnoringChecksum(bytes).storage["v"] else { return XCTFail("not a vector") }
        XCTAssertEqual(read[0], 1.5)
        XCTAssertEqual(read[1], -2.25)
        XCTAssertEqual(read[2], 0.1, accuracy: 1e-6)
    }

    /// Without a checksum the replaced bytes decode as they are; with one it has to be renewed.
    private func decodeIgnoringChecksum(_ data: Data) throws -> BlazeDataRecord {
        if let record = try? BlazeBinaryDecoder.decode(data) { return record }
        let body = data.dropLast(4)
        var crc = BlazeBinaryEncoder.calculateCRC32(Data(body)).bigEndian
        return try BlazeBinaryDecoder.decode(Data(body) + Data(bytes: &crc, count: 4))
    }

    func testVectorSurvivesReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vector-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("v.blazedb"), password = "VectorRoundTrip-2026!"
        let db = try BlazeDBClient(name: "v", fileURL: url, password: password)
        let id = try db.insert(BlazeDataRecord(["embedding": .vector(values)]))
        try db.close()
        let again = try BlazeDBClient(name: "v", fileURL: url, password: password)
        assertClose(try again.fetch(id: id)?.storage["embedding"])
        try again.close()
    }

    #if !BLAZEDB_LINUX_CORE
    /// An embedding can be a vector or an array of numbers. Restoring a dump can turn one into the other.
    func testVectorIndexHoldsVectorsAndArrays() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vector-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try BlazeDBClient(name: "v", fileURL: dir.appendingPathComponent("v.blazedb"), password: "VectorRoundTrip-2026!")
        defer { try? db.close() }
        try db.insert(BlazeDataRecord(["embedding": .vector([1, 0])]))
        try db.insert(BlazeDataRecord(["embedding": .array([.double(0.5), .int(1)])]))
        try db.enableVectorIndex(fieldName: "embedding")
        XCTAssertEqual(db.getVectorIndexStats()?.totalVectors, 2)
        try db.insert(BlazeDataRecord(["embedding": .vector([0, 1])]))
        XCTAssertEqual(db.getVectorIndexStats()?.totalVectors, 3)
    }
    #endif
}
