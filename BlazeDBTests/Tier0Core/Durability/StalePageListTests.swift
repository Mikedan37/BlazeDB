import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif
@testable import BlazeDBCore

/// Pages of stored records must not be offered to new ones, whatever the catalog of an older version says.
final class StalePageListTests: XCTestCase {
    private var dir: URL!
    private var file: URL { dir.appendingPathComponent("app.blazedb") }

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("stale-pages-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func open() throws -> BlazeDBClient { try BlazeDBClient(name: "app", fileURL: file, password: "Stale-Page-List-2026!") }
    private func values(_ db: BlazeDBClient) throws -> [Int] { try db.fetchAll().compactMap { $0.storage["v"]?.intValue }.sorted() }

    /// 2.8.2 left these after a rollback of deletes, and with MVCC on. Every insert has to work, and lose nothing.
    func testInsertsWorkWhenTheCatalogOffersPagesOfRecords() throws {
        for (name, staleFree, staleNext) in [("free pages", true, false), ("next page", false, true), ("both", true, true), ("a free page twice", false, false)] {
            let db = try open()
            for i in 0..<6 {
                _ = try db.insert(BlazeDataRecord(["v": .int(i), "s": .string(String(repeating: "x", count: i % 3 == 0 ? 9_000 : 10))]))
            }
            try db.persist()
            let used = Set(db.collection.indexMap.values.joined()).sorted()
            XCTAssertGreaterThan(used.count, 6)
            var layout = db.collection.mutationLayoutFromMemory()
            if staleFree { layout.deletedPages += [used[0], used[3], used[used.count - 1]] }
            if staleNext { layout.nextPageIndex = 2 }
            if !staleFree && !staleNext {
                layout.deletedPages += [layout.nextPageIndex, layout.nextPageIndex]
                layout.nextPageIndex += 1
            }
            try db.close()
            try layout.saveSecure(to: db.collection.metaURL, signingKey: db.collection.encryptionKey)

            let reopened = try open()
            for i in 100..<120 { XCTAssertNoThrow(try reopened.insert(BlazeDataRecord(["v": .int(i)])), "\(name): insert \(i)") }
            let expected = Array(0..<6) + Array(100..<120)
            XCTAssertEqual(try values(reopened), expected, name)
            try reopened.close()
            let again = try open()
            XCTAssertEqual(try values(again), expected, name)
            _ = try again.deleteMany(where: { _ in true })
            try again.close()
        }
    }

    /// With MVCC, 2.8.2 listed only the first page of a large record. The page behind the last one it names is then not
    /// free, although nothing in the catalog says so.
    func testInsertsDoNotWriteOverPagesThatTheCatalogDoesNotName() throws {
        for staleNext in [true, false] {
            try FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let db = try open()
            for i in 0..<4 {
                _ = try db.insert(BlazeDataRecord(["v": .int(i), "s": .string(String(repeating: "x", count: i == 3 ? 9_000 : 10))]))
            }
            try db.persist()
            let pages = try XCTUnwrap(db.collection.indexMap.values.first { $0.count > 1 })
            XCTAssertEqual(pages.max(), db.collection.nextPageIndex - 1, "the large record has to be the last one")
            var layout = db.collection.mutationLayoutFromMemory()
            layout.indexMap = layout.indexMap.mapValues { [$0[0]] }
            layout.nextPageIndex = staleNext ? 2 : pages[0] + 1
            try db.close()
            try layout.saveSecure(to: db.collection.metaURL, signingKey: db.collection.encryptionKey)

            let reopened = try open()
            for i in 100..<110 { XCTAssertNoThrow(try reopened.insert(BlazeDataRecord(["v": .int(i)])), "insert \(i)") }
            try reopened.close()
            // Only a new open reads the pages again.
            let again = try open()
            XCTAssertEqual(try values(again), Array(0..<4) + Array(100..<110), "next page \(staleNext ? "2" : "behind the last named one")")
            XCTAssertEqual(try again.fetchAll().compactMap { $0.storage["s"]?.stringValue?.count }.max(), 9_000)
            try again.close()
        }
    }

    /// When MVCC was switched on in a database with free pages, 2.8.2 gave them to a large record and left them on the
    /// list. The catalog names only the first page of the record.
    func testInsertsDoNotWriteOverPagesThatAreListedAsFree() throws {
        for mvcc in [false, true] {
            for batch in [false, true] {
                try FileManager.default.removeItem(at: dir)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let db = try open()
                for i in 0..<4 {
                    _ = try db.insert(BlazeDataRecord(["v": .int(i), "s": .string(String(repeating: "x", count: i == 1 ? 9_000 : 10))]))
                }
                let empty = try db.insert(BlazeDataRecord(["v": .int(4)]))
                let emptied = try XCTUnwrap(db.collection.indexMap[empty])
                try db.delete(id: empty)
                try db.persist()
                let large = try XCTUnwrap(db.collection.indexMap.values.first { $0.count > 1 })
                var layout = db.collection.mutationLayoutFromMemory()
                layout.indexMap = layout.indexMap.mapValues { [$0[0]] }
                // Also a page that is really free.
                layout.deletedPages = large + emptied
                try db.close()
                try layout.saveSecure(to: db.collection.metaURL, signingKey: db.collection.encryptionKey)

                let what = "MVCC \(mvcc), \(batch ? "insertMany" : "insert")"
                let reopened = try open()
                if mvcc { reopened.setMVCCEnabled(true) }
                // The first new record is a large one, whose pages are taken while it is written.
                let new = (100..<110).map { BlazeDataRecord(["v": .int($0), "s": .string(String(repeating: "y", count: $0 == 100 ? 8_500 : 10))]) }
                if batch { XCTAssertNoThrow(try reopened.insertMany(new), what) } else {
                    for record in new { XCTAssertNoThrow(try reopened.insert(record), what) }
                }
                let used = Set(reopened.collection.indexMap.values.joined())
                XCTAssertTrue(used.contains(emptied[0]), "\(what): the free page was not used")
                XCTAssertTrue(used.isDisjoint(with: large.dropFirst()), what)
                try reopened.close()
                let again = try open()
                XCTAssertEqual(try values(again), Array(0..<4) + Array(100..<110), what)
                XCTAssertEqual(try again.fetchAll().compactMap { $0.storage["s"]?.stringValue?.count }.max(), 9_000, what)
                try again.close()
            }
        }
    }

    /// With MVCC on, a large record could get such a page twice: from the list, and as the next new page.
    func testAPageThatWasNeverWrittenIsNotGivenOutTwice() throws {
        for offset in [0, 1] {
            try FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let db = try open()
            _ = try db.insert(BlazeDataRecord(["v": .int(0)]))
            try db.persist()
            var layout = db.collection.mutationLayoutFromMemory()
            layout.deletedPages = [layout.nextPageIndex + offset]
            try db.close()
            try layout.saveSecure(to: db.collection.metaURL, signingKey: db.collection.encryptionKey)

            let reopened = try open()
            reopened.setMVCCEnabled(true)
            for i in 1..<5 { _ = try reopened.insert(BlazeDataRecord(["v": .int(i), "s": .string(String(repeating: "x", count: 9_000))])) }
            let used = reopened.collection.indexMap.values.joined()
            XCTAssertEqual(Set(used).count, Array(used).count, "two records share a page")
            try reopened.close()
            let again = try open()
            XCTAssertEqual(try values(again), Array(0..<5), "\(offset) behind the last page")
            try again.close()
        }
    }

    /// While the disk or a locked device refuses reads, free pages are not used. They must not be forgotten either.
    func testFreePagesStayOnTheListWhenTheyCannotBeRead() throws {
        for mvcc in [false, true] {
            try FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let db = try open()
            let ids = try (0..<11).map { try db.insert(BlazeDataRecord(["v": .int($0)])) }
            for id in ids.dropFirst() { try db.delete(id: id) }
            try db.persist()
            try db.collection.store.checkpoint()
            let free = Set(db.collection.cachedDeletedPages)
            XCTAssertEqual(free.count, 10)
            PageStore._setReadFailureForTests(EPERM)
            defer { PageStore._setReadFailureForTests(nil) }
            if mvcc { db.setMVCCEnabled(true) } else { _ = try? db.insert(BlazeDataRecord(["v": .int(100)])) }
            XCTAssertEqual(Set(db.collection.cachedDeletedPages), free, "MVCC \(mvcc)")
            PageStore._setReadFailureForTests(nil)
            let new = try (200..<205).map { try db.insert(BlazeDataRecord(["v": .int($0)])) }
            XCTAssertTrue(free.isSuperset(of: new.compactMap { db.collection.indexMap[$0]?.first }), "MVCC \(mvcc)")
            try db.close()
        }
    }

    /// The disk has no room for the record with its mark. That write threw, so the next one must not save parts of it.
    func testASoftDeleteThatThrewLeavesTheRecordAsItWas() throws {
        let db = try open()
        let id = UUID()
        // Grow the record until the mark would make it need a second page.
        var size = 3_900
        func record(_ size: Int) -> BlazeDataRecord { BlazeDataRecord(["v": .int(1), "s": .string(String(repeating: "x", count: size))]) }
        try db.insert(record(size), id: id)
        while db.collection.indexMap[id]?.count == 1 { size += 5; try db.update(id: id, with: record(size)) }
        try db.update(id: id, with: record(size - 5))
        try db.persist()
        XCTAssertEqual(db.collection.indexMap[id]?.count, 1)
        // The limit below is meant for the log, so that has to be longer than the data file.
        for _ in 0..<12 { try db.update(id: id, with: record(size - 5)) }

        let log = try Data(contentsOf: file.deletingPathExtension().appendingPathExtension("wal")).count
        // Both pages fit into the log, their commit record does not.
        try withFileSizeLimit(log + 2 * 4_112 + 10) {
            XCTAssertThrowsError(try db.collection.softDelete(id: id)) { XCTAssertTrue("\($0)".contains("short write: 10/20"), "\($0)") }
        }
        let other = try db.insert(BlazeDataRecord(["v": .int(2)]))
        db.collection.recordCache.clear()
        XCTAssertEqual(try db.fetch(id: id)?.storage["v"]?.intValue, 1)
        XCTAssertNil(try db.fetch(id: id)?.storage["isDeleted"])
        XCTAssertEqual(try db.fetch(id: other)?.storage["v"]?.intValue, 2)
        try db.close()
        let reopened = try open()
        defer { try? reopened.close() }
        XCTAssertEqual(try values(reopened), [1, 2])
    }

    /// Files of this process cannot grow past `bytes` while `body` runs, so the system really stops the write.
    private func withFileSizeLimit(_ bytes: Int, _ body: () throws -> Void) throws {
        #if canImport(Glibc)
        let resource = __rlimit_resource_t(RLIMIT_FSIZE.rawValue)
        #else
        let resource = RLIMIT_FSIZE
        #endif
        var original = rlimit()
        guard getrlimit(resource, &original) == 0 else { throw POSIXError(.EINVAL) }
        var lowered = rlimit(rlim_cur: rlim_t(bytes), rlim_max: original.rlim_max)
        // The default action of SIGXFSZ ends the process.
        let handler = signal(SIGXFSZ, SIG_IGN)
        defer {
            _ = setrlimit(resource, &original)
            _ = signal(SIGXFSZ, handler)
        }
        guard setrlimit(resource, &lowered) == 0 else { throw POSIXError(.EINVAL) }
        try body()
    }
}
