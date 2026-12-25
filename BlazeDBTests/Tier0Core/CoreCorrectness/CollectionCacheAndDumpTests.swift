import Foundation
import XCTest
@testable import BlazeDBCore

/// What a collection keeps in memory, and what others may do while it is read.
final class CollectionCacheAndDumpTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func open() throws -> BlazeDBClient {
        try BlazeDBClient(name: "cache", fileURL: dir.appendingPathComponent("cache.blazedb"), password: "Cache-Dump-2026!")
    }

    private func values(_ db: BlazeDBClient) throws -> [Int] {
        try db.fetchAll().compactMap { $0.storage["value"]?.intValue }
    }

    /// `fetchAll` keeps its result for a few seconds. Writes made with MVCC on did not drop it.
    func testFetchAllSeesWritesMadeWhileMVCCWasOn() throws {
        let db = try open()
        defer { try? db.close() }
        let id = try db.insert(BlazeDataRecord(["value": .int(1)]))
        XCTAssertEqual(try values(db), [1])

        db.setMVCCEnabled(true)
        try db.update(id: id, with: BlazeDataRecord(["value": .int(2)]))
        XCTAssertEqual(try values(db), [2])
        db.setMVCCEnabled(false)
        XCTAssertEqual(try values(db), [2])

        db.setMVCCEnabled(true)
        try db.delete(id: id)
        db.setMVCCEnabled(false)
        XCTAssertEqual(try values(db), [])
    }

    #if !BLAZEDB_LINUX_CORE
    func testVacuumAndCloseLeaveNoCopyOfTheRecordsInMemory() throws {
        let db = try open()
        for value in 0..<3 { try db.insert(BlazeDataRecord(["value": .int(value)])) }
        XCTAssertEqual(try values(db).count, 3)
        let beforeVacuum = db.collection.instanceID
        XCTAssertNotNil(DynamicCollection.fetchAllCache[beforeVacuum], "the test needs a filled cache")
        let vacuum: () throws -> Int = db.vacuum
        _ = try vacuum()
        XCTAssertNil(DynamicCollection.fetchAllCache[beforeVacuum])

        XCTAssertEqual(try values(db).count, 3)
        let beforeClose = db.collection.instanceID
        XCTAssertNotNil(DynamicCollection.fetchAllCache[beforeClose], "the test needs a filled cache")
        try db.close()
        XCTAssertNil(DynamicCollection.fetchAllCache[beforeClose])
    }
    #endif

    /// `rawDump` read the catalog while another thread changed it, and the process died.
    func testRawDumpWhileAnotherThreadWrites() throws {
        let db = try open()
        for value in 0..<200 { try db.insert(BlazeDataRecord(["value": .int(value)])) }
        nonisolated(unsafe) let shared = db
        nonisolated(unsafe) var failures: [String] = []
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            for value in 200..<500 { _ = try? shared.insert(BlazeDataRecord(["value": .int(value)])) }
        }
        DispatchQueue.global().async(group: group) {
            for _ in 0..<60 {
                do { _ = try shared.rawDump() } catch { failures.append("\(error)") }
            }
        }
        group.wait()
        XCTAssertEqual(failures, [])
        XCTAssertEqual(try db.rawDump().count, 500)
        try db.close()
        XCTAssertThrowsError(try db.rawDump())
    }

    func testFloatsCanStartAtAnyByte() {
        let floats: [Float] = [1.5, -2.25, 1024]
        var data = Data([0xFF])
        data.append(floats.withUnsafeBufferPointer { Data(buffer: $0) })
        XCTAssertEqual(data.dropFirst().floats(), floats)
        XCTAssertEqual(Data([1, 2, 3]).floats(), [])
    }
}
