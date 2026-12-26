import Foundation
import XCTest
@testable import BlazeDBCore

/// Confirmed writes are in the write-ahead log only, until a checkpoint. A database whose log is gone, was emptied or
/// was cut off must not open as if nothing had happened. One that is complete without its log has to open.
final class MissingWriteAheadLogTests: XCTestCase {
    private var folder: URL!
    private let password = "Missing-Log-2026!"
    private let start = WriteAheadLog.startSize
    private typealias Files = [String: Data]
    private typealias Model = [UUID: Int]

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("missing-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        PageStore._setCheckpointFsyncFailureForTests(false)
        WriteAheadLog.cutFailsForTests = false
        BlazeAuthoritativeFileOps.orderedSyncForTests = nil
        BlazeAuthoritativeFileOps.beforeStepForTests = nil
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - Helpers

    private func url(_ name: String, _ ext: String) -> URL { folder.appendingPathComponent(name).appendingPathExtension(ext) }

    private func failNextOrderedSync(_ error: Int32) {
        BlazeAuthoritativeFileOps.orderedSyncForTests = { _ in
            BlazeAuthoritativeFileOps.orderedSyncForTests = nil
            return error
        }
    }

    private func open(_ name: String = "app") throws -> BlazeDBClient {
        BlazeDBClient.clearCachedKey()
        return try BlazeDBClient(name: "app", fileURL: url(name, "blazedb"), password: password)
    }

    /// Every file of a database, by what follows its name.
    private func files(_ name: String = "app") throws -> Files {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).reduce(into: [:]) { found, file in
            guard file.hasPrefix(name + "."), !file.hasSuffix(".lock") else { return }
            found[String(file.dropFirst(name.count + 1))] = try Data(contentsOf: folder.appendingPathComponent(file))
        }
    }

    /// Puts a database there as these files, and nothing else.
    private func place(_ files: Files, as name: String) throws {
        for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) where file.hasPrefix(name + ".") {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(file))
        }
        for (ext, data) in files { try data.write(to: folder.appendingPathComponent("\(name).\(ext)")) }
    }

    private func emptyFolder() throws {
        for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(file))
        }
    }

    private func record(_ n: Int, large: Bool = false) -> BlazeDataRecord {
        BlazeDataRecord(["n": .int(n), "text": .string(String(repeating: "\(n) ", count: large ? 2_500 : 1))])
    }

    private func values(_ db: BlazeDBClient) throws -> Model {
        try db.fetchAll().reduce(into: [:]) { $0[try XCTUnwrap($1.storage["id"]?.uuidValue)] = $1.storage["n"]?.intValue }
    }

    /// The files of a database that was killed after confirmed writes, and what it held.
    private func killed(savedBefore: Int = 20, writes: Int = 12, mvcc: Bool = false) throws -> (files: Files, model: Model) {
        try place([:], as: "app")
        var model: Model = [:]
        if savedBefore > 0 {
            let db = try open()
            for n in 0..<savedBefore { model[try db.insert(record(n, large: n % 7 == 0))] = n }
            try db.close()
        }
        let db = try open()
        if mvcc { db.setMVCCEnabled(true) }
        let old = Array(model.keys)
        for n in 0..<writes {
            switch n % 3 {
            case 1 where n < old.count:
                try db.updateFields(id: old[n], fields: ["n": .int(-n)])
                model[old[n]] = -n
            case 2 where n < old.count:
                try db.delete(id: old[n])
                model[old[n]] = nil
            default:
                model[try db.insert(record(1_000 + n, large: n % 4 == 0))] = 1_000 + n
            }
        }
        db.collection.store.simulateCrashForTests()
        return try withExtendedLifetime(db) { (try files(), model) }
    }

    private func assertOpens(_ files: Files, with model: Model, _ what: String, times: Int = 2, line: UInt = #line) {
        do {
            try place(files, as: "copy")
            for time in 1...times {
                let db = try open("copy")
                XCTAssertEqual(try values(db), model, "\(what), open \(time)", line: line)
                try db.close()
            }
        } catch { XCTFail("\(what): \(error)", line: line) }
    }

    /// Refused every time, with an error that helps, and not one file is changed, added or gone.
    private func assertRefused(_ files: Files, _ what: String, saying expected: String, line: UInt = #line) throws {
        try place(files, as: "copy")
        for time in 1...3 {
            XCTAssertThrowsError(try open("copy"), "\(what), open \(time)", line: line) { error in
                guard case BlazeDBError.corruptedData(let location, let reason) = error else {
                    return XCTFail("\(what): \(error)", line: line)
                }
                XCTAssertTrue(location.hasSuffix(".wal"), location, line: line)
                XCTAssertTrue(reason.contains(expected), "\(what): \(reason)", line: line)
                XCTAssertTrue(reason.contains("no data was changed") && reason.contains("recoverDatabase"), reason, line: line)
            }
            XCTAssertEqual(try self.files("copy"), files, "\(what) changed a file at open \(time)", line: line)
        }
    }

    // MARK: - The log is gone or incomplete

    func testALogThatIsGoneOrCutOffIsRefused() throws {
        for (savedBefore, mvcc) in [(0, false), (20, false), (20, true)] {
            let (files, model) = try killed(savedBefore: savedBefore, mvcc: mvcc)
            let log = try XCTUnwrap(files["wal"]), what = "\(savedBefore) saved before, mvcc \(mvcc)"
            assertOpens(files, with: model, "complete, \(what)")

            var damaged = files
            damaged["wal"] = nil
            try assertRefused(damaged, "missing, \(what)", saying: "is missing")
            damaged["wal"] = Data()
            try assertRefused(damaged, "emptied, \(what)", saying: "is empty")
            for length in [1, 40, 4_096, start - 1] {
                damaged["wal"] = log.prefix(length)
                try assertRefused(damaged, "cut to \(length), \(what)", saying: "at its start")
            }
            for length in [start, start + 100, (start + log.count) / 2, log.count - 1] {
                damaged["wal"] = log.prefix(length)
                try assertRefused(damaged, "cut to \(length), \(what)", saying: "before the end of what was confirmed")
            }
            // What was written last has nothing behind it, so without the mark it looks like an interrupted write.
            damaged["wal"] = log.prefix(log.count - WriteAheadLog.commitRecordSize) + Data(count: WriteAheadLog.commitRecordSize)
            try assertRefused(damaged, "last commit is zeros, \(what)", saying: "before the end of what was confirmed")
            var flipped = log
            flipped[log.count - 2_000] ^= 4
            damaged["wal"] = flipped
            try assertRefused(damaged, "one bit in the last page, \(what)", saying: "before the end of what was confirmed")
        }
    }

    /// Everything until the last checkpoint is in the other files, so this would lose nothing. Nobody can tell from
    /// the files, though: the first write after a checkpoint is in the log only.
    func testALogThatIsGoneIsRefusedAfterACheckpointToo() throws {
        let db = try open()
        for n in 0..<100 { _ = try db.insert(record(n)) }
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            var files = try self.files()
            XCTAssertEqual(files["wal"]?.count, start)
            assertOpens(files, with: try values(try reopened(files)), "with its log")
            files["wal"] = nil
            try assertRefused(files, "without its log", saying: "is missing")
        }
    }

    private func reopened(_ files: Files) throws -> BlazeDBClient {
        try place(files, as: "read")
        return try open("read")
    }

    func testTheLogOfOtherFilesIsRefused() throws {
        let (first, _) = try killed(), (second, _) = try killed()
        var mixed = first
        mixed["wal"] = second["wal"]
        try assertRefused(mixed, "the log of another database", saying: "belongs to other files")

        // An old copy is put over a database that was killed, and its log stays behind. Its records would be written
        // over the old ones.
        let db = try open()
        let saved = try values(db)
        try db.close()
        let closed = try files()
        XCTAssertEqual(closed["wal"]?.count, 0)
        let later = try open()
        _ = try later.insert(record(5_000))
        later.collection.store.simulateCrashForTests()
        try withExtendedLifetime(later) {
            var mixed = closed
            mixed["wal"] = try files()["wal"]
            try assertRefused(mixed, "an old copy next to a newer log", saying: "belongs to other files")
        }
        assertOpens(closed, with: saved, "the old copy with its own log")
    }

    // MARK: - Complete without a log

    func testAClosedDatabaseNeedsNoLog() throws {
        for writes in [0, 1, 12, 230] {
            try place([:], as: "app")
            let db = try open()
            for n in 0..<writes { _ = try db.insert(record(n)) }
            let model = try values(db)
            try db.close()
            var files = try self.files()
            XCTAssertEqual(files["wal"]?.count, 0, "a clean close empties the file")
            files["wal"] = nil
            assertOpens(files, with: model, "closed after \(writes) writes")
        }
        // Closed after nothing but a recovery, and after a session whose writes were all saved before.
        let (killedFiles, model) = try killed()
        try place(killedFiles, as: "app")
        try open().close()
        var files = try self.files()
        files["wal"] = nil
        assertOpens(files, with: model, "recovered and closed")
        try place(killedFiles, as: "app")
        let db = try open()
        try db.persist()
        try db.close()
        files = try self.files()
        files["wal"] = nil
        assertOpens(files, with: model, "saved and closed")
    }

    /// Reading does not write: no start in the log, and the catalog stays as it is.
    func testASessionThatOnlyReadsChangesNothing() throws {
        let first = try open()
        _ = try first.insert(record(1))
        try first.close()
        let before = try files()
        let db = try open()
        XCTAssertEqual(try db.count(), 1)
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            XCTAssertEqual(try files(), before)
            var files = before
            files["wal"] = nil
            assertOpens(files, with: try values(try reopened(before)), "killed after reading")
        }
    }

    func testCopiesMadeByTheDatabaseNeedNoLog() throws {
        let db = try open()
        for n in 0..<30 { _ = try db.insert(record(n)) }
        let model = try values(db)
        _ = try db.backup(to: url("backup", "blazedb"))
        _ = try db.insert(record(99))
        let copy = try files("backup")
        XCTAssertNil(copy["wal"])
        assertOpens(copy, with: model, "backup")

        // The backup is put in place by hand, and the log of the killed database is forgotten there.
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            var mixed = copy
            mixed["wal"] = try files()["wal"]
            try assertRefused(mixed, "a backup next to a leftover log", saying: "belongs to other files")
        }
    }

    // MARK: - Interrupted

    /// What an interrupted transaction, savepoint or vacuum left is undone first. Its log is thrown away then, so a
    /// missing one is fine.
    func testAnInterruptedTransactionIsUndoneWithoutItsLog() throws {
        for rollsBackToSavepoint in [false, true] {
            try emptyFolder()
            let db = try open()
            for n in 0..<10 { _ = try db.insert(record(n)) }
            let model = try values(db)
            try db.beginTransaction()
            for n in 10..<15 { _ = try db.insert(record(n)) }
            if rollsBackToSavepoint {
                try db.savepoint("half")
                _ = try db.insert(record(20))
                try db.rollbackToSavepoint("half")
                XCTAssertEqual(try db.count(), 15)
                _ = try db.insert(record(21))
            }
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                try FileManager.default.removeItem(at: url("app", "wal"))
                for _ in 0..<3 {
                    let again = try open()
                    XCTAssertEqual(try values(again), model)
                    try again.close()
                }
            }
        }
    }

    /// 2.8.2 puts the copy back too, but leaves the log, and then refuses it. Everything from before the transaction is
    /// there, so this version has to open it, without what the transaction wrote.
    func testAnInterruptedTransactionThat282Undid() throws {
        for (writesBefore, savepoint) in [(true, false), (false, false), (true, true)] {
            try emptyFolder()
            let other = try killed().files["wal"]
            try emptyFolder()
            let first = try open()
            for n in 0..<10 { _ = try first.insert(record(n)) }
            try first.close()
            let db = try open()
            if writesBefore { _ = try db.insert(record(10)) }
            let model = try values(db)
            try db.beginTransaction()
            for n in 20..<25 { _ = try db.insert(record(n)) }
            if savepoint {
                try db.savepoint("half")
                _ = try db.insert(record(30))
                try db.rollbackToSavepoint("half")
                _ = try db.insert(record(31))
            }
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                var files = try self.files()
                XCTAssertGreaterThan(try XCTUnwrap(files["wal"]).count, start)
                for (ext, copy) in [("blazedb", db.transactionBackupURL), ("meta", db.transactionBackupURL.deletingPathExtension().appendingPathExtension("meta"))] {
                    files[ext] = try Data(contentsOf: copy)
                }
                assertOpens(files, with: model, "writes before \(writesBefore), savepoint \(savepoint)")
                // A recovery must not bring back what the transaction wrote.
                try place(files, as: "copy")
                try place([:], as: "recovered")
                _ = try BlazeDBClient.recoverDatabase(at: url("copy", "blazedb"), password: password, to: url("recovered", "blazedb"))
                assertOpens(try self.files("recovered"), with: model, "recovered, writes before \(writesBefore), savepoint \(savepoint)")
                // The log of something else is still refused, and one that is gone is fine.
                files["wal"] = other
                try assertRefused(files, "another log", saying: "move copy.wal away")
                files["wal"] = nil
                assertOpens(files, with: model, "without the log")
            }
        }
    }

    /// The files of a database whose interrupted transaction was undone are copied, and put back later. The log that is
    /// there by then has confirmed writes, not undone ones.
    func testALaterLogIsNotTakenForTheUndoneOne() throws {
        let db = try open()
        for n in 0..<10 { _ = try db.insert(record(n)) }
        try db.beginTransaction()
        for n in 20..<24 { _ = try db.insert(record(n)) }
        db.collection.store.simulateCrashForTests()
        let copy = try withExtendedLifetime(db) {
            try open().close()
            return try files()
        }
        let later = try open()
        for n in 100..<140 { _ = try later.insert(record(n)) }
        let model = try values(later)
        later.collection.store.simulateCrashForTests()
        try withExtendedLifetime(later) {
            assertOpens(try files(), with: model, "with its own catalog")
            var mixed = copy
            mixed["wal"] = try files()["wal"]
            try assertRefused(mixed, "the older files next to the later log", saying: "belongs to other files")
        }
    }

    func testARolledBackAndACommittedTransactionSurviveAKill() throws {
        for commits in [false, true] {
            try place([:], as: "app")
            let db = try open()
            for n in 0..<10 { _ = try db.insert(record(n)) }
            try db.beginTransaction()
            for n in 10..<15 { _ = try db.insert(record(n)) }
            if commits { try db.commitTransaction() } else { try db.rollbackTransaction() }
            _ = try db.insert(record(50))
            let model = try values(db)
            XCTAssertEqual(model.count, commits ? 16 : 11)
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                var files = try self.files()
                assertOpens(files, with: model, "commits \(commits)")
                files["wal"] = nil
                try assertRefused(files, "commits \(commits), log missing", saying: "is missing")
            }
        }
    }

    func testVacuumAndRestoreKeepTheLogKnown() throws {
        let db = try open()
        for n in 0..<40 { _ = try db.insert(record(n)) }
        _ = try db.backup(to: url("backup", "blazedb"))
        let saved = try values(db)
        for (what, work) in [("vacuum", { _ = try db.vacuum() }), ("restore", { try db.restore(from: self.url("backup", "blazedb")) })] {
            try work()
            var files = try self.files()
            assertOpens(files, with: saved, "killed right after \(what)")
            _ = try db.insert(record(100))
            let model = try values(db)
            files = try self.files()
            assertOpens(files, with: model, "killed after a write that followed \(what)")
            files["wal"] = nil
            try assertRefused(files, "log missing after \(what)", saying: "is missing")
            if what == "vacuum" { try db.delete(id: try XCTUnwrap(model.first { $0.value == 100 }).key) }
        }
        try db.close()
    }

    /// A checkpoint stops at each of its steps: the catalog is saved and the log is still full, the mark is set back
    /// and the log is still full, the log is emptied.
    func testAnInterruptedCheckpointLosesNothingAndIsNotRefused() throws {
        for mvcc in [false, true] {
            let db: BlazeDBClient = try {
                try place([:], as: "app")
                return try open()
            }()
            if mvcc { db.setMVCCEnabled(true) }
            for n in 0..<50 { _ = try db.insert(record(n, large: n % 9 == 0)) }
            let model = try values(db)
            PageStore._setCheckpointFsyncFailureForTests(true)
            XCTAssertThrowsError(try db.persist())
            PageStore._setCheckpointFsyncFailureForTests(false)
            var files = try self.files()
            assertOpens(files, with: model, "catalog saved, mvcc \(mvcc)")

            let full = try XCTUnwrap(files["wal"])
            try db.collection.persist(keepingLog: true)
            files = try self.files()
            let emptied = try XCTUnwrap(files["wal"])
            XCTAssertEqual(emptied.count, start)
            files["wal"] = emptied + full.dropFirst(start)
            assertOpens(files, with: model, "mark set back, mvcc \(mvcc)")
            files["wal"] = emptied
            assertOpens(files, with: model, "emptied, mvcc \(mvcc)")
            try db.close()
        }
    }

    /// The catalog says that it needs no log, and the process is killed before the log is emptied.
    func testAnInterruptedCloseLosesNothing() throws {
        let (before, model) = try killed()
        try place(before, as: "app")
        try open().close()
        var files = try self.files()
        files["wal"] = before["wal"]
        assertOpens(files, with: model, "closed, but the log is still there")
    }

    /// The first write of a session: the log has its id, and the catalog does not know it yet.
    func testAKillWhileTheLogIsEnteredInTheCatalog() throws {
        let first = try open()
        for n in 0..<5 { _ = try first.insert(record(n)) }
        let model = try values(first)
        try first.close()
        let closed = try files()
        let db = try open()
        _ = try db.insert(record(6))
        try db.collection.persist(keepingLog: true)  // After it the log is as it was before its first record.
        let log = try XCTUnwrap(try files()["wal"])
        try db.close()
        var files = closed
        files["wal"] = log
        assertOpens(files, with: model, "the catalog does not know the log yet")
        // The power went while the first two blocks were written.
        for arrived in [log.prefix(48), log.prefix(5_000), Data(count: start), Data(count: 4_096) + log[4_096..<start]] {
            files["wal"] = arrived
            assertOpens(files, with: model, "\(arrived.count) bytes of the start")
        }
    }

    // MARK: - The catalog cannot be saved

    /// On iOS the catalog cannot be written while the device is locked. Writing goes on, without this protection, and
    /// the log must not look like one of other files.
    func testWritesGoOnWhileTheCatalogCannotBeSaved() throws {
        let first = try open()
        _ = try first.insert(record(0))
        try first.close()
        let db = try open()
        setenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE", "1", 1)
        for n in 1..<130 { _ = try db.insert(record(n)) }
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        XCTAssertNil(db.collection.store.wal?.id)
        assertOpens(try files(), with: try values(db), "killed while locked")

        // Unlocked: the next change saves the catalog, and the log is protected again from the one after that.
        for n in 130..<133 { _ = try db.insert(record(n)) }
        XCTAssertEqual(CatalogLog.read(from: url("app", "meta")), .needed(try XCTUnwrap(db.collection.store.wal?.id)))
        let model = try values(db)
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            var files = try self.files()
            assertOpens(files, with: model, "killed after that")
            files["wal"] = nil
            try assertRefused(files, "log missing after that", saying: "is missing")
        }
    }

    /// Neither the catalog can be saved nor the start of the log taken back. A write that went on would be refused later.
    func testAWriteFailsWhenTheStartOfTheLogCannotBeTakenBack() throws {
        let db = try open()
        setenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE", "1", 1)
        WriteAheadLog.cutFailsForTests = true
        XCTAssertThrowsError(try db.insert(record(1)))
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        WriteAheadLog.cutFailsForTests = false
        assertOpens(try files(), with: [:], "after the failed write")
        _ = try db.insert(record(2))
        assertOpens(try files(), with: try values(db), "after the next one")
        try db.close()
    }

    /// After a failed sync the system may have dropped the blocks. The catalog must not need a log whose id never got to
    /// the disk, so this log goes on without one.
    func testAFailedSyncOfTheStartIsNotTakenForASuccess() throws {
        let first = try open()
        _ = try first.insert(record(0))
        try first.close()
        for what in ["blocks", "folder"] {
            let db = try open()
            if what == "blocks" {
                failNextOrderedSync(EIO)
            } else {
                BlazeAuthoritativeFileOps.beforeStepForTests = { step, _ in if step == .syncFolder { throw POSIXError(.EIO) } }
            }
            _ = try db.insert(record(1))
            BlazeAuthoritativeFileOps.beforeStepForTests = nil
            XCTAssertNil(db.collection.store.wal?.id, what)
            XCTAssertNotEqual(CatalogLog.read(from: url("app", "meta"))?.isNeeded, true, what)
            assertOpens(try files(), with: try values(db), what)
            // The next empty log gets one.
            try db.persist()
            _ = try db.insert(record(2))
            XCTAssertNotNil(db.collection.store.wal?.id, what)
            assertOpens(try files(), with: try values(db), "\(what), later")
            try db.close()
        }
        // A file system that does not know the ordered sync gets the ordinary one.
        let db = try open()
        failNextOrderedSync(ENOTSUP)
        _ = try db.insert(record(3))
        XCTAssertNotNil(db.collection.store.wal?.id)
        try db.close()
    }

    /// The mark is set back before the log is cut. When that did not get to the disk, the next checkpoint has to do it
    /// again, or the log is shorter than the mark that is there.
    func testAFailedSyncOfTheMarkIsRepeatedByTheNextCheckpoint() throws {
        let db = try open()
        for n in 0..<5 { _ = try db.insert(record(n)) }
        let model = try values(db)
        let full = try XCTUnwrap(try files()["wal"]), mark = full[4_096..<start]
        failNextOrderedSync(EIO)
        XCTAssertThrowsError(try db.persist())
        XCTAssertEqual(try files()["wal"]?.count, full.count, "the log was cut before its mark was set back")
        assertOpens(try files(), with: model, "after the failed checkpoint")
        // What the drive still has, once the system dropped the block it could not write.
        let handle = try FileHandle(forUpdating: url("app", "wal"))
        try handle.seek(toOffset: 4_096)
        try handle.write(contentsOf: Data(mark))
        try handle.close()
        try db.collection.persist(keepingLog: true)
        XCTAssertEqual(try files()["wal"]?.count, start)
        assertOpens(try files(), with: model, "after the next one")
        try db.close()
    }

    func testACloseThatCannotSaveTheCatalogKeepsTheLogKnown() throws {
        let db = try open()
        _ = try db.insert(record(1))
        try db.collection.persist(keepingLog: true)
        let model = try values(db)
        setenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE", "1", 1)
        try db.close()
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        XCTAssertEqual(try files()["wal"]?.count, start)
        assertOpens(try files(), with: model, "closed while locked")
    }

    // MARK: - The start of the log

    /// The second block is written again at every commit, so a power loss can tear it. That must not cost the database.
    func testOneDamagedBlockAtTheStartDoesNotLockTheDatabase() throws {
        let (files, model) = try killed()
        let log = try XCTUnwrap(files["wal"])
        for (what, damage) in [("first", 0..<4_096), ("second", 4_096..<start), ("first byte of the mark", 4_096..<4_097), ("position in the mark", 4_116..<4_117)] {
            var damaged = files
            damaged["wal"] = log.prefix(damage.lowerBound) + Data(repeating: 0xEE, count: damage.count) + log.dropFirst(damage.upperBound)
            assertOpens(damaged, with: model, what)
        }
        var both = files
        both["wal"] = Data(repeating: 0xEE, count: start) + log.dropFirst(start)
        try assertRefused(both, "both blocks", saying: "at its start")
    }

    /// Most apps are killed, not closed. Every session has a log with an id of its own, so the log of an earlier one is
    /// refused: somebody follows the error for a missing log, and puts the wrong one back.
    func testEverySessionHasALogOfItsOwn() throws {
        var model: Model = [:], ids: Set<UUID> = [], earlier: Data?
        for n in 0..<8 {
            let db = try open()
            XCTAssertEqual(try values(db), model)
            model[try db.insert(record(n))] = n
            ids.insert(try XCTUnwrap(db.collection.store.wal?.id))
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                var files = try self.files()
                assertOpens(files, with: model, "kill \(n)", times: 1)
                let log = files["wal"]
                if let earlier {
                    files["wal"] = earlier
                    try assertRefused(files, "the log of the session before", saying: "belongs to other files")
                }
                earlier = log
            }
        }
        XCTAssertEqual(ids.count, 8)
    }

    func testSizesDoNotCountTheStart() throws {
        let db = try open()
        _ = try db.insert(record(1))
        XCTAssertEqual(db.collection.store.walStats()?.logFileSize, 16 + 4_096 + 20)
        XCTAssertEqual(try db.stats().walSize, 16 + 4_096 + 20)
        try db.collection.persist(keepingLog: true)
        XCTAssertEqual(try db.stats().walSize, 0)
        XCTAssertEqual(try files()["wal"]?.count, start)
        try db.close()
    }

    // MARK: - Other versions

    /// Before this, the log had no start and the catalog did not mention it.
    func testFilesOfOlderVersionsOpenAsBefore() throws {
        let (files, model) = try killed()
        var old = files
        old["wal"] = try XCTUnwrap(files["wal"]).dropFirst(start)
        old["meta"] = try withoutNote(try XCTUnwrap(files["meta"]))
        assertOpens(old, with: model, "2.8.2 catalog and a log without a start")
        // 2.8.2 opened a closed database, wrote, and was killed before it saved a catalog.
        try place(files, as: "app")
        try open().close()
        old["meta"] = try self.files()["meta"]
        XCTAssertEqual(CatalogLog.read(from: url("app", "meta"))?.isNeeded, false)
        assertOpens(old, with: model, "our catalog, and a log of 2.8.2")
    }

    /// As an older version writes it.
    private func withoutNote(_ catalog: Data) throws -> Data {
        XCTAssertEqual(catalog.prefix(8), Data(#"{"log":""#.utf8))
        let end = try XCTUnwrap(catalog.range(of: Data(#"",""#.utf8))).lowerBound + 2
        return Data("{".utf8) + catalog[end...]
    }

    /// Going back to a copy that 2.8.2 made: its catalog says nothing about a log, and the log of the newer files is still
    /// there. Its records would be written over the copy.
    func testAnOldCopyNextToANewerLogIsRefused() throws {
        let first = try open()
        for n in 0..<20 { _ = try first.insert(record(n)) }
        let model = try values(first)
        try first.close()
        var copy = try files()
        copy["meta"] = try withoutNote(try XCTUnwrap(copy["meta"]))
        copy["wal"] = nil
        let db = try open()
        for n in 20..<30 { _ = try db.insert(record(n)) }
        try db.collection.persist(keepingLog: true)
        let emptied = try files()["wal"]
        _ = try db.insert(record(30))
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            var mixed = copy
            mixed["wal"] = try files()["wal"]
            try assertRefused(mixed, "a copy of 2.8.2 next to a newer log", saying: "move copy.wal away")
            assertOpens(copy, with: model, "the copy without that log")
            mixed["wal"] = emptied
            assertOpens(mixed, with: model, "a log without records can do no harm")
        }
    }

    /// An update from 2.8.2: its catalog has no room for the note, also after a kill. The first write makes room.
    func testTheFirstWriteAfterAnUpdateNotesTheLog() throws {
        for ends in ["closed", "killed"] {
            try place([:], as: "app")
            let first = try open()
            for n in 0..<20 { _ = try first.insert(record(n)) }
            try first.close()
            var files = try self.files()
            files["meta"] = try withoutNote(try XCTUnwrap(files["meta"]))
            files["wal"] = ends == "closed" ? Data() : nil
            try place(files, as: "app")
            XCTAssertNil(CatalogLog.read(from: url("app", "meta")))

            let db = try open()
            XCTAssertEqual(try db.count(), 20)
            XCTAssertEqual(try self.files()["meta"], files["meta"], "opening changed the catalog")
            _ = try db.insert(record(100))
            let model = try values(db)
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                files = try self.files()
                assertOpens(files, with: model, "written after the update")
                files["wal"] = nil
                try assertRefused(files, "log missing after the update", saying: "is missing")
            }
        }
    }

    /// 2.8.2 emptied the pages of a deleted record at once and saved the catalog later. Killed in between, it left a
    /// record in the catalog that has no page. On an iPhone that is the normal state after an update.
    func testAnUpdateWithALeftoverOfADelete() throws {
        let first = try open()
        for n in 0..<20 { _ = try first.insert(record(n)) }
        try first.persist()
        let leftover = try XCTUnwrap(first.collection.indexMap.first), page = try XCTUnwrap(leftover.value.first)
        let saved = try values(first).filter { $0.key != leftover.key }
        try first.close()
        var files = try self.files()
        files["meta"] = try withoutNote(try XCTUnwrap(files["meta"]))
        files["wal"] = Data()
        files["blazedb"]?.replaceSubrange((page * 4_096)..<((page + 1) * 4_096), with: Data(count: 4_096))
        try place(files, as: "app")

        let db = try open()
        XCTAssertEqual(try readable(db), saved)
        let new = try db.insert(record(100))
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            try place(try self.files(), as: "copy")
            for _ in 0..<2 {
                let again = try open("copy")
                XCTAssertEqual(try readable(again), saved.merging([new: 100]) { $1 })
                try again.close()
            }
            files = try self.files()
            files["wal"] = nil
            try assertRefused(files, "log missing", saying: "is missing")
        }
    }

    private func readable(_ db: BlazeDBClient) throws -> Model {
        try db.readAll().records.reduce(into: [:]) { $0[try XCTUnwrap($1.storage["id"]?.uuidValue)] = $1.storage["n"]?.intValue }
    }

    /// Saving a catalog must not lose the note, whoever saves it.
    func testEveryCatalogKeepsItsNote() throws {
        let db = try open()
        for n in 0..<350 {
            _ = try db.insert(record(n))
            XCTAssertEqual(CatalogLog.read(from: url("app", "meta")), .needed(try XCTUnwrap(db.collection.store.wal?.id)), "insert \(n)")
        }
        try db.collection.createIndex(on: "n")
        try db.collection.updateMeta(["mine": .int(1)])
        try db.collection.persist(keepingLog: true)
        XCTAssertEqual(CatalogLog.read(from: url("app", "meta")), .needed(try XCTUnwrap(db.collection.store.wal?.id)))
        try db.close()
        XCTAssertEqual(CatalogLog.read(from: url("app", "meta"))?.isNeeded, false)
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(contentsOf: url("app", "meta"))))
    }

    /// A damaged note says nothing, so the database opens as it did before there were notes.
    func testADamagedNoteDoesNotLockTheDatabase() throws {
        let (files, model) = try killed()
        for position in [10, 45, 55] {
            var damaged = files
            damaged["meta"]?[position] = UInt8(ascii: "x")
            assertOpens(damaged, with: model, "byte \(position) of the note")
        }
    }

    /// 2.7.1 to 2.8.2 read the first record, find that its length is not that of a page, and refuse before they write.
    func testOlderVersionsStopAtTheFirstRecord() throws {
        let log = [UInt8](try XCTUnwrap(try killed().files["wal"]))
        func number(_ position: Int) -> UInt32 { log[position..<(position + 4)].reversed().reduce(0) { $0 << 8 | UInt32($1) } }
        XCTAssertEqual(number(0), 0x5741_4C45)
        XCTAssertEqual(number(8), 32)
        XCTAssertEqual(number(12), BlazeBinaryEncoder.calculateCRC32(Data(log[16..<48])))
    }

    // MARK: - The way back

    func testWhatIsLeftOfARefusedDatabaseCanBeRecovered() throws {
        let (files, model) = try killed(savedBefore: 30, writes: 12)
        let log = try XCTUnwrap(files["wal"])
        for (what, left) in [("missing", nil), ("empty", Data()), ("cut off", log.prefix((start + log.count) / 2))] as [(String, Data?)] {
            var damaged = files
            damaged["wal"] = left
            try place(damaged, as: "copy")
            try place([:], as: "recovered")
            let report = try BlazeDBClient.recoverDatabase(at: url("copy", "blazedb"), password: password, to: url("recovered", "blazedb"))
            XCTAssertTrue(report.skippedWriteAheadLog, what)
            XCTAssertEqual(try self.files("copy"), damaged, what)
            let db = try open("recovered")
            let found = try values(db)
            XCTAssertGreaterThanOrEqual(found.count, 20, what)
            XCTAssertLessThan(found.filter { model[$0.key] == $0.value }.count, model.count, "\(what): nothing was missing, so this tests nothing")
            try db.close()
        }
        try place(files, as: "copy")
        try place([:], as: "recovered")
        let whole = try BlazeDBClient.recoverDatabase(at: url("copy", "blazedb"), password: password, to: url("recovered", "blazedb"))
        XCTAssertFalse(whole.skippedWriteAheadLog)
        XCTAssertEqual(whole.recoveredRecords, model.count)
    }

    /// While another client has the database, the answer is that it is in use, whatever state its files are in.
    func testAnOpenDatabaseIsInUseAndNotIncomplete() throws {
        let db = try open()
        _ = try db.insert(record(1))
        try FileManager.default.removeItem(at: url("app", "wal"))
        XCTAssertThrowsError(try BlazeDBClient(name: "app", fileURL: url("app", "blazedb"), password: password)) { error in
            guard case BlazeDBError.concurrentProcessAccessNotSupported = error else { return XCTFail("\(error)") }
        }
        XCTAssertNil(try files()["wal"], "the refused open created a log")
        try db.close()
        XCTAssertEqual(try open().count(), 1)
    }

    /// `BlazeDBManager` opens the same files its own way.
    func testTheManagerRefusesAsWell() throws {
        var (files, _) = try killed()
        files["wal"] = nil
        try place(files, as: "copy")
        let manager = BlazeDBManager.shared
        defer { manager.unmountAllDatabases() }
        XCTAssertThrowsError(try manager.mountDatabase(named: "copy", fileURL: url("copy", "blazedb"), password: password)) { error in
            XCTAssertTrue("\(error)".contains("the write-ahead log is missing"), "\(error)")
        }
        XCTAssertEqual(try self.files("copy"), files)
    }
}
