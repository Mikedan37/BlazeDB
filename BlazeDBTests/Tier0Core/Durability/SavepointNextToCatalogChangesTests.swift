import Foundation
import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// `rollbackToSavepoint` puts the files of the savepoint back. A trigger or an index that another thread added at that moment
/// saved the catalog from after the savepoint over the restored one, and confirmed records were gone after the commit.
final class SavepointNextToCatalogChangesTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("savepoint-catalog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        try? FileManager.default.removeItem(at: dir)
    }

    private func open(_ name: String) throws -> BlazeDBClient {
        try BlazeDBClient(name: "app", fileURL: dir.appendingPathComponent("\(name).blazedb"), password: "Savepoint-Catalog-2026!")
    }

    private func assertRollbackKeepsEverything(
        _ name: String, _ change: @escaping @Sendable (BlazeDBClient) throws -> Void, line: UInt = #line
    ) throws {
        for mvcc in [false, true] {
            // The rollback takes about 70 ms, so one of these moments is in the middle of it.
            for delay in stride(from: UInt32(0), to: 60_000, by: 10_000) {
                let file = "\(name)-\(mvcc)-\(delay)"
                let db = try open(file)
                db.setMVCCEnabled(mvcc)
                let ids = try (0..<10).map { try db.insert(BlazeDataRecord(["n": .int($0)])) }
                try db.beginTransaction()
                try db.savepoint("a")
                _ = try db.deleteMany(ids: Array(ids.prefix(5)))
                nonisolated(unsafe) let shared = db
                let group = DispatchGroup()
                DispatchQueue.global().async(group: group) {
                    usleep(delay)
                    do { try change(shared) } catch { XCTFail("\(file): \(error)", line: line) }
                }
                try db.rollbackToSavepoint("a")
                try db.commitTransaction()
                group.wait()
                try db.close()
                let again = try open(file)
                XCTAssertEqual(try again.fetchAll().compactMap { $0.storage["n"]?.intValue }.sorted(), Array(0..<10), file, line: line)
                try again.close()
            }
        }
    }

    func testAUniqueIndexIsAdded() throws {
        try assertRollbackKeepsEverything("index") { try $0.createUniqueIndex(on: "n") }
    }

    func testAUniqueIndexOnTwoFieldsIsAdded() throws {
        try assertRollbackKeepsEverything("compound") { try $0.createUniqueCompoundIndex(on: ["n", "kind"]) }
    }

    func testWorkspaceIndexesAreAdded() throws {
        try assertRollbackKeepsEverything("workspace") { try WorkspaceIndexing.createWorkspaceIndexes(client: $0, workspaceTypeField: "kind") }
    }

    func testAPageListIsCleared() throws {
        try assertRollbackKeepsEverything("pages") { try $0.clearReuseablePages() }
    }

    func testASchemaVersionIsSet() throws {
        try assertRollbackKeepsEverything("schema") { try $0.setSchemaVersion(SchemaVersion(major: 2, minor: 0)) }
    }

    #if !BLAZEDB_LINUX_CORE
    func testATriggerIsAdded() throws {
        try assertRollbackKeepsEverything("trigger") { $0.onInsert("none", name: "added") { _, _, _ in } }
    }

    /// `vacuum()` puts a new collection in place of the old one. A call that waited behind it worked on the old one: it
    /// returned without an error, and the index was not there.
    func testAnIndexThatIsEnabledBehindAVacuumIsThere() throws {
        for kind in ["spatial", "vector"] {
            let db = try open("vacuum-\(kind)")
            for n in 0..<10 {
                try db.insert(BlazeDataRecord(["n": .int(n), "la": .double(1), "lo": .double(Double(n) / 1000), "v": .vector([1, Double(n)])]))
            }
            nonisolated(unsafe) let shared = db
            let reading = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
            let group = DispatchGroup()
            db.collection.queue.async(group: group) { reading.signal(); finish.wait() }
            reading.wait()
            group.enter()
            Thread.detachNewThread { defer { group.leave() }; do { _ = try shared.vacuum() as Int } catch { XCTFail("\(error)") } }
            usleep(50_000)
            let enabled = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                defer { enabled.signal() }
                do {
                    if kind == "spatial" { try shared.enableSpatialIndex(on: "la", lonField: "lo") } else { try shared.enableVectorIndex(fieldName: "v") }
                } catch { XCTFail("\(error)") }
            }
            usleep(50_000)
            finish.signal()
            group.wait()
            enabled.wait()
            XCTAssertNotNil(kind == "spatial" ? db.getSpatialIndexStats() as Any? : db.getVectorIndexStats() as Any?, kind)
            try db.close()
        }
    }

    /// Each one read the list, added itself and saved the list. Two at once lost one of them.
    func testTriggersAddedAtTheSameTimeAreAllSaved() throws {
        let db = try open("triggers")
        defer { try? db.close() }
        nonisolated(unsafe) let shared = db
        DispatchQueue.concurrentPerform(iterations: 12) { n in shared.onInsert("none", name: "t\(n)") { _, _, _ in } }
        let data = try XCTUnwrap(try db.collection.fetchMeta()["_triggers"]?.dataValue)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(Set(saved.compactMap { $0["name"] as? String }), Set((0..<12).map { "t\($0)" }))
    }
    #endif
}
