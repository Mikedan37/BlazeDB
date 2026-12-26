import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// Open refuses a database whose catalog is damaged, missing or unreadable, and changes no file.
/// `recoverDatabase` writes what can be read to a new database.
final class DamagedCatalogTests: XCTestCase {
    private let password = "DamagedCatalog-2026!"
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("app.blazedb") }
    private var meta: URL { dir.appendingPathComponent("app.meta") }
    private var wal: URL { dir.appendingPathComponent("app.wal") }
    private var copy: URL { dir.appendingPathComponent("recovered.blazedb") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("damaged-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        BlazeDBClient.clearCachedKey()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        BlazeDBClient.clearCachedKey()
    }

    private func open(_ url: URL, password: String? = nil) throws -> BlazeDBClient {
        BlazeDBClient.clearCachedKey()
        return try BlazeDBClient(name: "app", fileURL: url, password: password ?? self.password)
    }

    private func files() throws -> [String: Data] {
        try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .reduce(into: [:]) { $0[$1.lastPathComponent] = try Data(contentsOf: $1) }
    }

    /// 40 records, the first 15 deleted, one updated, one of several pages. Returns the survivors.
    @discardableResult
    private func seed() throws -> [UUID: BlazeDataRecord] {
        let db = try open(url)
        var ids: [UUID] = []
        for i in 0..<40 {
            ids.append(try db.insert(BlazeDataRecord(["value": .int(i), "status": .string("s\(i % 3)")])))
        }
        try db.collection.createIndex(on: "status")
        for id in ids.prefix(15) { try db.delete(id: id) }
        try db.update(id: ids[20], with: BlazeDataRecord(["value": .int(2000), "status": .string("s1")]))
        try db.insert(BlazeDataRecord(["value": .int(1), "text": .string(String(repeating: "résumé ", count: 2500))]))
        try db.persist()
        let records = try db.fetchAll().reduce(into: [UUID: BlazeDataRecord]()) { $0[$1.storage["id"]!.uuidValue!] = $1 }
        try db.close()
        XCTAssertEqual(records.count, 26)
        return records
    }

    private func assertRefused(_ check: (BlazeDBError) -> Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try files()
        XCTAssertThrowsError(try open(url), file: file, line: line) { error in
            XCTAssertTrue((error as? BlazeDBError).map(check) ?? false, "unexpected error: \(error)", file: file, line: line)
        }
        XCTAssertEqual(try files(), before, "a refused open changed a file", file: file, line: line)
    }

    private func isCorruptCatalog(_ error: BlazeDBError) -> Bool {
        guard case .corruptedData(let location, _) = error else { return false }
        return location.hasSuffix("app.meta")
    }

    func testMissingCatalogIsRefused() throws {
        try seed()
        try FileManager.default.removeItem(at: meta)
        try assertRefused(isCorruptCatalog)
    }

    func testDamagedCatalogIsRefused() throws {
        try seed()
        let original = try Data(contentsOf: meta)
        for damaged in [Data("garbage".utf8), Data(), Data(original.prefix(original.count / 2))] {
            try damaged.write(to: meta)
            try assertRefused(isCorruptCatalog)
        }
    }

    func testMissingOrEmptyDataFileIsRefused() throws {
        try seed()
        let isMissingData: (BlazeDBError) -> Bool = {
            if case .corruptedData(let location, _) = $0 { return location.hasSuffix("app.blazedb") }
            return false
        }
        try Data().write(to: url)
        try assertRefused(isMissingData)
        try FileManager.default.removeItem(at: url)
        try assertRefused(isMissingData)
    }

    func testRefusalLeavesUnreplayedWALAlone() throws {
        let db = try open(url)
        for i in 0..<5 { try db.insert(BlazeDataRecord(["value": .int(i)])) }
        db.collection.store.simulateCrashForTests()
        XCTAssertGreaterThan(try Data(contentsOf: wal).count, 0, "the test needs a WAL to replay")
        try Data("garbage".utf8).write(to: meta)
        try assertRefused(isCorruptCatalog)
    }

    /// Deleting the two main files is a common way to reset a database.
    func testWALOfADeletedDatabaseIsKeptAsideAndNotReplayed() throws {
        let old = try open(url)
        for i in 0..<5 { try old.insert(BlazeDataRecord(["value": .int(i)])) }
        old.collection.store.simulateCrashForTests()
        let log = try Data(contentsOf: wal)
        XCTAssertGreaterThan(log.count, 0)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.removeItem(at: meta)
        try withExtendedLifetime(old) {
            let db = try open(url)
            XCTAssertEqual(try db.fetchAll().count, 0)
            try db.insert(BlazeDataRecord(["value": .int(1)]))
            try db.close()
            XCTAssertEqual(try files().filter { $0.key.contains(".wal.orphaned-") }.map(\.value), [log])
        }
    }

    /// `.meta` has complete file protection on iOS, so it cannot be read while the device is locked.
    func testCatalogThatCannotBeReadForNowIsLeftAlone() throws {
        let records = try seed()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: meta.path)
        try XCTSkipIf((try? Data(contentsOf: meta)) != nil, "file permissions do not apply to this user")
        XCTAssertThrowsError(try open(url)) { error in
            guard case BlazeDBError.permissionDenied = error else { return XCTFail("unexpected error: \(error)") }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: meta.path)
        let db = try open(url)
        XCTAssertEqual(Set(try db.fetchAll().compactMap { $0.storage["id"]?.uuidValue }), Set(records.keys))
        try db.close()
    }

    func testRecoveryKeepsEveryLiveRecordAndNoDeletedOne() throws {
        let records = try seed()
        try FileManager.default.removeItem(at: meta)
        let before = try files()

        let report = try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy)
        XCTAssertEqual(report.recoveredRecords, records.count)
        XCTAssertEqual(report.unreadablePages, [])
        XCTAssertEqual(report.recordsWithOlderVersions, [])
        XCTAssertFalse(report.skippedWriteAheadLog)
        let after = try files()
        for (name, data) in before { XCTAssertEqual(after[name], data, "recovery changed \(name)") }

        // Deleting the large record must free its own pages only, and new records must not land on live ones.
        var db = try open(copy)
        XCTAssertEqual(try db.fetchAll().count, records.count)
        for (id, record) in records {
            let recovered = try db.fetch(id: id)?.storage
            for field in ["value", "status", "text"] { XCTAssertEqual(recovered?[field], record.storage[field]) }
            #if !BLAZEDB_LINUX_CORE
            // Linux does not store the schema version yet, so every open migrates there.
            XCTAssertEqual(recovered?.keys.sorted(), record.storage.keys.sorted())
            #endif
        }
        let large = try XCTUnwrap(records.first { $0.value.storage["text"] != nil }?.key)
        try db.delete(id: large)
        for i in 0..<60 { try db.insert(BlazeDataRecord(["value": .int(5000 + i)])) }
        try db.close()
        db = try open(copy)
        XCTAssertEqual(try db.fetchAll().count, records.count - 1 + 60)
        for (id, record) in records where id != large {
            XCTAssertEqual(try db.fetch(id: id)?.storage["value"], record.storage["value"])
        }
        try db.close()
    }

    func testRecoveryReportsWhatItCouldNotRead() throws {
        let records = try seed()
        let layoutDB = try open(url)
        let victim = try XCTUnwrap(layoutDB.collection.indexMap.first { $0.value.count > 1 })
        try layoutDB.close()
        var data = try Data(contentsOf: url)
        let lastPage = victim.value.last! * 4096
        data[lastPage + 100] ^= 0xFF
        try data.write(to: url)
        try Data("garbage".utf8).write(to: meta)

        let report = try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy)
        XCTAssertEqual(report.recoveredRecords, records.count - 1)
        XCTAssertEqual(Set(report.unreadablePages), Set(victim.value))
    }

    func testRecoveryIncludesCommittedWritesStillInTheWAL() throws {
        let db = try open(url)
        for i in 0..<5 { try db.insert(BlazeDataRecord(["value": .int(i)])) }
        db.collection.store.simulateCrashForTests()
        try FileManager.default.removeItem(at: meta)
        let report = try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy)
        XCTAssertEqual(report.recoveredRecords, 5)
    }

    func testRecoveryWithWrongPasswordLeavesNothingBehind() throws {
        try seed()
        try FileManager.default.removeItem(at: meta)
        let before = try files()
        XCTAssertThrowsError(try BlazeDBClient.recoverDatabase(at: url, password: "Another-Password-2026!", to: copy))
        XCTAssertEqual(try files(), before)
    }

    func testRecoveryRefusesToOverwriteOrCopyAnOpenDatabase() throws {
        try seed()
        XCTAssertThrowsError(try BlazeDBClient.recoverDatabase(at: url, password: password, to: url))
        let db = try open(url)
        XCTAssertThrowsError(try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        try db.close()
    }

    func testRecoveryKeepsIndexDefinitionsThatStillDecode() throws {
        try seed()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: meta)) as? [String: Any])
        object.removeValue(forKey: "signedPayload")
        try JSONSerialization.data(withJSONObject: object).write(to: meta)
        try assertRefused(isCorruptCatalog)
        let report = try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy)
        XCTAssertEqual(report.restoredIndexes, ["status"])
        let db = try open(copy)
        let expected = try db.fetchAll().filter { $0.storage["status"]?.stringValue == "s1" }.count
        XCTAssertEqual(try db.collection.fetch(byIndexedField: "status", value: "s1").count, expected)
        XCTAssertGreaterThan(expected, 0)
        try db.close()
    }

    // MARK: - Unsigned catalogs (written by 1.0, and left behind by later versions)

    func testUnsignedCatalogThatMatchesTheDataIsAcceptedAndSigned() throws {
        let records = try seed()
        let key = try signingKey()
        try StorageLayout.loadSecure(from: meta, signingKey: key).save(to: meta)
        XCTAssertThrowsError(try StorageLayout.loadSecure(from: meta, signingKey: key), "the test needs an unsigned catalog")
        let db = try open(url)
        XCTAssertEqual(Set(try db.fetchAll().compactMap { $0.storage["id"]?.uuidValue }), Set(records.keys))
        XCTAssertNoThrow(try StorageLayout.loadSecure(from: meta, signingKey: key))
        try db.close()
    }

    func testUnsignedCatalogThatDoesNotMatchTheDataIsRefused() throws {
        try seed()
        let key = try signingKey()
        let good = try StorageLayout.loadSecure(from: meta, signingKey: key)
        var swapped = good
        let ids = good.indexMap.filter { $0.value.count == 1 }.keys.prefix(2).map { $0 }
        swapped.indexMap[ids[0]] = good.indexMap[ids[1]]
        try swapped.save(to: meta)
        try assertRefused(isCorruptCatalog)
        var emptied = good
        emptied.indexMap = [:]
        try emptied.save(to: meta)
        try assertRefused(isCorruptCatalog)
        try good.save(to: meta)
        XCTAssertThrowsError(try open(url, password: "Another-Password-2026!"))
    }

    /// A disk error in the middle of a large record says nothing about the record.
    func testUnsignedCatalogIsNotCalledCorruptWhenAnOverflowPageCannotBeRead() throws {
        try seed()
        let key = try signingKey()
        var layout = try StorageLayout.loadSecure(from: meta, signingKey: key)
        // Only the main page: the check would otherwise try the overflow pages as main pages, and fail there instead.
        layout.indexMap = layout.indexMap.filter { $0.value.count > 1 }.mapValues { [$0[0]] }
        let main = try XCTUnwrap(layout.indexMap.values.first?.first)
        let store = try PageStore(fileURL: url, key: key)
        defer { store.close() }
        XCTAssertNotNil(try store.readPage(index: main), "cached now, so only its overflow pages are still read from the file")

        PageStore._setReadFailureForTests(EIO)
        defer { PageStore._setReadFailureForTests(nil) }
        XCTAssertThrowsError(try layout.checked(against: store, metaURL: meta)) { error in
            XCTAssertTrue(error is PageStore.IOError, "unexpected error: \(error)")
        }
    }

    private func signingKey() throws -> SymmetricKey {
        let db = try open(url)
        defer { try? db.close() }
        return db.collection.encryptionKey
    }

    // MARK: - Crashes that must not lead to a refusal

    func testKillAfterRestoreOrVacuumLeavesAnOpenableDatabase() async throws {
        for step in ["restore", "vacuum"] {
            try FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let records = try seed()
            let db = try open(url)
            if step == "restore" {
                let backup = dir.appendingPathComponent("backup.blazedb")
                _ = try await db.backup(to: backup)
                try await db.restore(from: backup)
            } else {
                let _: VacuumStats = try await db.vacuum()
            }
            let added = try await db.insert(BlazeDataRecord(["value": .int(9)]))
            db.collection.store.simulateCrashForTests()
            try withExtendedLifetime(db) {
                let reopened = try open(url)
                XCTAssertEqual(try reopened.fetchAll().count, records.count + 1, step)
                XCTAssertNotNil(try reopened.fetch(id: added), step)
                try reopened.close()
            }
        }
    }

    /// Every state a crash can leave while VACUUM swaps files, and while that is being undone.
    func testCrashWhileVacuumSwapsFilesKeepsTheDatabase() throws {
        let records = try seed()
        let fm = FileManager.default
        let backup = dir.appendingPathComponent("app.vacuum_backup.blazedb")
        let metaBackup = dir.appendingPathComponent("app.vacuum_backup.meta")
        let intent = dir.appendingPathComponent("app.vacuum_in_progress")
        let states: [(String, () throws -> Void)] = [
            ("data moved, catalog still in place", { try fm.moveItem(at: self.url, to: backup) }),
            ("both moved", { try fm.moveItem(at: self.url, to: backup); try fm.moveItem(at: self.meta, to: metaBackup) }),
            ("new data in place", {
                try fm.moveItem(at: self.url, to: backup); try fm.moveItem(at: self.meta, to: metaBackup)
                try Data(repeating: 7, count: 4096).write(to: self.url)
            }),
            ("undo stopped after the data file", { try fm.moveItem(at: self.meta, to: metaBackup) }),
        ]
        for (name, crash) in states {
            try Data().write(to: intent)
            try crash()
            let db = try open(url)
            XCTAssertEqual(try db.fetchAll().count, records.count, name)
            try db.close()
            XCTAssertFalse(fm.fileExists(atPath: intent.path), name)
        }
    }

    func testCrashWhileRestoringPutsTheOldDatabaseBack() throws {
        let records = try seed()
        let db = try open(url)
        try db.createDurableTransactionBackups()
        try db.writeDurableTransactionState(phase: "open")
        db.collection.store.simulateCrashForTests()
        try withExtendedLifetime(db) {
            // The restore had removed both files and copied only the data file of the backup.
            try FileManager.default.removeItem(at: meta)
            try Data(repeating: 7, count: 4096).write(to: url)
            let reopened = try open(url)
            XCTAssertEqual(try reopened.fetchAll().count, records.count)
            try reopened.close()
        }
    }

    /// The catalog of these backups is signed and good, so only reading the records shows the damage.
    func testABackupWithADamagedDataFileIsNotRestored() async throws {
        func overwrite(_ page: Int, in file: Data) -> Data {
            var file = file
            file.replaceSubrange(page * 4096..<(page + 1) * 4096, with: Data(repeating: 7, count: 4096))
            return file
        }
        let damages: [(String, (Data, _ lastPageOfLargeRecord: Int) -> Data)] = [
            ("cut off", { file, _ in file.prefix(4096) }),
            ("empty", { _, _ in Data() }),
            ("one page overwritten", { file, _ in overwrite(20, in: file) }),
            ("last page of a large record overwritten", { file, last in overwrite(last, in: file) }),
            // What a copy looks like when the file got its size and the content never arrived.
            ("all zeros", { file, _ in Data(count: file.count) }),
            ("second half zeros", { file, _ in file.prefix(file.count / 2) + Data(count: file.count - file.count / 2) }),
        ]
        for (name, damage) in damages {
            for mvcc in [false, true] {
                try await checkThatRestoreRefuses("\(name), MVCC \(mvcc)", mvcc: mvcc) { db, backup in
                    let large = try XCTUnwrap(db.collection.indexMap.values.first { $0.count > 1 }?.last)
                    try damage(try Data(contentsOf: backup), large).write(to: backup)
                }
            }
        }
    }

    /// The signature is right, but the catalog leads to the page of another record.
    func testABackupWhoseCatalogLeadsToAnotherRecordIsNotRestored() async throws {
        try await checkThatRestoreRefuses("wrong page", mvcc: false) { db, backup in
            let catalog = backup.deletingPathExtension().appendingPathExtension("meta")
            var layout = try StorageLayout.loadSecure(from: catalog, signingKey: db.collection.encryptionKey)
            let ids = Array(layout.indexMap.keys.prefix(2))
            layout.indexMap[ids[0]] = layout.indexMap[ids[1]]
            try layout.saveSecure(to: catalog, signingKey: db.collection.encryptionKey)
        }
    }

    private func checkThatRestoreRefuses(
        _ name: String, mvcc: Bool, damage: (BlazeDBClient, _ backup: URL) throws -> Void
    ) async throws {
        try FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let records = try seed()
        var db = try open(url)
        db.setMVCCEnabled(mvcc)
        let folder = dir.appendingPathComponent("backup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let backup = folder.appendingPathComponent("backup.blazedb")
        func backupFiles() throws -> [String: Data] {
            try FileManager.default.contentsOfDirectory(atPath: folder.path).reduce(into: [:]) {
                $0[$1] = try Data(contentsOf: folder.appendingPathComponent($1))
            }
        }
        _ = try await db.backup(to: backup)
        let whole = try backupFiles()
        let accepted = try await db.verifyBackup(at: backup)
        XCTAssertTrue(accepted, name)
        XCTAssertEqual(try backupFiles(), whole, "verifying must not change the backup")

        try await db.insert(BlazeDataRecord(["value": .int(9)]))
        let before = try await db.fetchAll().count
        XCTAssertEqual(before, records.count + 1, name)
        try damage(db, backup)
        let damaged = try backupFiles()
        XCTAssertNotEqual(damaged, whole, name)

        let valid = try await db.verifyBackup(at: backup)
        XCTAssertFalse(valid, name)
        do {
            try await db.restore(from: backup)
            XCTFail("restored a damaged backup: \(name)")
        } catch BlazeDBError.corruptedData {
        } catch { XCTFail("\(name): \(error)") }
        XCTAssertEqual(try backupFiles(), damaged, "\(name): a refused restore must not change the backup")

        let kept = try await db.fetchAll().count
        XCTAssertEqual(kept, before, name)
        try await db.insert(BlazeDataRecord(["value": .int(10)]))
        try await db.close()
        db = try open(url)
        let stored = try await db.fetchAll().count
        XCTAssertEqual(stored, before + 1, name)
        try await db.close()
    }

    /// Older versions could save stale index entries and list a page in use as free. The records are good, so
    /// restore takes them and corrects the rest.
    func testRestoreCorrectsACatalogThatDoesNotMatchItsRecords() async throws {
        try await checkThatRestoreCorrectsTheCatalog(mvcc: false)
        try FileManager.default.removeItem(at: dir)
        try setUpWithError()
        try await checkThatRestoreCorrectsTheCatalog(mvcc: true)
    }

    private func checkThatRestoreCorrectsTheCatalog(mvcc: Bool) async throws {
        let records = try seed()
        var db = try open(url)
        db.setMVCCEnabled(mvcc)
        let backup = dir.appendingPathComponent("backup.blazedb")
        _ = try await db.backup(to: backup)
        let catalog = dir.appendingPathComponent("backup.meta")
        let key = db.collection.encryptionKey
        var layout = try StorageLayout.loadSecure(from: catalog, signingKey: key)
        let used = Set(layout.indexMap.values.joined())
        // Every page in use, and one free page three times.
        layout.deletedPages = Array(used) + layout.deletedPages + [500, 500, 500]
        layout.nextPageIndex = 0
        let status = try XCTUnwrap(layout.secondaryIndexes["status"])
        let first = try XCTUnwrap(status.first)
        layout.secondaryIndexes["status"] = [first.key: first.value + [UUID()]]
        try layout.saveSecure(to: catalog, signingKey: key)

        let valid = try await db.verifyBackup(at: backup)
        XCTAssertTrue(valid)
        try await db.restore(from: backup)
        for round in ["after the restore", "after a reopen"] {
            for i in 0..<30 { try await db.insert(BlazeDataRecord(["value": .int(500 + i)])) }
            for (id, record) in records {
                let stored = try await db.fetch(id: id)
                XCTAssertEqual(stored?.storage["value"], record.storage["value"], round)
            }
            for s in 0..<3 {
                let expected = Set(records.filter { $0.value.storage["status"] == .string("s\(s)") }.keys)
                XCTAssertFalse(expected.isEmpty)
                let found = try db.collection.fetch(byIndexedField: "status", value: "s\(s)")
                XCTAssertEqual(Set(found.compactMap { $0.storage["id"]?.uuidValue }), expected, round)
            }
            try await db.close()
            db = try open(url)
            db.setMVCCEnabled(mvcc)
        }
        try await db.close()
    }

    /// After a reopen the catalog lists the fields of an index in alphabetical order. Its entries still use the order in
    /// which it was created, so none of them is stale.
    func testRestoreKeepsAnIndexWhoseFieldsAreNotInAlphabeticalOrder() async throws {
        var db = try open(url)
        for i in 0..<30 {
            try await db.insert(BlazeDataRecord(["status": .string("s\(i % 3)"), "priority": .int(i % 2)]))
        }
        try db.collection.createIndex(on: ["status", "priority"])
        try await db.close()
        db = try open(url)
        func found() throws -> Int { try db.collection.fetch(byIndexedFields: ["status", "priority"], values: ["s1", 1]).count }
        XCTAssertEqual(try found(), 5)
        let backup = dir.appendingPathComponent("backup.blazedb")
        _ = try await db.backup(to: backup)
        try await db.restore(from: backup)
        XCTAssertEqual(try found(), 5)
        XCTAssertEqual(Array(db.collection.secondaryIndexes.keys), ["status+priority"])
        try await db.close()
    }

    /// The name of this index does not say where one field ends and the next begins.
    func testRestoreKeepsAnIndexOnAFieldWithAPlus() async throws {
        var db = try open(url)
        for i in 0..<30 { try await db.insert(BlazeDataRecord(["c": .string("s\(i % 3)"), "a+b": .int(i % 2)])) }
        try db.collection.createIndex(on: ["c", "a+b"])
        try await db.close()
        db = try open(url)
        func found() throws -> Int { try db.collection.fetch(byIndexedFields: ["c", "a+b"], values: ["s1", 1]).count }
        XCTAssertEqual(try found(), 5)
        let backup = dir.appendingPathComponent("backup.blazedb")
        _ = try await db.backup(to: backup)
        try await db.restore(from: backup)
        XCTAssertEqual(try found(), 5)
        try await db.close()
    }

    /// The backup is checked before anything is closed, so whatever the open database had stays.
    func testARefusedRestoreLeavesTheOpenDatabaseAlone() async throws {
        let db = try open(url)
        for i in 0..<20 {
            try await db.insert(BlazeDataRecord(["value": .int(i), "lat": .double(37 + Double(i) * 0.001), "lon": .double(-122), "vec": .vector([Double(i), 1])]))
        }
        try db.collection.createRangeIndex(on: "value")
        let backup = dir.appendingPathComponent("backup.blazedb")
        _ = try await db.backup(to: backup)
        try Data(contentsOf: backup).prefix(4096).write(to: backup)
        #if !BLAZEDB_LINUX_CORE
        try db.enableSpatialIndex(on: "lat", lonField: "lon")
        try db.enableVectorIndex(fieldName: "vec")
        func near() throws -> Int { try db.query().withinRadius(latitude: 37, longitude: -122, radiusMeters: 500).execute().records.count }
        XCTAssertEqual(try near(), 5)
        #endif
        let collection = ObjectIdentifier(db.collection)
        do { try await db.restore(from: backup); XCTFail("restored a damaged backup") } catch BlazeDBError.corruptedData {}
        XCTAssertEqual(ObjectIdentifier(db.collection), collection)
        // This one cannot even be copied.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: backup.path)
        do { try await db.restore(from: backup); XCTFail("restored a backup that cannot be read") } catch {}
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        XCTAssertEqual(ObjectIdentifier(db.collection), collection)
        XCTAssertTrue(db.collection.hasRangeIndex(for: "value"))
        #if !BLAZEDB_LINUX_CORE
        XCTAssertEqual(try near(), 5)
        XCTAssertNotNil(db.collection.vectorIndex)
        #endif
        try await db.close()
    }

    /// The old files are gone already when this backup cannot be copied completely, so they have to be put back.
    func testARestoreThatFailsHalfWayPutsTheDatabaseBack() throws {
        for mvcc in [false, true] {
            let records = try seed()
            let db = try open(url)
            db.setMVCCEnabled(mvcc)
            let backup = dir.appendingPathComponent("backup.blazedb")
            _ = try db.backup(to: backup)
            // Copied last, and a folder cannot be opened as a file.
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("backup.indexes"), withIntermediateDirectories: true)
            let restore: (URL) throws -> Void = db.restore
            for round in 1...2 {
                try db.insert(BlazeDataRecord(["value": .int(round)]))
                XCTAssertThrowsError(try restore(backup))
                XCTAssertEqual(try db.fetchAll().count, records.count + round)
            }
            try db.close()
            let reopened = try open(url)
            XCTAssertEqual(try reopened.fetchAll().count, records.count + 2)
            for (id, record) in records { XCTAssertEqual(try reopened.fetch(id: id)?.storage["value"], record.storage["value"]) }
            try reopened.close()
            try FileManager.default.removeItem(at: dir)
            try setUpWithError()
        }
    }

    /// Someone picks the open database itself, or a link to it.
    func testTheOpenDatabaseIsNotRestoredFromItself() throws {
        let records = try seed()
        let db = try open(url)
        let link = dir.appendingPathComponent("latest.blazedb")
        for ext in ["blazedb", "meta"] {
            try FileManager.default.createSymbolicLink(
                at: dir.appendingPathComponent("latest.\(ext)"), withDestinationURL: dir.appendingPathComponent("app.\(ext)"))
        }
        let restore: (URL) throws -> Void = db.restore
        for source in [url, link] {
            XCTAssertThrowsError(try restore(source)) {
                guard case BlazeDBError.invalidInput = $0 else { return XCTFail("\($0)") }
            }
            XCTAssertEqual(try db.fetchAll().count, records.count)
        }
        try db.close()
        let reopened = try open(url)
        XCTAssertEqual(try reopened.fetchAll().count, records.count)
        try reopened.close()
    }

    /// Each of these calls replaces the file at the path it is given.
    func testNothingIsWrittenOverTheFilesOfTheOpenDatabase() async throws {
        let records = try seed()
        let db = try open(url)
        let backup: (URL) throws -> Void = { let _: BackupStats = try db.backup(to: $0) }
        let export: (URL) throws -> Void = { try db.export(to: $0) }
        func assertRefused(_ call: () async throws -> Void, _ what: String) async {
            do { try await call(); XCTFail("\(what) worked") } catch {
                guard case BlazeDBError.invalidInput = error else { return XCTFail("\(what): \(error)") }
            }
        }
        // The last one would be right for the data file, and its catalog would replace the one that is open.
        let other = dir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: other.appendingPathComponent("notes.txt"))
        for folder in [dir!, other] { await assertRefused({ try backup(folder) }, "backup(to:) with a folder") }
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("notes.txt")), Data("keep".utf8))
        for name in ["app.blazedb", "app.meta", "app.salt", "app.wal", "app.bak"] {
            await assertRefused({ try backup(self.dir.appendingPathComponent(name)) }, "backup(to: \(name))")
        }
        let link = dir.appendingPathComponent("link.blazedb")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        for target in [url, dir.appendingPathComponent("app.meta"), link] {
            await assertRefused({ try export(target) }, "export(to: \(target.lastPathComponent))")
            await assertRefused({ _ = try await db.incrementalBackup(to: target, since: .distantPast) }, "incrementalBackup(to: \(target.lastPathComponent))")
        }
        // A backup can still replace an older one.
        for _ in 0..<2 { try backup(dir.appendingPathComponent("backup.blazedb")) }
        try await db.close()
        let reopened = try open(url)
        XCTAssertEqual(try sync { try reopened.fetchAll().count }, records.count)
        try await reopened.close()
    }

    private func sync<T>(_ body: () throws -> T) rethrows -> T { try body() }

    /// The data file is a link. A copy of the link would change with the database, as a backup and as the way back out
    /// of a transaction.
    func testBackupsOfADatabaseThatIsOpenedOverALink() throws {
        for way in ["killed in a transaction", "rolled back to a savepoint", "restored"] {
            try FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let records = try seed()
            let folder = dir.appendingPathComponent("here"), backup = dir.appendingPathComponent("backup.blazedb")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let link = folder.appendingPathComponent("app.blazedb")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
            for ext in ["meta", "salt"] {
                try FileManager.default.copyItem(at: dir.appendingPathComponent("app.\(ext)"), to: folder.appendingPathComponent("app.\(ext)"))
            }

            var db = try open(link)
            let _: BackupStats = try db.backup(to: backup)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: backup.path)[.type] as? FileAttributeType, .typeRegular)
            if way != "restored" { try db.beginTransaction() }
            if way == "rolled back to a savepoint" { try db.savepoint("s") }
            _ = try db.deleteMany(where: { _ in true })
            _ = try db.insert(BlazeDataRecord(["value": .int(1)]))
            try db.persist()
            switch way {
            case "killed in a transaction":
                let dead = db
                dead.collection.store.simulateCrashForTests()
                db = try open(link)
            case "rolled back to a savepoint":
                try db.rollbackToSavepoint("s")
                try db.commitTransaction()
            default:
                let restore: (URL) throws -> Void = db.restore
                try restore(backup)
                let mode = try FileManager.default.attributesOfItem(atPath: link.path)[.posixPermissions] as? NSNumber
                XCTAssertEqual(mode?.intValue, 0o600, "the mode of the file, not of the link")
            }
            XCTAssertEqual(Set(try db.fetchAll().compactMap { $0.storage["id"]?.uuidValue }), Set(records.keys), way)
            try db.close()
        }
    }

    /// Recovery only reads the damaged database, also over a link, and what it writes stands on its own.
    func testRecoveryOverALinkLeavesTheOriginalAlone() throws {
        let records = try seed()
        let db = try open(url)
        let new = try db.insert(BlazeDataRecord(["value": .int(77)]))
        db.collection.store.simulateCrashForTests()     // the last insert is only in the log
        let folder = dir.appendingPathComponent("links")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for ext in ["blazedb", "meta", "wal", "salt"] {
            try FileManager.default.createSymbolicLink(
                atPath: folder.appendingPathComponent("app.\(ext)").path, withDestinationPath: "../app.\(ext)")
        }
        let before = try ["blazedb", "meta", "wal", "salt"].map { try Data(contentsOf: dir.appendingPathComponent("app.\($0)")) }

        let saved = dir.appendingPathComponent("saved.blazedb")
        XCTAssertNoThrow(try BlazeDBClient.recoverDatabase(at: folder.appendingPathComponent("app.blazedb"), password: password, to: saved))
        let recovered = try open(saved)
        XCTAssertEqual(Set(try recovered.fetchAll().compactMap { $0.storage["id"]?.uuidValue }), Set(records.keys).union([new]))
        _ = try recovered.deleteMany(where: { _ in true })
        try recovered.close()
        let after = try ["blazedb", "meta", "wal", "salt"].map { try Data(contentsOf: dir.appendingPathComponent("app.\($0)")) }
        XCTAssertEqual(after, before, "the source was changed")
        withExtendedLifetime(db) {}
    }

    /// Someone moved the file behind the link away while the database is open.
    func testABackupOfALinkThatLeadsNowhereIsNotReportedAsDone() throws {
        try seed()
        let link = dir.appendingPathComponent("link.blazedb"), moved = dir.appendingPathComponent("moved.blazedb")
        for ext in ["blazedb", "meta", "salt"] {
            try FileManager.default.createSymbolicLink(
                at: dir.appendingPathComponent("link.\(ext)"), withDestinationURL: dir.appendingPathComponent("app.\(ext)"))
        }
        let db = try open(link)
        try FileManager.default.moveItem(at: url, to: moved)
        let backup: (URL) throws -> Void = { let _: BackupStats = try db.backup(to: $0) }
        XCTAssertThrowsError(try backup(dir.appendingPathComponent("backup.blazedb")))
        XCTAssertThrowsError(try db.beginTransaction())
        try FileManager.default.moveItem(at: moved, to: url)
        try db.close()
    }

    /// If another account opens the database through its group, it still can after a restore.
    func testRestoreKeepsThePermissionsOfTheDatabase() throws {
        try seed()
        let db = try open(url)
        let backup = dir.appendingPathComponent("backup.blazedb"), catalog = dir.appendingPathComponent("app.meta")
        _ = try db.backup(to: backup) as BackupStats
        for file in [url, catalog] { try FileManager.default.setAttributes([.posixPermissions: 0o660], ofItemAtPath: file.path) }
        let restore: (URL) throws -> Void = db.restore
        try restore(backup)
        for file in [url, catalog] {
            XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o660, file.lastPathComponent)
        }
        try db.close()
    }

    #if canImport(Darwin)
    /// A container with a read-only root, for example. The backup is checked after it is in place then.
    func testRestoreWorksWithoutATemporaryFolder() throws {
        let records = try seed()
        let db = try open(url)
        let backup = dir.appendingPathComponent("backup.blazedb"), damaged = dir.appendingPathComponent("damaged.blazedb")
        for target in [backup, damaged] { _ = try db.backup(to: target) as BackupStats }
        let size = try Data(contentsOf: damaged).count
        let handle = try FileHandle(forWritingTo: damaged)
        try handle.truncate(atOffset: UInt64(size / 2))
        try handle.close()

        let folder = dir.appendingPathComponent("read-only")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        let getter = try XCTUnwrap(class_getInstanceMethod(FileManager.self, #selector(getter: FileManager.temporaryDirectory)))
        let original = method_getImplementation(getter)
        let replacement: @convention(block) (AnyObject) -> NSURL = { _ in folder as NSURL }
        method_setImplementation(getter, imp_implementationWithBlock(replacement))
        defer { method_setImplementation(getter, original) }

        let restore: (URL) throws -> Void = db.restore
        _ = try db.insert(BlazeDataRecord(["value": .int(1)]))
        XCTAssertThrowsError(try restore(damaged))
        XCTAssertEqual(try db.fetchAll().count, records.count + 1)
        XCTAssertNoThrow(try restore(backup))
        XCTAssertEqual(try db.fetchAll().count, records.count)
        try db.close()
    }
    #endif

    /// The drive with the backup is ejected after the check. Restore waits for the lock at that moment.
    func testABackupThatDisappearsIsNotTakenForAnEmptyDatabase() throws {
        let records = try seed()
        let db = try open(url)
        let backup = dir.appendingPathComponent("backup.blazedb"), meta = dir.appendingPathComponent("backup.meta")
        _ = try db.backup(to: backup)
        let timeout = FileSwapLock.timeout
        FileSwapLock.timeout = 20
        defer { FileSwapLock.timeout = timeout }
        nonisolated(unsafe) let busy = try FileSwapLock(for: url, operation: "test")
        let folder = dir!
        Thread.detachNewThread {
            func isPreparing() -> Bool {
                ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).contains { $0.hasPrefix("txn_") }
            }
            for _ in 0..<1_000 where !isPreparing() { usleep(10_000) }
            usleep(100_000)
            for file in [backup, meta] { try? FileManager.default.removeItem(at: file) }
            busy.release()
        }
        let restore: (URL) throws -> Void = db.restore
        XCTAssertThrowsError(try restore(backup)) { XCTAssertTrue("\($0)".contains("backup.blazedb is missing"), "\($0)") }
        XCTAssertEqual(try db.fetchAll().count, records.count)
        try db.close()
        let reopened = try open(url)
        XCTAssertEqual(try reopened.fetchAll().count, records.count)
        try reopened.close()
    }

    /// The restored database is a file of its own that can be written, whatever the backup is.
    func testRestoreFromALinkAndFromAWriteProtectedBackup() async throws {
        let records = try seed()
        let db = try open(url)
        let folder = dir.appendingPathComponent("backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let backup = folder.appendingPathComponent("monday.blazedb"), link = folder.appendingPathComponent("latest.blazedb")
        _ = try await db.backup(to: backup)
        for ext in ["blazedb", "meta"] {
            let file = folder.appendingPathComponent("monday.\(ext)")
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("latest.\(ext)"), withDestinationURL: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        }
        let before = try Data(contentsOf: backup)
        for source in [backup, link] {
            let valid = try await db.verifyBackup(at: source)
            XCTAssertTrue(valid)
            try await db.insert(BlazeDataRecord(["value": .int(1)]))
            try await db.restore(from: source)
            var count = try await db.fetchAll().count
            XCTAssertEqual(count, records.count)
            for i in 0..<5 { try await db.insert(BlazeDataRecord(["value": .int(i)])) }
            try await db.persist()
            count = try await db.fetchAll().count
            XCTAssertEqual(count, records.count + 5)
            XCTAssertEqual(try Data(contentsOf: backup), before, "the backup was changed")
        }
        try await db.close()
    }

    /// With MVCC on, only the list of free pages is wrong. Inserts must not be given those pages, also when the process
    /// is killed right after the restore.
    func testRestoreCorrectsAFreeListThatNamesPagesInUseWithMVCC() throws {
        for killed in [false, true] {
            try FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try checkThatRestoreCorrectsTheFreeList(killed: killed)
        }
    }

    private func checkThatRestoreCorrectsTheFreeList(killed: Bool) throws {
        let records = try seed()
        var db = try open(url)
        db.setMVCCEnabled(true)
        let backup = dir.appendingPathComponent("backup.blazedb"), catalog = dir.appendingPathComponent("backup.meta")
        _ = try db.backup(to: backup)
        let key = db.collection.encryptionKey
        var layout = try StorageLayout.loadSecure(from: catalog, signingKey: key)
        layout.deletedPages += Array(Set(layout.indexMap.values.joined()))
        try layout.saveSecure(to: catalog, signingKey: key)
        let restore: (URL) throws -> Void = db.restore
        try restore(backup)
        if killed {
            let dead = db
            dead.collection.store.simulateCrashForTests()
            db = try open(url)
            db.setMVCCEnabled(true)
        }
        for i in 0..<30 { XCTAssertNoThrow(try db.insert(BlazeDataRecord(["value": .int(500 + i)]))) }
        try db.close()
        let reopened = try open(url)
        XCTAssertEqual(try reopened.fetchAll().count, records.count + 30)
        for (id, record) in records { XCTAssertEqual(try reopened.fetch(id: id)?.storage["value"], record.storage["value"]) }
        try reopened.close()
    }

    /// verifyBackup says no to what restore refuses, and its copy does not stay behind.
    func testVerifyBackupChecksTheSaltAndRemovesItsCopy() async throws {
        try seed()
        let db = try open(url)
        let folder = dir.appendingPathComponent("backup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let backup = folder.appendingPathComponent("backup.blazedb"), salt = folder.appendingPathComponent("backup.salt")
        _ = try await db.backup(to: backup)
        func copies() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("blazedb-verify-") })
        }
        let before = try copies()
        #if canImport(Darwin)
        // The Finder calls this "Locked". A copy takes the lock over.
        for file in [backup, folder.appendingPathComponent("backup.meta")] {
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
        }
        defer {
            for file in [backup, folder.appendingPathComponent("backup.meta")] {
                try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path)
            }
        }
        #endif
        var valid = try await db.verifyBackup(at: backup)
        XCTAssertTrue(valid)
        XCTAssertEqual(try copies(), before)
        try await db.restore(from: backup)
        try await db.insert(BlazeDataRecord(["value": .int(1)]))
        let count = try await db.fetchAll().count
        XCTAssertEqual(count, 27)

        var other = try Data(contentsOf: salt)
        other[0] ^= 1
        try other.write(to: salt)
        valid = try await db.verifyBackup(at: backup)
        XCTAssertFalse(valid)
        try await db.close()
    }

    func testFailedRestoreKeepsTheCurrentDatabase() throws {
        let records = try seed()
        let db = try open(url)
        let backup = dir.appendingPathComponent("backup.blazedb")
        _ = try db.backup(to: backup)
        let restore: (URL) throws -> Void = db.restore
        try Data("garbage".utf8).write(to: dir.appendingPathComponent("backup.meta"))
        XCTAssertThrowsError(try restore(backup))
        XCTAssertEqual(try db.fetchAll().count, records.count)
        try db.insert(BlazeDataRecord(["value": .int(9)]))
        try db.close()
    }

    func testVacuumStopsWhenARecordCannotBeRead() throws {
        try seed()
        let db = try open(url)
        let page = try XCTUnwrap(db.collection.indexMap.values.first { $0.count == 1 }?.first)
        try db.close()
        var data = try Data(contentsOf: url)
        data[page * 4096 + 60] ^= 0xFF
        try data.write(to: url)
        let damaged = try open(url)
        let vacuum: () throws -> Int = damaged.vacuum
        XCTAssertThrowsError(try vacuum())
        try damaged.close()
        XCTAssertEqual(try Data(contentsOf: url), data, "a stopped VACUUM must leave the data file alone")
    }

    func testManagerRefusesWithoutReplayingTheWAL() throws {
        let db = try open(url)
        for i in 0..<5 { try db.insert(BlazeDataRecord(["value": .int(i)])) }
        db.collection.store.simulateCrashForTests()
        try Data("garbage".utf8).write(to: meta)
        let before = try files()
        XCTAssertThrowsError(try BlazeDBManager().mountDatabase(named: "app", fileURL: url, password: password))
        XCTAssertEqual(try files(), before)
    }

    func testRecoveryDoesNotReportSuccessForLostData() throws {
        let records = try seed()
        try Data(try Data(contentsOf: url).prefix(20 * 4096)).write(to: url)
        let report = try BlazeDBClient.recoverDatabase(at: url, password: password, to: copy)
        XCTAssertGreaterThan(report.missingRecords.count, 0)
        XCTAssertEqual(report.recoveredRecords + report.missingRecords.count, records.count)
        try Data().write(to: url)
        XCTAssertThrowsError(try BlazeDBClient.recoverDatabase(at: url, password: password, to: dir.appendingPathComponent("again.blazedb")))
    }

    func testReadOnlyCatalogCanStillBeSaved() throws {
        try seed()
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: meta.path)
        let db = try open(url)
        try db.insert(BlazeDataRecord(["value": .int(9)]))
        try db.close()
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(left, [])
    }
}
