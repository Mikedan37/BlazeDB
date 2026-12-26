import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import BlazeDBCore

/// What the catalog notes about the write-ahead log, at every place that changes it: a write, a checkpoint, `persist()`,
/// a close, and the copies that BlazeDB makes.
final class WriteAheadLogNoteTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("log-note-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        BlazeAuthoritativeFileOps.beforeStepForTests = nil
        PageStore.mainFileSyncForTests = nil
        WriteAheadLog.emptiedLogSyncsToFail = 0
        WriteAheadLog.syncsToFailForTests = 0
        WriteAheadLog.cutFailsForTests = false
        CatalogLog.beforeSyncForTests = nil
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func url(_ name: String, _ ext: String) -> URL { folder.appendingPathComponent(name).appendingPathExtension(ext) }

    private func open(_ name: String = "app") throws -> BlazeDBClient {
        BlazeDBClient.clearCachedKey()
        return try BlazeDBClient(name: "app", fileURL: url(name, "blazedb"), password: "Log-Note-2026!")
    }

    private func insert(_ numbers: Range<Int>, into db: BlazeDBClient) throws {
        for n in numbers { _ = try db.insert(BlazeDataRecord(["n": .int(n)])) }
    }

    private func numbers(_ db: BlazeDBClient) throws -> [Int] {
        try db.fetchAll().compactMap { $0.storage["n"]?.intValue }.sorted()
    }

    /// Opens, compares, closes, and does it again.
    private func logSize(_ name: String = "app") throws -> Int { try Data(contentsOf: url(name, "wal")).count }

    private func assertHolds(_ expected: Range<Int>, _ name: String = "app", _ what: String = "", line: UInt = #line) {
        for time in 1...2 {
            do {
                let db = try open(name)
                XCTAssertEqual(try numbers(db), Array(expected), "\(what), open \(time)", line: line)
                try db.close()
            } catch { XCTFail("\(what), open \(time): \(error)", line: line) }
        }
    }

    private func note(_ name: String = "app") -> CatalogLog? { CatalogLog.read(from: url(name, "meta")) }

    // MARK: - persist()

    /// Our guides told people to copy the files after `persist()`, so such a copy has to open. 2.8.2 has to open the
    /// files of an app that was killed after it as well.
    func testFilesCopiedAfterPersistAreComplete() throws {
        let db = try open()
        for round in 1...3 {
            try insert((round - 1) * 20..<round * 20, into: db)
            XCTAssertEqual(note()?.isNeeded, true, "round \(round)")
            try db.persist()
            XCTAssertEqual(note()?.isNeeded, false, "round \(round)")
            XCTAssertEqual(try Data(contentsOf: url("app", "wal")).count, 0, "round \(round)")
            for ext in ["blazedb", "meta", "salt"] { try FileManager.default.copyItem(at: url("app", ext), to: url("copy\(round)", ext)) }
            assertHolds(0..<round * 20, "copy\(round)", "round \(round)")
        }
        try db.persist()
        XCTAssertEqual(note()?.isNeeded, false, "nothing was written in between")
        db.collection.store.simulateCrashForTests()
        withExtendedLifetime(db) { assertHolds(0..<60) }
    }

    /// A transaction is undone from copies that need the log of the time, so `persist()` changes nothing about it there.
    func testPersistInATransactionKeepsTheLogNoted() throws {
        let db = try open()
        try insert(0..<5, into: db)
        try db.beginTransaction()
        try insert(5..<8, into: db)
        try db.persist()
        XCTAssertEqual(note()?.isNeeded, true)
        try insert(8..<9, into: db)
        db.collection.store.simulateCrashForTests()
        withExtendedLifetime(db) { assertHolds(0..<5) }
    }

    /// `persist()` saved everything, and one of its last two steps failed: the sync of the note, or emptying the log. The
    /// next write is in the log only, so the catalog has to note it again.
    func testTheWriteAfterAPersistThatDidNotFinishIsNoted() throws {
        for what in ["note", "log"] {
            let db = try open(what)
            try insert(0..<5, into: db)
            if what == "note" {
                CatalogLog.beforeSyncForTests = { throw CocoaError(.fileWriteUnknown) }
            } else {
                WriteAheadLog.cutFailsForTests = true
            }
            try db.persist()
            XCTAssertEqual(note(what)?.isNeeded, false, "\(what): the test did not reach the step")
            if what == "note" { XCTAssertThrowsError(try insert(5..<6, into: db), "the note is still not certain") }
            CatalogLog.beforeSyncForTests = nil
            WriteAheadLog.cutFailsForTests = false
            try insert(5..<8, into: db)
            XCTAssertEqual(note(what), .needed(try XCTUnwrap(db.collection.store.wal?.id)), what)
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                for ext in ["blazedb", "meta", "salt"] { try FileManager.default.copyItem(at: url(what, ext), to: url(what + "-copy", ext)) }
                XCTAssertThrowsError(try open(what + "-copy"), "\(what): the log is gone")
                assertHolds(0..<8, what, what)
            }
        }
    }

    /// A tool has a database open whose app was killed, and copies the files before its first write.
    func testFilesCopiedAfterOpeningAKilledDatabaseAreComplete() throws {
        for changes in [20, 100] {  // With records in the log, and right after a checkpoint.
            let name = "app\(changes)", copy = "copy\(changes)", killed = try open(name)
            try insert(0..<changes, into: killed)
            killed.collection.store.simulateCrashForTests()
            try withExtendedLifetime(killed) {
                let db = try open(name)
                XCTAssertEqual(note(name)?.isNeeded, false)
                XCTAssertEqual(try Data(contentsOf: url(name, "wal")).count, 0)
                for ext in ["blazedb", "meta", "salt"] { try FileManager.default.copyItem(at: url(name, ext), to: url(copy, ext)) }
                try insert(changes..<changes + 1, into: db)
                XCTAssertEqual(note(name)?.isNeeded, true)
                try db.close()
                assertHolds(0..<changes, copy)
            }
        }
    }

    /// 2.8.2 refuses a log that has a start, and has to open the files after a close and after `persist()`.
    func testNoStartOfTheLogIsLeft() throws {
        let db = try open()
        try insert(0..<10, into: db)
        let _: Int = try db.vacuum()
        XCTAssertEqual(try logSize("app"), 0, "after vacuum()")
        try insert(10..<12, into: db)
        try db.persist()
        XCTAssertEqual(try logSize("app"), 0, "after persist()")
        try insert(12..<13, into: db)
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            _ = try BlazeDBClient.recoverDatabase(at: url("app", "blazedb"), password: "Log-Note-2026!", to: url("saved", "blazedb"))
            for name in ["app", "saved"] {
                assertHolds(0..<13, name)
                XCTAssertEqual(try logSize(name), 0, name)
            }
        }
    }

    /// Killed between the note and the cut in the last step of an open. The next open does the rest.
    func testTheStartOfALogThatIsNotNeededGoesAway() throws {
        let killed = try open()
        try insert(0..<5, into: killed)
        killed.collection.store.simulateCrashForTests()
        try withExtendedLifetime(killed) {
            WriteAheadLog.cutFailsForTests = true
            let second = try open()
            WriteAheadLog.cutFailsForTests = false
            second.collection.store.simulateCrashForTests()
            try withExtendedLifetime(second) {
                XCTAssertEqual(note()?.isNeeded, false)
                XCTAssertEqual(try logSize(), WriteAheadLog.startSize, "the test did not reach the step")
                let reading = try open()
                XCTAssertEqual(try numbers(reading), Array(0..<5))
                try reading.close()
                XCTAssertEqual(try logSize(), 0)
            }
        }
    }

    /// The sync of the note failed once, and the next `persist()` made it certain. After that a phone that locks can write
    /// again, only without a note.
    func testAPersistSettlesAnUncertainNote() throws {
        let db = try open()
        try insert(0..<3, into: db)
        CatalogLog.beforeSyncForTests = { throw CocoaError(.fileWriteUnknown) }
        try db.persist()
        CatalogLog.beforeSyncForTests = nil
        XCTAssertEqual(try logSize(), WriteAheadLog.startSize, "the log keeps its start while the note is not certain")
        try db.persist()
        XCTAssertEqual(note()?.isNeeded, false)
        XCTAssertEqual(try logSize(), 0)
        setenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE", "1", 1)
        XCTAssertNoThrow(try insert(3..<5, into: db))
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        db.collection.store.simulateCrashForTests()
        withExtendedLifetime(db) { assertHolds(0..<5) }
    }

    /// `PageStore` and `DynamicCollection` are public, and the catalog can have any name there. The store does not find it
    /// then, so it must not take the log for one without a catalog.
    func testACatalogWithAnotherName() throws {
        let key = SymmetricKey(size: .bits256)
        for (meta, records) in [("app.meta", true), ("catalog.meta", true), ("app.layout", true), ("app.meta", false), ("catalog.meta", false)] {
            let what = "\(meta), records in the log \(records)", place = folder.appendingPathComponent("\(meta)-\(records)")
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            func open() throws -> DynamicCollection {
                try DynamicCollection(
                    store: PageStore(fileURL: place.appendingPathComponent("app.blazedb"), key: key),
                    metaURL: place.appendingPathComponent(meta), project: "test", encryptionKey: key
                )
            }
            let killed = try open()
            for n in 0..<5 { _ = try killed.insert(BlazeDataRecord(["n": .int(n)])) }
            if !records { try killed.persist(keepingLog: true) }
            killed.store.simulateCrashForTests()
            withExtendedLifetime(killed) {
                for time in 1...3 {
                    do {
                        let again = try open()
                        XCTAssertEqual(try again.fetchAll().count, 5, "\(what), open \(time)")
                        try again.close()
                    } catch { XCTFail("\(what), open \(time): \(error)") }
                }
            }
        }
    }

    /// The log of the database had only its start. The recovered one must not get it.
    func testARecoveryOfADatabaseWhoseLogHasOnlyAStart() throws {
        let db = try open()
        try insert(0..<5, into: db)
        try db.collection.persist(keepingLog: true)
        XCTAssertEqual(try logSize(), WriteAheadLog.startSize)
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            _ = try BlazeDBClient.recoverDatabase(at: url("app", "blazedb"), password: "Log-Note-2026!", to: url("saved", "blazedb"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url("saved", "wal").path))
            assertHolds(0..<5, "saved")
        }
    }

    /// The data file is a link, and what it leads to is gone.
    func testAMissingDataFileBehindALinkIsRefused() throws {
        for records in [0, 3] {
            let name = "link\(records)", real = folder.appendingPathComponent("real\(records)")
            let first = try open(name)
            try insert(0..<20, into: first)
            try first.close()
            try FileManager.default.moveItem(at: url(name, "blazedb"), to: real)
            try FileManager.default.createSymbolicLink(at: url(name, "blazedb"), withDestinationURL: real)
            let db = try open(name)
            try insert(20..<20 + records, into: db)
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                try FileManager.default.removeItem(at: real)
                XCTAssertThrowsError(try open(name), name) { XCTAssertTrue("\($0)".contains("the data file is missing"), "\($0)") }
            }
        }
    }

    /// A rollback to a savepoint goes on with the id of the log it removed, but only until the transaction ends. A later log
    /// with that id would be taken for the one of an older copy, or for the undone one.
    func testALaterLogOfTheSessionHasAnIdOfItsOwn() throws {
        for (rollsBack, writesAfter, persists) in [(false, true, true), (true, true, true), (true, false, true), (true, false, false)] {
            let what = "rollback \(rollsBack), writes after it \(writesAfter), persist \(persists)"
            let name = "app-\(rollsBack)-\(writesAfter)-\(persists)", copy = "copy-" + name, db = try open(name)
            try insert(0..<5, into: db)
            try db.beginTransaction()
            try insert(5..<6, into: db)
            try db.savepoint("half")
            if rollsBack { try db.rollbackToSavepoint("half") }
            if writesAfter { try insert(6..<7, into: db) }
            try db.commitTransaction()
            if persists { try db.persist() }
            for ext in ["blazedb", "meta", "salt"] { try FileManager.default.copyItem(at: url(name, ext), to: url(copy, ext)) }
            try insert(7..<20, into: db)
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                try FileManager.default.copyItem(at: url(name, "wal"), to: url(copy, "wal"))
                XCTAssertThrowsError(try open(copy), what) { XCTAssertTrue("\($0)".contains("belongs to other files"), "\(what): \($0)") }
                let again = try open(name)
                XCTAssertEqual(try numbers(again), Array(0..<6) + (writesAfter ? [6] : []) + Array(7..<20), what)
                try again.close()
            }
        }
    }

    /// Threads write, save and copy at the same time. Then the process is killed.
    func testPersistNextToEverythingElse() throws {
        let db = try open(), lock = NSLock(), group = DispatchGroup(), folder = folder!
        nonisolated(unsafe) var confirmed: [Int] = [], problems: [String] = [], copies: [(String, [Int])] = []
        func run(_ times: Int, _ what: String, _ work: @escaping @Sendable (Int) throws -> Void) {
            DispatchQueue.global().async(group: group) {
                for n in 0..<times { do { try work(n) } catch { lock.withLock { problems.append("\(what): \(error)") } } }
            }
        }
        for thread in 0..<2 {
            run(60, "insert") { n in
                _ = try db.insert(BlazeDataRecord(["n": .int(thread * 1_000 + n)]))
                lock.withLock { confirmed.append(thread * 1_000 + n) }
            }
        }
        run(60, "persist") { _ in try db.persist() }
        run(60, "save") { _ in try db.clearReuseablePages() }
        run(8, "backup") { n in
            let before = lock.withLock { confirmed }
            let _: BackupStats = try db.backup(to: folder.appendingPathComponent("backup\(n).blazedb"))
            lock.withLock { copies.append(("backup\(n)", before)) }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 90), .success, "hangs")
        XCTAssertEqual(problems, [])
        XCTAssertEqual(confirmed.count, 120)
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            let again = try open()
            XCTAssertEqual(try numbers(again), confirmed.sorted())
            try again.close()
            XCTAssertEqual(copies.count, 8)
            for (name, before) in copies {
                let copy = try open(name)
                XCTAssertTrue(Set(before).isSubset(of: Set(try numbers(copy))), name)
                try copy.close()
            }
        }
    }

    /// Another thread can write a page for an open MVCC transaction after the checkpoint of `persist()`, and before its last
    /// step. The page waits in the log for its commit.
    func testPersistKeepsPagesThatWaitForTheirCommit() throws {
        let db = try open()
        try insert(0..<5, into: db)
        let store = db.collection.store, waiting = Data("waiting".utf8)
        try db.collection.persist(keepingLog: true)
        try store.writePageUnsynchronized(index: 900, plaintext: waiting)
        store.finishWAL(catalog: url("app", "meta"))
        XCTAssertEqual(note()?.isNeeded, true)
        XCTAssertEqual(try store.readPage(index: 900), waiting)
        try store.synchronize()  // Their commit.
        store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            let again = try open()
            XCTAssertEqual(try again.collection.store.readPage(index: 900), waiting)
            XCTAssertEqual(try numbers(again), Array(0..<5))
            try again.close()
        }
    }

    /// The catalog needs the log all through a transaction. The copy in a backup must not say so.
    func testABackupInATransactionNeedsNoLog() throws {
        let db = try open()
        try insert(0..<5, into: db)
        try db.beginTransaction()
        try insert(5..<8, into: db)
        _ = try db.backup(to: url("backup", "blazedb"))
        XCTAssertEqual(note()?.isNeeded, true)
        XCTAssertEqual(note("backup")?.isNeeded, false)
        assertHolds(0..<8, "backup")
        try db.rollbackTransaction()
        XCTAssertEqual(try numbers(db), Array(0..<5))
        try db.close()
    }

    /// The catalog cannot be changed, so the log goes on without a start. It must not stay in the file either.
    func testALogThatIsNotNotedHasNoStart() throws {
        let first = try open()
        try insert(0..<3, into: first)
        try first.close()
        let db = try open()
        setenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE", "1", 1)
        try insert(3..<4, into: db)
        unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
        let log = try Data(contentsOf: url("app", "wal"))
        XCTAssertEqual(WriteAheadLog.firstRecord(in: log), 0)
        XCTAssertEqual(log.count, 16 + 4_096 + WriteAheadLog.commitRecordSize, "one record and nothing else")
        db.collection.store.simulateCrashForTests()
        withExtendedLifetime(db) { assertHolds(0..<4) }
    }

    // MARK: - The order of the steps

    /// Killed between the cut of the log and its sync. The mark has to be back before the cut.
    func testKilledRightAfterTheLogIsCut() throws {
        let db = try open()
        try insert(0..<12, into: db)
        WriteAheadLog.emptiedLogSyncsToFail = 1
        try db.collection.persist(keepingLog: true)
        XCTAssertEqual(WriteAheadLog.emptiedLogSyncsToFail, 0, "the test did not reach the sync")
        db.collection.store.simulateCrashForTests()
        withExtendedLifetime(db) { assertHolds(0..<12) }
    }

    func testCloseKeepsTheNoteWhenASyncFails() throws {
        for what in ["folder", "data file"] {
            let db = try open(what)
            try insert(0..<3, into: db)
            if what == "folder" {
                BlazeAuthoritativeFileOps.beforeStepForTests = { step, _ in if step == .syncFolder { throw CocoaError(.fileWriteUnknown) } }
            } else {
                PageStore.mainFileSyncForTests = { _ in throw CocoaError(.fileWriteUnknown) }
            }
            try? db.close()
            BlazeAuthoritativeFileOps.beforeStepForTests = nil
            PageStore.mainFileSyncForTests = nil
            XCTAssertEqual(note(what)?.isNeeded, true, what)
            assertHolds(0..<3, what, what)
        }
    }

    /// A write whose sync fails is cut off again. The mark must not have counted it.
    func testKilledAfterAWriteThatFailed() throws {
        let db = try open()
        try insert(0..<5, into: db)
        WriteAheadLog.syncsToFailForTests = 1
        XCTAssertThrowsError(try insert(5..<6, into: db))
        XCTAssertEqual(WriteAheadLog.syncsToFailForTests, 0)
        db.collection.store.simulateCrashForTests()
        withExtendedLifetime(db) { assertHolds(0..<5) }
    }

    /// Every step of the first write of a session fails once. What was confirmed is there after a kill.
    func testEachFolderStepOfTheFirstWriteCanFail() throws {
        for failing in 0..<6 {
            let name = "step\(failing)"
            let first = try open(name)
            try insert(0..<5, into: first)
            try first.close()
            let db = try open(name)
            nonisolated(unsafe) var steps = 0
            BlazeAuthoritativeFileOps.beforeStepForTests = { _, _ in
                steps += 1
                if steps - 1 == failing { throw CocoaError(.fileWriteUnknown) }
            }
            var confirmed = Array(0..<5)
            for n in 5..<10 where (try? insert(n..<n + 1, into: db)) != nil { confirmed.append(n) }
            BlazeAuthoritativeFileOps.beforeStepForTests = nil
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                let again = try open(name)
                XCTAssertEqual(try numbers(again), confirmed, name)
                try again.close()
            }
        }
    }

    /// A phone locks after the note was written and in front of its sync. Nobody can read the catalog then, and the note
    /// can be there. The start of the log has to stay, or the next open misses the log that the note names.
    func testThePhoneLocksBetweenTheNoteAndItsSync() throws {
        let first = try open()
        try insert(0..<5, into: first)
        try first.close()
        let db = try open(), meta = url("app", "meta")
        CatalogLog.beforeSyncForTests = {
            CatalogLog.beforeSyncForTests = nil
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: meta.path)
            throw CocoaError(.fileWriteNoPermission)
        }
        for n in 5..<8 { XCTAssertThrowsError(try insert(n..<n + 1, into: db), "locked, insert \(n)") }
        // Killed while locked, and opened after unlocking.
        let killed = try ["blazedb", "wal", "salt"].map { ($0, try Data(contentsOf: url("app", $0))) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: meta.path)
        for (ext, data) in killed { try data.write(to: url("killed", ext)) }
        try FileManager.default.copyItem(at: meta, to: url("killed", "meta"))
        XCTAssertEqual(note("killed")?.isNeeded, true)
        assertHolds(0..<5, "killed", "killed while locked")
        // Unlocked, the session goes on.
        try insert(5..<9, into: db)
        XCTAssertEqual(note(), .needed(try XCTUnwrap(db.collection.store.wal?.id)))
        db.collection.store.simulateCrashForTests()
        withExtendedLifetime(db) { assertHolds(0..<9) }
    }

    func testADamagedDigitInTheNoteIsNoticed() throws {
        let db = try open()
        try insert(0..<5, into: db)
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            var catalog = try Data(contentsOf: url("app", "meta"))
            catalog[10] = catalog[10] == UInt8(ascii: "7") ? UInt8(ascii: "8") : UInt8(ascii: "7")
            try catalog.write(to: url("app", "meta"))
            XCTAssertNil(note())
            assertHolds(0..<5)
        }
    }

    /// Many threads write first at the same time, others read. The catalog of an older version is saved again in the
    /// middle of that, to make room for the note.
    func testTheFirstWriteOfManyThreadsMakesRoom() throws {
        for mvcc in [false, true] {
            let name = "mvcc-\(mvcc)", meta = url(name, "meta")
            let first = try open(name)
            try insert(0..<50, into: first)
            try first.close()
            let catalog = try Data(contentsOf: meta), end = try XCTUnwrap(catalog.range(of: Data(#"",""#.utf8))).lowerBound + 2
            try (Data("{".utf8) + catalog[end...]).write(to: meta)
            let db = try open(name)
            if mvcc { db.setMVCCEnabled(true) }
            let group = DispatchGroup()
            for thread in 0..<6 {
                DispatchQueue.global().async(group: group) {
                    for n in 0..<30 {
                        if thread % 2 == 0 {
                            _ = try? db.insert(BlazeDataRecord(["n": .int(1_000 * (thread + 1) + n)]))
                        } else {
                            _ = try? db.fetchAll()
                            _ = try? db.stats()
                        }
                    }
                }
            }
            XCTAssertEqual(group.wait(timeout: .now() + 60), .success, "hangs")
            XCTAssertEqual(try db.count(), 50 + 90)
            XCTAssertEqual(note(name)?.isNeeded, true)
            try db.close()
        }
    }

    /// The first transaction gives the log its id without the queue of the collection. Another thread can be saving the
    /// catalog on that queue: it has read the old note, and replaces the file a moment later.
    func testTheNoteSurvivesASaveOnAnotherThread() throws {
        let first = try open()
        try insert(0..<5, into: first)
        try first.close()
        let db = try open()
        try db.persist()
        let temporary = folder.appendingPathComponent(".app.meta.tmp")
        try Data().write(to: temporary)
        let hasReadNote = DispatchSemaphore(value: 0), logHasID = DispatchSemaphore(value: 0), saved = expectation(description: "saved")
        BlazeAuthoritativeFileOps.beforeStepForTests = { step, file in
            guard step == .remove, file.lastPathComponent == temporary.lastPathComponent else { return }
            BlazeAuthoritativeFileOps.beforeStepForTests = nil
            hasReadNote.signal()
            _ = logHasID.wait(timeout: .now() + 0.5)
        }
        DispatchQueue.global().async {
            try? Self.saveCatalog(of: db)
            saved.fulfill()
        }
        hasReadNote.wait()
        try db.createDurableTransactionBackups()  // What `beginTransaction` does after its snapshot.
        logHasID.signal()
        wait(for: [saved], timeout: 10)
        XCTAssertEqual(note(), .needed(try XCTUnwrap(db.collection.store.wal?.id)))
        try insert(5..<15, into: db)
        db.collection.store.simulateCrashForTests()
        withExtendedLifetime(db) { assertHolds(0..<15) }
    }

    /// Below the client, whose lock would keep a save away from `beginTransaction`.
    private static func saveCatalog(of db: BlazeDBClient) throws {
        try db.collection.exclusively { try db.collection.saveLayout() }
    }

    /// The same without any help, and with every way to change the note.
    func testTheNoteSurvivesManySavesOnOtherThreads() throws {
        let db = try open()
        try insert(0..<5, into: db)
        let group = DispatchGroup(), lock = NSLock()
        nonisolated(unsafe) var stop = false
        for _ in 0..<2 {
            DispatchQueue.global().async(group: group) { while !lock.withLock({ stop }) { try? Self.saveCatalog(of: db) } }
        }
        defer { lock.withLock { stop = true }; group.wait() }
        for n in 5..<45 {
            try db.persist()
            try db.beginTransaction()
            try insert(n..<n + 1, into: db)
            try db.commitTransaction()
            XCTAssertEqual(note(), .needed(try XCTUnwrap(db.collection.store.wal?.id)), "transaction \(n)")
        }
        lock.withLock { stop = true }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success, "hangs")
        db.collection.store.simulateCrashForTests()
        withExtendedLifetime(db) { assertHolds(0..<45) }
    }

    // MARK: - Copies and other files

    /// A restore uses only the data file and the catalog, so it says what to do with files that need their log.
    func testARestoreFromADatabaseThatWasNotClosedSaysWhatToDo() throws {
        let killed = try open("copy")
        try insert(0..<8, into: killed)
        killed.collection.store.simulateCrashForTests()
        // The same password and salt, or it would be refused for that.
        try FileManager.default.copyItem(at: url("copy", "salt"), to: url("app", "salt"))
        let db = try open()
        try insert(100..<103, into: db)
        XCTAssertThrowsError(try db.restore(from: url("copy", "blazedb"))) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains("was not closed") && text.contains("copy.wal") && text.contains(url("copy", "blazedb").path), text)
        }
        XCTAssertEqual(try numbers(db), Array(100..<103))
        try open("copy").close()
        try db.restore(from: url("copy", "blazedb"))
        XCTAssertEqual(try numbers(db), Array(0..<8))
        try db.close()
        withExtendedLifetime(killed) {}
    }

    /// The backup itself was opened, and that session was killed. The next backup goes to the same path.
    func testABackupOverOneThatWasOpened() throws {
        let db = try open()
        try insert(0..<20, into: db)
        _ = try db.backup(to: url("backup", "blazedb"))
        let look = try open("backup")
        try insert(100..<101, into: look)
        look.collection.store.simulateCrashForTests()
        try withExtendedLifetime(look) {
            try insert(20..<25, into: db)
            _ = try db.backup(to: url("backup", "blazedb"))
            assertHolds(0..<25, "backup")
        }
        try db.close()
    }

    /// A migration that fails leaves the copy it made before.
    func testTheCopyOfAFailedMigrationNeedsNoLog() throws {
        let db = try open()
        try insert(0..<10, into: db)
        try db.collection.updateMeta(["mine": .int(1)])  // Replaces the whole map, also the schema version.
        try db.collection.persist(keepingLog: true)
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            setenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE", "1", 1)
            XCTAssertThrowsError(try open())
            unsetenv("BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE")
            let copies = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("backup_v") && $0.hasSuffix(".blazedb") }
            let copy = String(try XCTUnwrap(copies.first).dropLast(".blazedb".count))
            try FileManager.default.copyItem(at: url("app", "salt"), to: url(copy, "salt"))
            assertHolds(0..<10, copy)
        }
    }

    func testAWriteProtectedCatalogCanBeCopied() throws {
        let first = try open()
        try insert(0..<5, into: first)
        try first.close()
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url("app", "meta").path)
        let db = try open()
        try insert(5..<6, into: db)
        _ = try db.backup(to: url("backup", "blazedb"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url("backup", "meta").path)[.posixPermissions] as? Int, 0o444)
        try db.beginTransaction()
        try insert(6..<7, into: db)
        try db.savepoint("half")
        try db.commitTransaction()
        try db.close()
        assertHolds(0..<7)
        assertHolds(0..<6, "backup")
    }

    /// The data file and the log are gone, and the catalog of the first session is left.
    func testARefusedOpenLeavesNoNewFile() throws {
        let db = try open()
        try insert(0..<5, into: db)
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            for ext in ["blazedb", "wal"] { try FileManager.default.removeItem(at: url("app", ext)) }
            func files() throws -> [String] {
                try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasSuffix(".lock") }.sorted()
            }
            let before = try files()
            XCTAssertThrowsError(try open())
            XCTAssertEqual(try files(), before)
        }
    }

    /// Only the data file is gone. The log has the latest records, but not those that the catalog lists.
    func testAMissingDataFileIsRefusedAlsoWithRecordsInTheLog() throws {
        let first = try open()
        try insert(0..<20, into: first)
        try first.close()
        let db = try open()
        try insert(20..<23, into: db)
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            try FileManager.default.removeItem(at: url("app", "blazedb"))
            for _ in 0..<2 {
                XCTAssertThrowsError(try open()) { XCTAssertTrue("\($0)".contains("the data file is missing"), "\($0)") }
                XCTAssertFalse(FileManager.default.fileExists(atPath: url("app", "blazedb").path))
            }
        }
    }

    /// The database is opened over links, and its files are in another folder.
    func testOverLinks() throws {
        let other = folder.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let first = try open()
        try insert(0..<5, into: first)
        try first.close()
        for ext in ["blazedb", "meta", "wal"] {
            let real = other.appendingPathComponent("app.\(ext)")
            try FileManager.default.moveItem(at: url("app", ext), to: real)
            try FileManager.default.createSymbolicLink(at: url("app", ext), withDestinationURL: real)
        }
        let db = try open()
        try insert(5..<6, into: db)
        db.collection.store.simulateCrashForTests()
        withExtendedLifetime(db) { assertHolds(0..<6) }
    }

    /// A recovery tries several keys. Opening the copied log with a wrong one empties it, also when it was cut off.
    func testARecoveryReportsACutLogWhateverKeyIsRight() throws {
        for (name, iterations) in [("first", KeyManager.pbkdf2Iterations), ("another", KeyManager.crossContextPBKDF2IterationCandidates[1])] {
            KeyManager.setTestPBKDF2IterationsOverride(iterations)
            let first = try open(name)
            try insert(0..<20, into: first)
            try first.close()
            let db = try open(name)
            try insert(20..<30, into: db)
            db.collection.store.simulateCrashForTests()
            KeyManager.setTestPBKDF2IterationsOverride(1_000)
            try withExtendedLifetime(db) {
                let log = try Data(contentsOf: url(name, "wal"))
                try log.prefix((WriteAheadLog.startSize + log.count) / 2).write(to: url(name, "wal"))
                BlazeDBClient.clearCachedKey()
                let report = try BlazeDBClient.recoverDatabase(at: url(name, "blazedb"), password: "Log-Note-2026!", to: url(name + "-saved", "blazedb"))
                XCTAssertTrue(report.skippedWriteAheadLog, name)
            }
        }
    }

    /// `close()` drops the password. Whoever keeps the closed store must not have it either.
    func testAClosedLogKeepsNothingOfTheCatalog() throws {
        let db = try open()
        try insert(0..<1, into: db)
        let log = try XCTUnwrap(db.collection.store.wal)
        try db.close()
        let catalog = try XCTUnwrap(Mirror(reflecting: log).children.first { $0.label == "catalog" }?.value)
        XCTAssertEqual(Mirror(reflecting: catalog).children.count, 0)
    }

    func testTheFirstRecordIsFoundInBothKindsOfLogs() throws {
        let db = try open()
        try insert(0..<2, into: db)
        let log = try Data(contentsOf: url("app", "wal"))
        XCTAssertEqual(WriteAheadLog.firstRecord(in: log), WriteAheadLog.startSize)
        XCTAssertEqual(WriteAheadLog.firstRecord(in: log.dropFirst(WriteAheadLog.startSize)), 0)
        XCTAssertEqual(WriteAheadLog.firstRecord(in: Data()), 0)
        try db.close()
    }
}
