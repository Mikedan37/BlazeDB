import Foundation
import XCTest
@testable import BlazeDBCore

/// A legacy delete that crosses the catalog flush threshold must not publish
/// the on-disk high-water mark from before an unflushed overflow update.
/// That mark names a page the surviving record still uses. The next insert
/// after reopen treats the page as free, drops the live catalog entry, and
/// overwrites the record.
final class DeleteFlushNextPageIndexTests: XCTestCase {
    private let password = "DeleteFlushNextPage-2026!"
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        BlazeDBClient.clearCachedKey()
        QueryCache.shared.clearAll()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("delete-flush-next-page-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testDeleteFlushKeepsOverflowPageOutOfTheNextInsert() throws {
        let url = tempDir.appendingPathComponent("notes.blazedb")
        let db = try BlazeDBClient(name: "DeleteFlush", fileURL: url, password: password)

        var ids: [UUID] = []
        for value in 0..<100 {
            ids.append(try db.insert(BlazeDataRecord(["n": .int(value)])))
        }
        XCTAssertEqual(db.collection.unsavedChanges, 0, "100 inserts flush the catalog and reset the counter")

        let survivor = ids[0]
        let note = String(repeating: "overflow-note-", count: 400)
        var updated = try XCTUnwrap(db.fetch(id: survivor))
        updated.storage["note"] = .string(note)
        try db.update(id: survivor, with: updated)
        // An overflow update may save the catalog at once (#586). One small update then leaves
        // the single pending change this test needs for the 99th delete to flush.
        if db.collection.unsavedChanges == 0 {
            try db.update(id: ids[1], with: BlazeDataRecord(["n": .int(1)]))
        }
        XCTAssertEqual(db.collection.unsavedChanges, 1)
        let overflowPages = try XCTUnwrap(db.collection.indexMap[survivor])
        XCTAssertGreaterThan(overflowPages.count, 1, "the updated record must spill onto another page")

        for id in ids.dropFirst() {
            try db.delete(id: id)
        }
        XCTAssertEqual(
            db.collection.unsavedChanges,
            0,
            "the 99th delete crosses the flush threshold and publishes the catalog"
        )

        let meta = url.deletingPathExtension().appendingPathExtension("meta")
        let flushed = try StorageLayout.loadSecure(
            from: meta,
            signingKey: db.encryptionKey,
            password: password,
            salt: db.kdfSalt
        )
        let highestLivePage = flushed.indexMap.values.flatMap { $0 }.max() ?? -1
        XCTAssertGreaterThanOrEqual(
            flushed.nextPageIndex,
            highestLivePage + 1,
            "flushed catalog high-water mark must sit past every live page"
        )

        let snapshot = tempDir.appendingPathComponent("snapshot", isDirectory: true)
        try copyDatabaseFiles(from: url, to: snapshot)
        try db.close()

        let reopenedURL = snapshot.appendingPathComponent(url.lastPathComponent)
        let reopened = try BlazeDBClient(name: "DeleteFlush", fileURL: reopenedURL, password: password)
        defer { try? reopened.close() }

        let freePages = reopened.collection.cachedDeletedPages.count
        for value in 0..<(freePages + 1) {
            _ = try reopened.insert(BlazeDataRecord(["n": .int(10_000 + value)]))
        }

        let loaded = try XCTUnwrap(reopened.fetch(id: survivor), "overflow record was removed from the catalog")
        XCTAssertEqual(loaded.storage["note"]?.stringValue, note)
    }

    private func copyDatabaseFiles(from url: URL, to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sourceDir = url.deletingLastPathComponent()
        let prefix = url.deletingPathExtension().lastPathComponent
        let names = try FileManager.default.contentsOfDirectory(atPath: sourceDir.path)
        for name in names where name == url.lastPathComponent || name.hasPrefix(prefix + ".") {
            try FileManager.default.copyItem(
                at: sourceDir.appendingPathComponent(name),
                to: directory.appendingPathComponent(name)
            )
        }
    }
}
