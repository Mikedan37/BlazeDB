import Foundation
import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// Overflow pages are written straight to the main file. When a reused page
/// still has an older image in the WAL, checkpoint used to copy that image back
/// over the overflow page and cut the record.
final class OverflowReusedPageWALTests: XCTestCase {
    func testCheckpointKeepsOverflowBytesOnAPageWithAnOlderWALImage() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("overflow-reused-wal-\(UUID().uuidString).blazedb")
        defer {
            let base = url.deletingPathExtension()
            for ext in ["blazedb", "meta", "wal", "salt", "indexes"] {
                try? FileManager.default.removeItem(at: base.appendingPathExtension(ext))
            }
        }
        var db = try BlazeDBClient(name: "overflow_wal", fileURL: url, password: "OverflowWAL-Pass_123!")
        let kept = try db.insert(BlazeDataRecord(["name": .string("kept")]))
        try db.collection.store.checkpoint()

        // These small records leave page images in the WAL; deleting them frees the pages.
        let small = try (0..<8).map { try db.insert(BlazeDataRecord(["name": .string("small \($0)")])) }
        for id in small { try db.delete(id: id) }
        let payload = String(repeating: "Q", count: 20_000)
        let large = try db.insert(BlazeDataRecord(["payload": .string(payload)]))
        let reused = try XCTUnwrap(db.collection.indexMap[large])
        XCTAssertTrue(reused.dropFirst().contains { $0 <= 8 }, "the chain must reuse a freed page: \(reused)")

        try db.persist()
        try db.collection.store.synchronize()
        try db.collection.store.checkpoint()
        try db.close()

        db = try BlazeDBClient(name: "overflow_wal", fileURL: url, password: "OverflowWAL-Pass_123!")
        defer { try? db.close() }
        XCTAssertEqual(try XCTUnwrap(db.fetch(id: large)).storage["payload"]?.stringValue, payload)
        XCTAssertEqual(try XCTUnwrap(db.fetch(id: kept)).storage["name"]?.stringValue, "kept")
    }
}
