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

    /// The catalog of these backups is good, so only reading the records shows the damage.
    func testABackupWithADamagedDataFileIsNotRestored() async throws {
        let damages: [(String, (Data) -> Data)] = [
            ("cut off", { $0.prefix(4096) }),
            ("empty", { _ in Data() }),
            ("one page overwritten", { $0.prefix(4096) + Data(repeating: 7, count: 4096) + $0.dropFirst(8192) }),
        ]
        for (name, damage) in damages {
            for mvcc in [false, true] {
                try FileManager.default.removeItem(at: dir)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let records = try seed()
                XCTAssertGreaterThan(records.count, 1)
                var db = try open(url)
                if mvcc { db.setMVCCEnabled(true) }
                let backup = dir.appendingPathComponent("backup.blazedb")
                _ = try await db.backup(to: backup)
                let good = try await db.verifyBackup(at: backup)
                XCTAssertTrue(good, name)
                try await db.insert(BlazeDataRecord(["value": .int(9)]))

                let damaged = damage(try Data(contentsOf: backup))
                try damaged.write(to: backup)
                let valid = try await db.verifyBackup(at: backup)
                XCTAssertFalse(valid, name)
                XCTAssertEqual(try Data(contentsOf: backup), damaged, "verifying must not change the backup")

                do {
                    try await db.restore(from: backup)
                    XCTFail("restored a damaged backup: \(name)")
                } catch BlazeDBError.corruptedData {
                } catch { XCTFail("\(name): \(error)") }
                let kept = try await db.fetchAll().count
                XCTAssertEqual(kept, records.count + 1, name)
                // It still takes writes.
                try await db.insert(BlazeDataRecord(["value": .int(10)]))
                try await db.close()
                db = try open(url)
                let stored = try await db.fetchAll().count
                XCTAssertEqual(stored, records.count + 2, name)
                try await db.close()
            }
        }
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
