import Foundation
import XCTest
@testable import BlazeDBCore

/// What the end of a transaction leaves behind: a rollback puts everything back, and once a commit, a rollback or a
/// restore was reported as done, or a begin as failed, no later open undoes what is written from then on.
final class TransactionEndTests: XCTestCase {
    private struct Injected: Error {}
    private var dir: URL!
    private var file: URL { dir.appendingPathComponent("app.blazedb") }
    private var backup: URL { dir.appendingPathComponent("saved.blazedb") }

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("txn-end-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        BlazeAuthoritativeFileOps.beforeStepForTests = nil
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func open() throws -> BlazeDBClient { try BlazeDBClient(name: "app", fileURL: file, password: "Transaction-End-2026!") }
    private func record(_ value: Int) -> BlazeDataRecord { BlazeDataRecord(["v": .int(value)]) }
    private func values(_ db: BlazeDBClient) throws -> [Int] { try db.fetchAll().compactMap { $0.storage["v"]?.intValue }.sorted() }

    // MARK: - A rollback puts everything back

    func testARollbackRestoresTheSchemaVersionAndTheIndexes() throws {
        let db = try open()
        try db.setSchemaVersion(SchemaVersion(major: 1, minor: 0))
        try db.createIndex(on: "v")
        _ = try db.insert(BlazeDataRecord(["v": .int(1), "g": .string("a")]))
        try db.beginTransaction()
        try db.setSchemaVersion(SchemaVersion(major: 2, minor: 0))
        try db.createIndex(on: "g")
        XCTAssertEqual(try db.getSchemaVersion()?.major, 2)
        try db.rollbackTransaction()
        XCTAssertEqual(try db.getSchemaVersion()?.major, 1)
        XCTAssertEqual(Set(db.collection.secondaryIndexDefinitions.keys), ["v"])
        _ = try db.insert(BlazeDataRecord(["v": .int(2), "g": .string("a")]))
        try db.close()

        let reopened = try open()
        defer { try? reopened.close() }
        XCTAssertEqual(try reopened.getSchemaVersion()?.major, 1)
        XCTAssertEqual(Set(reopened.collection.secondaryIndexDefinitions.keys), ["v"])
        XCTAssertEqual(try reopened.query().where("g", equals: .string("a")).execute().records.count, 2)
    }

    /// The migration's changes are gone after the rollback, so it has to run again.
    func testAMigrationInARolledBackTransactionIsPlannedAgain() throws {
        struct AddField: BlazeDBMigration {
            var from: SchemaVersion { SchemaVersion(major: 1, minor: 0) }
            var to: SchemaVersion { SchemaVersion(major: 2, minor: 0) }
            func up(db: BlazeDBClient) throws {
                for record in try db.fetchAll() {
                    try db.updateFields(id: XCTUnwrap(record.storage["id"]?.uuidValue), fields: ["migrated": .bool(true)])
                }
            }
        }
        let db = try open()
        defer { try? db.close() }
        try db.setSchemaVersion(SchemaVersion(major: 1, minor: 0))
        let id = try db.insert(record(1))
        let target = SchemaVersion(major: 2, minor: 0)
        XCTAssertThrowsError(try db.transaction {
            let plan = try db.planMigration(to: target, migrations: [AddField()])
            XCTAssertTrue(try db.executeMigration(plan: plan).success)
            throw Injected()
        })
        XCTAssertNil(try db.fetch(id: id)?.storage["migrated"])
        XCTAssertEqual(try db.planMigration(to: target, migrations: [AddField()]).migrations.count, 1)
    }

    #if !BLAZEDB_LINUX_CORE
    func testARollbackRestoresTheSettingsOfTheLocationAndVectorIndexes() throws {
        for change in ["off", "other fields"] {
            let db = try open()
            _ = try db.insert(BlazeDataRecord(["lat": .double(10), "lon": .double(10), "e": .vector([1, 0]), "f": .vector([1, 0])]))
            try db.enableSpatialIndex(on: "lat", lonField: "lon")
            try db.enableVectorIndex(fieldName: "e")
            func found() throws -> [Int] {
                [try db.query().withinRadius(latitude: 10, longitude: 10, radiusMeters: 1_000).execute().records.count,
                 try db.query().vectorNearest(field: "e", to: [1, 0], limit: 5).execute().records.count]
            }
            XCTAssertEqual(try found(), [1, 1])
            try db.beginTransaction()
            if change == "off" {
                db.disableSpatialIndex()
                try db.disableVectorIndex()
            } else {
                try db.enableSpatialIndex(on: "lon", lonField: "nothing")
                try db.enableVectorIndex(fieldName: "f")
            }
            try db.rollbackTransaction()
            XCTAssertEqual(try found(), [1, 1], change)
            XCTAssertEqual(db.collection.cachedSpatialIndexedFields?.latField, "lat", change)
            XCTAssertEqual(db.collection.cachedVectorIndexedField, "e", change)
            try db.beginTransaction()
            db.disableSpatialIndex()
            try db.disableVectorIndex()
            try db.commitTransaction()
            try db.beginTransaction()
            try db.enableSpatialIndex(on: "lat", lonField: "lon")
            try db.enableVectorIndex(fieldName: "e")
            try db.rollbackTransaction()
            XCTAssertNil(db.collection.cachedSpatialIndex, change)
            XCTAssertNil(db.collection.vectorIndex, change)
            _ = try db.deleteMany(where: { _ in true })
            try db.close()
        }
    }

    /// Search, range, location and vector queries find the records as they were after a rollback of the whole transaction,
    /// after one to a savepoint, and after `restore(from:)`. `vacuum()` changes nothing for them.
    func testQueriesWithIndexesAfterTheRecordsWerePutBack() throws {
        for way in ["rollback", "savepoint", "restore", "vacuum"] {
            let toSavepoint = way == "savepoint"
            let db = try open()
            func place(_ title: String, _ position: Double, _ vector: [Double]) -> BlazeDataRecord {
                BlazeDataRecord(["title": .string(title), "n": .int(Int(position)), "lat": .double(position), "lon": .double(position), "e": .vector(vector)])
            }
            let changed = try db.insert(place("apple", 10, [1, 0]))
            let deleted = try db.insert(place("cherry", 20, [0, 1]))
            try db.collection.enableSearch(on: ["title"])
            try db.enableSpatialIndex(on: "lat", lonField: "lon")
            try db.collection.createRangeIndex(on: "n")
            try db.enableVectorIndex(fieldName: "e")
            func check(_ what: String, _ expected: [String: Int], line: UInt = #line) throws {
                for (word, count) in expected where Double(word) == nil {
                    XCTAssertEqual(try db.collection.searchOptimized(query: word, in: ["title"]).count, count, "\(what): \(word)", line: line)
                }
                for (position, count) in expected {
                    guard let position = Double(position) else { continue }
                    let near = try db.query().withinRadius(latitude: position, longitude: position, radiusMeters: 1_000).execute().records
                    XCTAssertEqual(near.count, count, "\(what): records near \(position)", line: line)
                    let range = try db.query().whereRange("n", min: .int(Int(position) - 1), max: .int(Int(position) + 1)).execute().records
                    XCTAssertEqual(range.count, count, "\(what): records from \(position - 1) to \(position + 1)", line: line)
                }
            }
            let before = ["apple": 1, "banana": 0, "cherry": 1, "date": 0, "10": 1, "20": 1, "50": 0, "60": 0]
            try check("before", before)
            let backup = dir.appendingPathComponent("indexes.blazedb")
            if way == "restore" { let _: BackupStats = try db.backup(to: backup) } else if way != "vacuum" { try db.beginTransaction() }
            if toSavepoint { try db.savepoint("start") }
            try db.update(id: changed, with: place("banana", 50, [0, 5]))
            try db.delete(id: deleted)
            _ = try db.insert(place("date", 60, [5, 5]))
            let changedTo = ["apple": 0, "banana": 1, "cherry": 0, "date": 1, "10": 0, "20": 0, "50": 1, "60": 1]
            try check("changed", changedTo)
            switch way {
            case "savepoint": try db.rollbackToSavepoint("start")
            case "restore": try db.restore(from: backup)
            case "vacuum": let _: Int = try db.vacuum()
            default: try db.rollbackTransaction()
            }
            let after = way == "vacuum" ? changedTo : before
            try check("after \(way)", after)
            XCTAssertNotNil(db.collection.cachedSpatialIndex)
            XCTAssertTrue(db.collection.hasRangeIndex(for: "n"), way)
            XCTAssertEqual(db.collection.vectorIndex?.getStats().totalVectors, 2)
            if toSavepoint { try db.commitTransaction() }
            try check("later", after)
            _ = try db.insert(place("elder", 70, [1, 1]))
            try check("after another insert", after.merging(["elder": 1, "70": 1]) { $1 })
            _ = try db.deleteMany(where: { _ in true })
            try db.close()
        }
    }
    #endif

    // MARK: - Savepoints

    /// The log holds the changes made after the savepoint. If it stays, they would come back.
    func testASavepointRollbackThatCannotRemoveTheLogIsNotReportedAsDone() throws {
        let db = try open()
        let id = try db.insert(record(1))
        try db.beginTransaction()
        try db.savepoint("s")
        try db.updateFields(id: id, fields: ["v": .int(100)])
        var fired = 0
        BlazeAuthoritativeFileOps.beforeStepForTests = { step, url in
            guard step == .remove, url.pathExtension == "wal" else { return }
            fired += 1
            throw Injected()
        }
        XCTAssertThrowsError(try db.rollbackToSavepoint("s"))
        BlazeAuthoritativeFileOps.beforeStepForTests = nil
        XCTAssertEqual(fired, 1)
        XCTAssertThrowsError(try db.rollbackToSavepoint("s"))
        XCTAssertThrowsError(try db.commitTransaction())
        try db.close()
        let reopened = try open()
        defer { try? reopened.close() }
        XCTAssertEqual(try values(reopened), [1])
    }

    // MARK: - A failure at every step

    /// Fails every single step on the transaction's files: alone, twice, from there on, and from there on except for
    /// removing files. Then checks the files that a
    /// killed process leaves, and the ones that a power loss leaves when nothing unsynced arrived.
    func testNoLaterOpenUndoesConfirmedWrites() throws {
        for end in ["commit", "commit, then rollback", "commit, then reopen", "rollback", "rollback, then reopen", "begin", "begin, then reopen",
                    "restore", "restore, then reopen"] {
            var steps = Int.max, at = 0, fired = 0, reported = 0, threw = 0
            while at < steps {
                for (count, onlySyncs) in [(1, false), (2, false), (Int.max, false), (Int.max, true)] {
                    try FileManager.default.removeItem(at: dir)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let disk = SyncedFiles(dir)
                    var db = try open()
                    _ = try db.insert(record(1))
                    var before = [1], after = [1, 2]
                    switch end {
                    case _ where end.hasPrefix("commit"): try db.beginTransaction(); _ = try db.insert(record(2))
                    case _ where end.hasPrefix("rollback"): try db.beginTransaction(); _ = try db.insert(record(2)); (before, after) = ([1], [1])
                    case _ where end.hasPrefix("begin"): (before, after) = ([1], [1])
                    default: _ = try db.backup(to: backup); _ = try db.insert(record(2)); (before, after) = ([1, 2], [1])
                    }
                    disk.failFrom(at, count: count, onlySyncs: onlySyncs)
                    var worked = true
                    do {
                        switch end {
                        case _ where end.hasPrefix("commit"): try db.commitTransaction()
                        case _ where end.hasPrefix("rollback"): try db.rollbackTransaction()
                        case _ where end.hasPrefix("begin"): try db.beginTransaction()
                        default: try db.restore(from: backup)
                        }
                    } catch {
                        worked = false
                        disk.stopFailing()
                        if end == "commit, then rollback", (try? db.rollbackTransaction()) != nil { after = before }
                        if end.hasSuffix("reopen") {
                            try db.close()
                            db = try self.open()
                            let found = try values(db)
                            XCTAssertTrue(found == before || found == after, "\(end), step \(at): \(found)")
                            (before, after) = (found, found)
                        }
                    }
                    steps = min(steps, disk.failed == 0 ? disk.steps : .max)
                    fired += disk.failed
                    if worked { reported += 1 } else { threw += 1 }
                    disk.stopFailing()
                    // A begin that worked is no end. A commit that threw leaves its transaction open.
                    let open = db.transactionIndexMapSnapshot != nil
                    var confirmed = worked ? after : nil
                    if !open, (try? db.insert(record(3))) != nil { confirmed = (confirmed ?? before) + [3] }

                    let failures = count < .max ? "\(count)" : onlySyncs ? "all syncs" : "all"
                    let what = "\(end), failures from step \(at) on (\(failures)), \(worked ? "reported as done" : "threw")"
                    let images = [("killed", try disk.now()), ("power loss", try disk.afterPowerLoss())]
                    try? db.close()
                    for (name, files) in images {
                        try disk.place(files)
                        let found: [Int]
                        do {
                            let again = try self.open()
                            found = try values(again)
                            // The next open does not undo what is written now either.
                            _ = try again.insert(record(4))
                            try again.close()
                            let last = try self.open()
                            XCTAssertEqual(try values(last), found + [4], "\(what), \(name), second open")
                            try last.close()
                        } catch { XCTFail("\(what), \(name): \(error)"); continue }
                        if let confirmed, !open {
                            // Where the call threw and a later write was accepted, either result is fine, but not without that write.
                            XCTAssertTrue(found == confirmed || (!worked && found == after + [3]), "\(what), \(name): \(found), expected \(confirmed)")
                        } else if open, !db.transactionRecoveryRequired {
                            XCTAssertEqual(found, before, "\(what), \(name): the transaction goes on, so nothing of it may stay")
                        } else {
                            XCTAssertTrue(found == before || found == after, "\(what), \(name): \(found), expected \(before) or \(after)")
                        }
                    }
                }
                at += 1
            }
            print("\(end): \(steps) steps, \(fired) failures fired, \(reported) reported as done, \(threw) threw")
            XCTAssertGreaterThan(steps, 3, end)
            XCTAssertGreaterThan(fired, steps, end)
            XCTAssertGreaterThan(reported, 0, end)
            XCTAssertGreaterThan(threw, 0, end)
        }
    }

    /// `transaction { }` must not say that the backup is restored: the commit can be saved, and an app that repeats the
    /// transaction would store it twice.
    func testATransactionBlockSaysWhenTheResultIsNotKnown() async throws {
        let first = try openWithOneRecord()
        await check(first) { try first.transaction { try self.insertThenFailTheEndOfTheCommit(first) } }
        let second = try openWithOneRecord()
        await check(second) { try await second.transaction { () async throws in try self.insertThenFailTheEndOfTheCommit(second) } }
    }

    private func openWithOneRecord() throws -> BlazeDBClient {
        let db = try open()
        _ = try db.insert(record(1))
        return db
    }

    /// The commit writes that it began, which works. From the step on in which it writes that it is done, all fail.
    private func insertThenFailTheEndOfTheCommit(_ db: BlazeDBClient) throws {
        _ = try db.insert(record(2))
        var steps = 0
        BlazeAuthoritativeFileOps.beforeStepForTests = { _, _ in
            steps += 1
            if steps > 3 { throw Injected() }
        }
    }

    private func check(_ db: BlazeDBClient, _ transaction: () async throws -> Void, line: UInt = #line) async {
        var thrown = "nothing"
        do { try await transaction() } catch { thrown = "\(error)" }
        BlazeAuthoritativeFileOps.beforeStepForTests = nil
        XCTAssertTrue(thrown.contains("not known whether the commit is saved"), thrown, line: line)
        XCTAssertFalse(thrown.contains("ollback"), thrown, line: line)
        func afterwards() throws {
            XCTAssertThrowsError(try db.insert(record(3)), line: line)
            try db.close()
            let reopened = try open()
            XCTAssertEqual(try values(reopened), [1, 2], "saved, although the call threw", line: line)
            _ = try reopened.deleteMany(where: { _ in true })
            try reopened.close()
        }
        XCTAssertNoThrow(try afterwards(), line: line)
    }

    /// The next open puts the backup back, so no call may report anything as saved, or show the state in between.
    func testNothingWorksAfterAFailedRollback() throws {
        for mvcc in [false, true] {
            let db = try open()
            db.setMVCCEnabled(mvcc)
            try db.setSchemaVersion(SchemaVersion(major: 1, minor: 0))
            let id = try db.insert(record(1))
            try db.beginTransaction()
            try db.updateFields(id: id, fields: ["v": .int(100)])
            let query = db.query()
            var fired = 0
            BlazeAuthoritativeFileOps.beforeStepForTests = { _, _ in fired += 1; throw Injected() }
            XCTAssertThrowsError(try db.rollbackTransaction())
            BlazeAuthoritativeFileOps.beforeStepForTests = nil
            XCTAssertGreaterThan(fired, 0)
            for (name, call) in [
                ("insert", { _ = try db.insert(self.record(2)) }), ("fetchAll", { _ = try db.fetchAll() }),
                ("query", { _ = try db.query().execute() }), ("a query made before", { _ = try query.execute() }),
                ("setSchemaVersion", { try db.setSchemaVersion(SchemaVersion(major: 7, minor: 0)) }),
                ("clearReuseablePages", { try db.clearReuseablePages() }), ("begin", { try db.beginTransaction() }),
                ("persist", { try db.persist() }), ("getSchemaVersion", { _ = try db.getSchemaVersion() }),
                ("a query after setMVCCEnabled", { db.setMVCCEnabled(true); _ = try db.query().execute() }),
            ] as [(String, () throws -> Void)] { XCTAssertThrowsError(try call(), "\(name), MVCC \(mvcc)") }
            try db.close()
            let reopened = try open()
            XCTAssertEqual(try values(reopened), [1])
            XCTAssertEqual(try reopened.getSchemaVersion()?.major, 1)
            _ = try reopened.deleteMany(where: { _ in true })
            try reopened.close()
        }
    }
}

/// Follows which of the transaction's files, and which names of them, reached the disk.
private final class SyncedFiles {
    private struct Injected: Error {}
    private let dir: URL
    private var names: [String: UInt64] = [:]
    private var contents: [UInt64: Data] = [:]
    private var failAt = Int.max, failures = 0, onlySyncs = false
    private(set) var steps = 0, failed = 0

    init(_ dir: URL) {
        self.dir = dir
        BlazeAuthoritativeFileOps.beforeStepForTests = { [weak self] step, url in try self?.before(step, url) }
    }

    func failFrom(_ step: Int, count: Int, onlySyncs: Bool) {
        (steps, failed, failAt, failures, self.onlySyncs) = (0, 0, step, count, onlySyncs)
    }
    func stopFailing() { failures = 0 }

    private func before(_ step: BlazeAuthoritativeFileOps.Step, _ url: URL) throws {
        guard url.path.hasPrefix(dir.path) else { return }
        defer { steps += 1 }
        if steps >= failAt, failed < failures, !(onlySyncs && step == .remove) { failed += 1; throw Injected() }
        switch step {
        case .syncFile: contents[try inode(url)] = try Data(contentsOf: url)
        case .syncFolder: names = try transactionFiles().reduce(into: [:]) { $0[$1] = try inode(dir.appendingPathComponent($1)) }
        case .remove: break
        }
    }

    private func inode(_ url: URL) throws -> UInt64 {
        try XCTUnwrap((FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.uint64Value)
    }

    private func transactionFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("txn_in_progress") }
    }

    func now() throws -> [String: Data] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).reduce(into: [:]) { $0[$1] = try Data(contentsOf: dir.appendingPathComponent($1)) }
    }

    func afterPowerLoss() throws -> [String: Data] {
        var files = try now()
        for name in try transactionFiles() { files[name] = nil }
        for (name, inode) in names { files[name] = contents[inode] ?? Data() }
        return files
    }

    func place(_ files: [String: Data]) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) { try FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        for (name, data) in files { try data.write(to: dir.appendingPathComponent(name)) }
    }
}
