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
        /// The first blocks of the WAL at that time. They say how far it was confirmed.
        let walStart: Data
        let catalog: Data

        /// The WAL as it was then, or cut off a bit later, from what it became.
        func wal(from later: Data, size: Int? = nil) -> Data {
            walStart + later.prefix(size ?? walSize).dropFirst(walStart.count)
        }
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
        // "body" sorts before "id" and pushes it off the first page. The id depends only on the value,
        // so a seed always gives the same run.
        BlazeDataRecord([
            "id": .uuid(UUID(uuidString: String(format: "%08X-0000-4000-8000-%012X", UInt32(truncatingIfNeeded: value &* 2_654_435_761), value))!),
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
        // As every 100 changes. The public one also takes the start off the log, and the next write would put it back.
        try db.collection.persist(keepingLog: true)
        func walStart() -> Data { read("wal").prefix(WriteAheadLog.startSize) }
        XCTAssertEqual(read("wal").count, WriteAheadLog.startSize, "persist must leave no record in the WAL")
        var baseData = read("blazedb"), baseCatalog = read("meta")

        var random = seed
        func next(_ bound: Int) -> Int {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            return Int((random >> 33) % UInt64(bound))
        }
        var steps = [Step(model: model, walSize: WriteAheadLog.startSize, walStart: walStart(), catalog: baseCatalog)]
        for i in 0..<writes {
            let value = 1_000 + i, large = next(4) == 0
            let ids = model.keys.sorted { $0.uuidString < $1.uuidString }
            switch next(10) {
            case 0..<3:
                model[try db.insert(record(value, large: large))] = value
            case 3..<6 where !ids.isEmpty:
                let id = ids[next(ids.count)]
                var row = record(value, large: large)
                row.storage["id"] = .uuid(id)
                try db.update(id: id, with: row)
                model[id] = value
            case 6..<9 where !ids.isEmpty:
                let id = ids[next(ids.count)]
                try db.delete(id: id)
                model[id] = nil
            default:
                let values = (0..<3).map { value * 10 + $0 }
                for (id, value) in zip(try db.insertMany(values.map { record($0, large: $0 % 3 == 0) }), values) { model[id] = value }
            }
            let walSize = read("wal").count
            if walSize < steps[steps.count - 1].walSize {
                // The log was emptied. The files from before that are never on the drive with this log.
                (baseData, baseCatalog, steps) = (read("blazedb"), read("meta"), [])
            }
            steps.append(Step(model: model, walSize: walSize, walStart: walStart(), catalog: read("meta")))
        }
        if writes > 1 { XCTAssertGreaterThan(steps.count, 8, "too few writes since the log was emptied") }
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
        // More seeds locally: BLAZEDB_CRASH_SEEDS=40
        let seeds = UInt64(ProcessInfo.processInfo.environment["BLAZEDB_CRASH_SEEDS"] ?? "") ?? 3
        for (mvcc, seed) in [false, true].flatMap({ mvcc in (1...seeds).map { (mvcc, $0) } }) {
            try setUpWithError()
            let run = try runWorkload(mvcc: mvcc, writes: 30, seed: seed)
            let wal = read("wal")
            run.db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(run.db) {
                for (i, step) in run.steps.enumerated() {
                    try assertRecovers(step.model, data: run.baseData, catalog: run.baseCatalog, wal: step.wal(from: wal), mvcc: mvcc, "mvcc=\(mvcc) seed=\(seed) write \(i)")
                    if i + 1 < run.steps.count, run.steps[i + 1].walSize - step.walSize > 1 {
                        let torn = run.steps[i + 1].walSize - 1
                        try assertRecovers(step.model, or: run.steps[i + 1].model, data: run.baseData, catalog: run.baseCatalog, wal: step.wal(from: wal, size: torn), mvcc: mvcc, "mvcc=\(mvcc) seed=\(seed) torn write \(i + 1)")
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

    /// On iOS the catalog cannot be written while the device is locked, but the WAL can.
    func testWritesSucceedAndSurviveWhileTheCatalogCannotBeSaved() throws {
        for mvcc in [false, true] {
            try setUpWithError()
            let db = try open()
            if mvcc { db.setMVCCEnabled(true) }
            var model: Model = [:]
            setenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE", "1", 1)
            for value in 0..<230 { model[try db.insert(record(value, large: false))] = value }
            db.collection.store.simulateCrashForTests()
            unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
            try withExtendedLifetime(db) {
                let again = try open()
                XCTAssertEqual(try values(in: again), model, "mvcc=\(mvcc)")
                try again.close()
            }
            tearDown()
        }
        try setUpWithError()
    }

    /// A long run of writes must not let the log, and the memory its pages take, grow without limit.
    func testWALIsEmptiedOnceItIsLarge() throws {
        let db = try open()
        var largest = 0
        for value in 0..<2_500 {
            _ = try db.insert(record(value, large: false))
            if value % 50 == 0 { largest = max(largest, read("wal").count) }
        }
        XCTAssertLessThan(largest, 1 << 20)
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            let again = try open()
            XCTAssertEqual(try again.fetchAll().count, 2_500)
            try again.close()
        }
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
            try run.steps[0].wal(from: wal, size: wal.count - 1).write(to: file("wal"))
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

    // MARK: - Operations that throw

    /// A write that threw must not take effect later, and must not keep the next one from being durable.
    func testFailedBatchLeavesNothingForRecovery() throws {
        for mvcc in [false, true] {
            try setUpWithError()
            let run = try runWorkload(mvcc: mvcc, writes: 10)
            var model = try XCTUnwrap(run.steps.last).model
            let ids = model.keys.sorted { $0.uuidString < $1.uuidString }
            var duplicate = record(1, large: false).storage
            duplicate["id"] = .uuid(ids[0])
            let batch = [record(9_001, large: false), record(9_002, large: true), BlazeDataRecord(duplicate)]
            XCTAssertThrowsError(try run.db.insertMany(batch))
            try run.db.delete(id: ids[1])
            model[ids[1]] = nil
            XCTAssertThrowsError(try run.db.insertMany(batch))
            model[try run.db.insert(record(9_003, large: false))] = 9_003
            run.db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(run.db) {
                let db = try open()
                try assertHolds(model, db, "mvcc=\(mvcc)")
                try db.close()
            }
            tearDown()
        }
        try setUpWithError()
    }

    func testDeleteAfterRecoveryOfAnEmptyIndexKeepsTheIndexWorking() throws {
        let db = try open()
        try db.collection.createIndex(on: "group")
        try db.persist()
        let id = try db.insert(record(1, large: false))
        try db.delete(id: id)
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            let again = try open()
            try again.insert(record(4, large: false))
            XCTAssertEqual(try again.collection.fetch(byIndexedField: "group", value: "g1").count, 1)
            try again.close()
        }
    }

    /// Older versions did not log deletes, so their WAL must not add records to the catalog.
    func testWALOfAnOlderVersionDoesNotBringBackDeletedRecords() throws {
        let run = try runWorkload(mvcc: true)
        let last = try XCTUnwrap(run.steps.last)
        var wal = read("wal")
        try run.db.collection.queue.sync(flags: .barrier) { try run.db.collection.saveLayout() }
        // Those versions also know nothing of the start of the WAL, and drop what the catalog says about it.
        func withoutLog(_ catalog: Data) throws -> Data {
            try catalog.write(to: file("copy"))
            let layout = try StorageLayout.loadSecure(from: file("copy"), signingKey: run.db.encryptionKey)
            try FileManager.default.removeItem(at: file("copy"))
            try layout.saveSecure(to: file("copy"), signingKey: run.db.encryptionKey)
            return read("copy")
        }
        let catalog = try withoutLog(read("meta")), baseCatalog = try withoutLog(run.baseCatalog), data = read("blazedb")
        run.db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(run.db) {
            var offset = WriteAheadLog.startSize, commits = 0
            var old = Data()
            while offset < wal.count {
                if wal[offset..<(offset + 4)].elementsEqual("CLAW".utf8) {
                    var head = Data(wal[offset..<(offset + 16)])
                    XCTAssertEqual(head[7] & 0x80, 0x80, "this version marks its commits")
                    head[7] &= 0x7F
                    var crc = crc32Checksum(head).littleEndian
                    old += head + Data(bytes: &crc, count: 4)
                    offset += 20
                    commits += 1
                } else {
                    let end = offset + 16 + 4096
                    let page = wal[offset..<end]
                    // Leave out what an older version did not write: the emptied pages.
                    old += page
                    offset = end
                }
            }
            XCTAssertGreaterThan(commits, 0)
            wal = old
            try wal.write(to: file("wal"))
            let log = try WriteAheadLog(logURL: file("wal"))
            XCTAssertGreaterThan(try log.replay().count, 0, "the rewritten log must still replay")
            log.close()
            try assertRecovers(last.model, data: data, catalog: catalog, wal: wal, mvcc: true, "older WAL, current catalog")
            // An older catalog stays as it was: nothing is added from this log.
            try data.write(to: file("blazedb")); try baseCatalog.write(to: file("meta")); try wal.write(to: file("wal"))
            let db = try open()
            XCTAssertTrue(Set(db.collection.indexMap.keys).isSubset(of: Set(run.steps[0].model.keys)))
            try db.close()
        }
    }

    private func crc32Checksum(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { value, _ in value & 1 == 1 ? (value >> 1) ^ 0xEDB8_8320 : value >> 1 }
        }
    }

    // MARK: - Savepoints

    func testRollbackToSavepointRestoresDeletedAndUpdatedRecords() throws {
        for mvcc in [false, true] {
            try setUpWithError()
            let db = try open()
            if mvcc { db.setMVCCEnabled(true) }
            var model: Model = [:]
            for value in 0..<6 { model[try db.insert(record(value, large: value % 3 == 0))] = value }
            try db.collection.createIndex(on: "group")
            let ids = model.keys.sorted { $0.uuidString < $1.uuidString }
            try db.beginTransaction()
            try db.savepoint("s")
            try db.delete(id: ids[0])
            try db.update(id: ids[1], with: record(50, large: true))
            try db.insert(record(51, large: false))
            try db.rollbackToSavepoint("s")
            XCTAssertEqual(try values(in: db), model, "after rollback, mvcc=\(mvcc)")
            try db.commitTransaction()
            try db.close()
            let again = try open()
            try assertHolds(model, again, "after reopening, mvcc=\(mvcc)")
            try again.close()
            tearDown()
        }
        try setUpWithError()
    }
}
#endif
