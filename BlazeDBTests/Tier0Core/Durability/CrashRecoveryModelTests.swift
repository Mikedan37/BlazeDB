import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

#if DEBUG
/// Runs a fixed sequence of writes next to a model, crashes at each persistence boundary, and
/// compares what a new open finds with the model. Every acknowledged write must be there, and
/// nothing that was deleted or overwritten may come back.
final class CrashRecoveryModelTests: XCTestCase {
    private typealias Model = [UUID: Int]
    private let password = "CrashModel-2026-Strong!"
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("app.blazedb") }

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("crash-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        BlazeDBClient.clearCachedKey()
    }

    override func tearDown() {
        PageStore._setCheckpointFsyncFailureForTests(false)
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Workload

    /// What the run looked like after each acknowledged write.
    private struct Step {
        let model: Model
        let walSize: Int
        let catalog: Data
    }

    private struct Run {
        let db: BlazeDBClient
        /// Data file and catalog when the WAL was last empty.
        let baseData: Data
        let baseCatalog: Data
        let steps: [Step]
    }

    private func file(_ ext: String) -> URL { url.deletingPathExtension().appendingPathExtension(ext) }
    private func read(_ ext: String) -> Data { (try? Data(contentsOf: file(ext))) ?? Data() }

    private func open() throws -> BlazeDBClient {
        try BlazeDBClient(name: "app", fileURL: url, password: password)
    }

    private func record(_ value: Int, large: Bool) -> BlazeDataRecord {
        // "body" sorts before "id" and pushes it off the first page.
        BlazeDataRecord([
            "value": .int(value), "group": .string("g\(value % 3)"),
            "body": .string(large ? String(repeating: "\(value) ", count: 2_500) : "\(value)"),
        ])
    }

    private func runWorkload(mvcc: Bool, writes: Int = 60, seed: UInt64 = 7) throws -> Run {
        let db = try open()
        if mvcc { db.setMVCCEnabled(true) }
        var model: Model = [:]
        for value in 0..<8 { model[try db.insert(record(value, large: value % 4 == 0))] = value }
        try db.collection.createIndex(on: "group")
        try db.persist()
        XCTAssertEqual(read("wal").count, 0, "persist must leave an empty WAL")
        let baseData = read("blazedb"), baseCatalog = read("meta")

        var random = seed
        func next(_ bound: Int) -> Int {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            return Int((random >> 33) % UInt64(bound))
        }
        var steps = [Step(model: model, walSize: 0, catalog: baseCatalog)]
        for i in 0..<writes {
            let value = 1_000 + i, large = next(4) == 0
            let ids = model.keys.sorted { $0.uuidString < $1.uuidString }
            switch next(10) {
            case 0..<3:
                model[try db.insert(record(value, large: large))] = value
            case 3..<6 where !ids.isEmpty:
                let id = ids[next(ids.count)]
                try db.update(id: id, with: record(value, large: large))
                model[id] = value
            case 6..<9 where !ids.isEmpty:
                let id = ids[next(ids.count)]
                try db.delete(id: id)
                model[id] = nil
            default:
                let values = (0..<3).map { value * 10 + $0 }
                for (id, value) in zip(try db.insertMany(values.map { record($0, large: $0 % 3 == 0) }), values) { model[id] = value }
            }
            steps.append(Step(model: model, walSize: read("wal").count, catalog: read("meta")))
        }
        return Run(db: db, baseData: baseData, baseCatalog: baseCatalog, steps: steps)
    }

    /// Puts the given files in place and checks what a new open finds, twice.
    private func assertRecovers(
        _ expected: Model, or alternative: Model? = nil, data: Data, catalog: Data, wal: Data, mvcc: Bool, _ label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        try data.write(to: self.file("blazedb"))
        try catalog.write(to: self.file("meta"))
        try wal.write(to: self.file("wal"))
        for pass in ["after the crash", "after reopening again"] {
            let db = try open()
            if mvcc { db.setMVCCEnabled(true) }
            var state = expected
            if let alternative, try values(in: db) == alternative { state = alternative }
            try assertHolds(state, db, "\(label), \(pass)", file: file, line: line)
            try db.close()
        }
    }

    private func values(in db: BlazeDBClient) throws -> Model {
        try db.fetchAll().reduce(into: [:]) { found, record in
            found[try XCTUnwrap(record.storage["id"]?.uuidValue)] = record.storage["value"]?.intValue
        }
    }

    private func assertHolds(_ expected: Model, _ db: BlazeDBClient, _ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try values(in: db), expected, label, file: file, line: line)
        for (id, value) in expected {
            XCTAssertEqual(try db.fetch(id: id)?.storage["value"]?.intValue, value, label, file: file, line: line)
        }
        for group in 0..<3 {
            let indexed = try db.collection.fetch(byIndexedField: "group", value: "g\(group)").compactMap { $0.storage["value"]?.intValue }
            XCTAssertEqual(indexed.sorted(), expected.values.filter { $0 % 3 == group }.sorted(), "index, \(label)", file: file, line: line)
        }
    }

    // MARK: - Boundaries

    /// Crash after each acknowledged write, with nothing but the WAL having reached the disk,
    /// and crash while the next one is being written: that write is there entirely or not at all.
    func testEveryPrefixOfTheWALGivesTheStateOfItsLastAcknowledgedWrite() throws {
        for mvcc in [false, true] {
            try setUpWithError()
            let run = try runWorkload(mvcc: mvcc, writes: 30)
            let wal = read("wal")
            run.db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(run.db) {
                for (i, step) in run.steps.enumerated() {
                    try assertRecovers(step.model, data: run.baseData, catalog: run.baseCatalog, wal: wal.prefix(step.walSize), mvcc: mvcc, "mvcc=\(mvcc) write \(i)")
                    if i + 1 < run.steps.count, run.steps[i + 1].walSize - step.walSize > 1 {
                        let torn = run.steps[i + 1].walSize - 1
                        try assertRecovers(step.model, or: run.steps[i + 1].model, data: run.baseData, catalog: run.baseCatalog, wal: wal.prefix(torn), mvcc: mvcc, "mvcc=\(mvcc) torn write \(i + 1)")
                    }
                }
            }
            tearDown()
        }
        try setUpWithError()
    }

    /// The catalog can be saved at any time between two checkpoints. Whichever version is on disk,
    /// the WAL has to lead to the same result.
    func testEverySavedCatalogRecoversToTheLastWrite() throws {
        for mvcc in [false, true] {
            try setUpWithError()
            let run = try runWorkload(mvcc: mvcc)
            let wal = read("wal"), data = read("blazedb"), last = try XCTUnwrap(run.steps.last).model
            run.db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(run.db) {
                for (i, step) in run.steps.enumerated() where i == 0 || step.catalog != run.steps[i - 1].catalog {
                    try assertRecovers(last, data: data, catalog: step.catalog, wal: wal, mvcc: mvcc, "mvcc=\(mvcc) catalog of write \(i)")
                }
            }
            tearDown()
        }
        try setUpWithError()
    }

    /// Crash in persist(), after the catalog was saved and before the WAL was cleared.
    func testCrashBetweenCatalogAndCheckpoint() throws {
        for mvcc in [false, true] {
            try setUpWithError()
            let run = try runWorkload(mvcc: mvcc)
            PageStore._setCheckpointFsyncFailureForTests(true)
            XCTAssertThrowsError(try run.db.persist())
            PageStore._setCheckpointFsyncFailureForTests(false)
            run.db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(run.db) {
                let db = try open()
                try assertHolds(try XCTUnwrap(run.steps.last).model, db, "mvcc=\(mvcc)")
                try db.close()
            }
            tearDown()
        }
        try setUpWithError()
    }

    /// The catalog cannot be saved: in persist, on close, and while recovering on open.
    func testWALIsKeptUntilTheCatalogCouldBeSaved() throws {
        for mvcc in [false, true] {
            try setUpWithError()
            let run = try runWorkload(mvcc: mvcc, writes: 20)
            let last = try XCTUnwrap(run.steps.last).model
            let extra = try run.db.insert(record(5_000, large: true))
            setenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE", "1", 1)
            XCTAssertThrowsError(try run.db.persist())
            try run.db.close()
            XCTAssertThrowsError(try open())
            unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
            let db = try open()
            try assertHolds(last.merging([extra: 5_000]) { $1 }, db, "mvcc=\(mvcc)")
            try db.close()
            tearDown()
        }
        try setUpWithError()
    }

    /// A torn first commit must not stay in the log: the next commit would land behind it, and the
    /// open after that would find damage in the middle of the log.
    func testTornFirstCommitDoesNotBlockLaterRecovery() throws {
        let run = try runWorkload(mvcc: false, writes: 1)
        let wal = read("wal")
        run.db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(run.db) {
            try run.baseData.write(to: file("blazedb"))
            try run.baseCatalog.write(to: file("meta"))
            try wal.prefix(wal.count - 1).write(to: file("wal"))
            let db = try open()
            let id = try db.insert(record(77, large: false))
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                let again = try open()
                XCTAssertEqual(try again.fetch(id: id)?.storage["value"]?.intValue, 77)
                try again.close()
            }
        }
    }

    /// An open snapshot keeps reading a record that was deleted after it started, also across a checkpoint.
    func testCheckpointDoesNotEmptyPagesASnapshotStillReads() throws {
        let db = try open()
        db.setMVCCEnabled(true)
        let id = try db.insert(record(1, large: false))
        try db.persist()
        let page = try XCTUnwrap(db.collection.indexMap[id]?.first)
        try db.delete(id: id)
        try db.persist()
        db.collection.store.pageCache.clear()
        XCTAssertNotNil(try db.collection.store.readPage(index: page))
        XCTAssertNil(try db.fetch(id: id))
        try db.close()
        let again = try open()
        XCTAssertEqual(try again.fetchAll().count, 0)
        try again.close()
    }
}
#endif
