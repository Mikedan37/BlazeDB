import Foundation
import XCTest
@testable import BlazeDBCore

/// Growing a record onto a new overflow page writes that page before `update` returns,
/// but used to leave `nextPageIndex` unpublished until the 100-op catalog flush. Open now takes both from the WAL.
/// Reopening from that image and inserting again allocated the live overflow page.
final class UpdateOverflowHighWaterTests: XCTestCase {
    private let password = "UpdateOverflowHighWater-2026!"

    func testOverflowUpdatePublishesNextPageIndexBeforeClose() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("update-overflow-hwm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("source.blazedb")
        let source = try BlazeDBClient(name: "OverflowHWM", fileURL: sourceURL, password: password)
        let id = try source.insert(BlazeDataRecord(["note": .string("small")]))
        let tail = "TAIL_MARKER"
        let grown = String(repeating: "x", count: 8_000) + tail
        var grownRecord = try source.fetch(id: id)!
        grownRecord.storage["note"] = .string(grown)
        try source.update(id: id, with: grownRecord)

        let livePages = source.collection.indexMap[id] ?? []
        let liveNext = source.collection.nextPageIndex

        let copyURL = directory.appendingPathComponent("copy.blazedb")
        try copyDatabaseFiles(from: sourceURL, to: copyURL)

        let reopened = try BlazeDBClient(name: "OverflowHWM", fileURL: copyURL, password: password)
        defer { try? reopened.close() }

        let copyPages = reopened.collection.indexMap[id] ?? []
        let copyNext = reopened.collection.nextPageIndex
        let beforeInsert = try reopened.fetch(id: id)
        XCTAssertEqual(beforeInsert?.storage["note"]?.stringValue?.hasSuffix(tail), true)
        XCTAssertEqual(beforeInsert?.storage["note"]?.stringValue?.count, grown.count)
        XCTAssertGreaterThanOrEqual(
            copyNext,
            liveNext,
            "catalog high-water mark must cover pages allocated by update; livePages=\(livePages) liveNext=\(liveNext) copyPages=\(copyPages) copyNext=\(copyNext)"
        )
        XCTAssertEqual(
            copyPages,
            livePages,
            "persisted index map must include the overflow chain; livePages=\(livePages) liveNext=\(liveNext) copyPages=\(copyPages) copyNext=\(copyNext)"
        )

        _ = try reopened.insert(BlazeDataRecord(["note": .string("second")]))
        try reopened.close()
        let afterInsertDB = try BlazeDBClient(name: "OverflowHWM", fileURL: copyURL, password: password)
        defer { try? afterInsertDB.close() }
        let afterInsert = try afterInsertDB.fetch(id: id)
        XCTAssertEqual(afterInsert?.storage["note"]?.stringValue?.hasSuffix(tail), true)
        XCTAssertEqual(afterInsert?.storage["note"]?.stringValue?.count, grown.count)

        try source.close()
    }

    private func copyDatabaseFiles(from source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        let sourceBase = source.deletingPathExtension()
        let destinationBase = destination.deletingPathExtension()
        for ext in ["blazedb", "meta", "wal", "salt"] {
            let from = sourceBase.appendingPathExtension(ext)
            guard fileManager.fileExists(atPath: from.path) else { continue }
            try fileManager.copyItem(at: from, to: destinationBase.appendingPathExtension(ext))
        }
    }
}
