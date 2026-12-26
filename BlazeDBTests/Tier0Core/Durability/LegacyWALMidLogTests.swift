import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import BlazeDBCore

/// A CRC failure with valid entries after it is mid-log corruption, not a torn tail.
/// Replay must fail closed and PageStore must not truncate the unread WAL.
final class LegacyWALMidLogTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-wal-midlog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    func testReplayThrowsWhenCRCFailureHasBytesAfterIt() throws {
        let walURL = tempDir.appendingPathComponent("mid-crc.wal")
        let payloads = [
            Data(repeating: 0x11, count: 32),
            Data(repeating: 0x22, count: 32),
            Data(repeating: 0x33, count: 32)
        ]
        try writeEntries(payloads, to: walURL)
        // Each append is a page record plus a commit record. Flip the second page payload.
        let stride = 16 + 32 + WriteAheadLog.commitRecordSize
        try flipByte(at: stride + 16, in: walURL)

        let wal = try WriteAheadLog(logURL: walURL)
        defer { wal.close() }
        XCTAssertThrowsError(try wal.replay()) { error in
            guard case WALError.midLogCorruption = error else {
                XCTFail("Expected midLogCorruption, got: \(error)")
                return
            }
        }
    }

    /// The log used to go on at its old position after that, behind a hole of zeros. Open then took the
    /// hole for damage and refused a database that had confirmed every write.
    func testDatabaseOpensAfterTheSyncOfTheEmptiedLogFailed() throws {
        let password = "Emptied-Log-2026!"
        let url = tempDir.appendingPathComponent("live/app.blazedb")
        let killed = tempDir.appendingPathComponent("killed")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let db = try BlazeDBClient(name: "app", fileURL: url, password: password)
        for i in 0..<60 { _ = try db.insert(BlazeDataRecord(["value": .int(i)])) }
        WriteAheadLog.emptiedLogSyncsToFail = 1
        defer { WriteAheadLog.emptiedLogSyncsToFail = 0 }
        for i in 60..<200 { _ = try db.insert(BlazeDataRecord(["value": .int(i)])) }
        XCTAssertEqual(WriteAheadLog.emptiedLogSyncsToFail, 0, "the log was never emptied")
        // What a killed process leaves behind, and then a normal close.
        try FileManager.default.copyItem(at: url.deletingLastPathComponent(), to: killed)
        try db.close()

        for file in [killed.appendingPathComponent("app.blazedb"), url] {
            let reopened = try BlazeDBClient(name: "app", fileURL: file, password: password)
            let values = try reopened.fetchAll().compactMap { $0.storage["value"]?.intValue }
            XCTAssertEqual(values.sorted(), Array(0..<200), file.path)
            try reopened.close()
        }
    }

    /// Pages that wait for their commit have to be in the emptied log, or the commit is confirmed without them.
    func testWaitingPagesSurviveACheckpointWhoseLogSyncFailed() throws {
        let key = SymmetricKey(size: .bits256)
        let url = tempDir.appendingPathComponent("waiting/app.blazedb")
        let killed = tempDir.appendingPathComponent("killed")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = try PageStore(fileURL: url, key: key)
        defer { store.close() }
        try store.writePage(index: 0, plaintext: Data("committed".utf8))
        try store.writePageUnsynchronized(index: 1, plaintext: Data("waiting".utf8))
        WriteAheadLog.emptiedLogSyncsToFail = 1
        defer { WriteAheadLog.emptiedLogSyncsToFail = 0 }
        XCTAssertNoThrow(try store.checkpoint(), "the main file has everything, so nothing failed")
        XCTAssertEqual(WriteAheadLog.emptiedLogSyncsToFail, 0, "the log was not emptied")
        try store.synchronize()
        try FileManager.default.copyItem(at: url.deletingLastPathComponent(), to: killed)

        let reopened = try PageStore(fileURL: killed.appendingPathComponent("app.blazedb"), key: key)
        defer { reopened.close() }
        XCTAssertEqual(try reopened.readPage(index: 0), Data("committed".utf8))
        XCTAssertEqual(try reopened.readPage(index: 1), Data("waiting".utf8))
    }

    /// Both replace the data file. If the emptied log is not synced before that, a power loss brings the old log back,
    /// and the next open replays it over the new file. After vacuum() no record was left.
    func testVacuumAndRestoreStopWhenTheEmptiedLogCannotBeSynced() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        defer {
            KeyManager.setTestPBKDF2IterationsOverride(nil)
            WriteAheadLog.emptiedLogSyncsToFail = 0
        }
        for (name, failures) in [("vacuum", 1), ("vacuum", 1_000), ("restore", 1), ("restore", 1_000)] {
            let what = "\(name), \(failures) failed syncs"
            let folder = tempDir.appendingPathComponent("replace-\(name)-\(failures)")
            let url = folder.appendingPathComponent("app.blazedb"), log = folder.appendingPathComponent("app.wal")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            func values(_ db: BlazeDBClient) throws -> [Int] {
                try db.fetchAll().compactMap { $0.storage["value"]?.intValue }.sorted()
            }
            let db = try BlazeDBClient(name: "app", fileURL: url, password: "Emptied-Log-2026!")
            let ids = try (0..<12).map { try db.insert(BlazeDataRecord(["value": .int($0)])) }
            try db.persist()
            let backup = tempDir.appendingPathComponent("backup-\(failures)/app.blazedb")
            if name == "restore" {
                try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
                _ = try db.backup(to: backup)
            }
            for id in ids.prefix(6) { try db.delete(id: id) }
            let syncedLog = try Data(contentsOf: log)
            XCTAssertGreaterThan(syncedLog.count, 0, "\(what): the log holds nothing")

            WriteAheadLog.emptiedLogSyncsToFail = failures
            var threw = false
            do {
                if name == "vacuum" { let _: Int = try db.vacuum() } else { try db.restore(from: backup) }
            } catch { threw = true }
            XCTAssertLessThan(WriteAheadLog.emptiedLogSyncsToFail, failures, "\(what): no sync failed")
            XCTAssertEqual(threw, failures > 1, what)
            let expected = threw || name == "vacuum" ? Array(6..<12) : Array(0..<12)
            XCTAssertEqual(try values(db), expected, what)

            // The power fails now. If no sync of the emptied log worked, the old log is still on the disk.
            let lost = tempDir.appendingPathComponent("lost-\(name)-\(failures)")
            try FileManager.default.copyItem(at: folder, to: lost)
            if WriteAheadLog.emptiedLogSyncsToFail > 0 { try syncedLog.write(to: lost.appendingPathComponent("app.wal")) }
            WriteAheadLog.emptiedLogSyncsToFail = 0
            try db.close()
            let reopened = try BlazeDBClient(name: "app", fileURL: lost.appendingPathComponent("app.blazedb"), password: "Emptied-Log-2026!")
            defer { try? reopened.close() }
            XCTAssertEqual(try values(reopened), expected, "\(what), after the power loss")
        }
    }

    /// The checksum of a page record covers only its data. The one of the commit covers the page number too.
    func testAPageRecordWithAnotherPageNumberIsNotReplayed() throws {
        for changed in 0..<3 {
            let walURL = tempDir.appendingPathComponent("page-number-\(changed).wal")
            try writeEntries((1...3).map { Data(repeating: UInt8($0), count: 32) }, to: walURL)
            let stride = 16 + 32 + WriteAheadLog.commitRecordSize
            try flipByte(at: changed * stride + 4, in: walURL)

            let wal = try WriteAheadLog(logURL: walURL)
            defer { wal.close() }
            if changed == 2 {
                XCTAssertEqual(try wal.replay().map(\.pageIndex), [0, 1], "like a torn last commit")
            } else {
                XCTAssertThrowsError(try wal.replay()) { error in
                    guard case WALError.midLogCorruption = error else { return XCTFail("\(error)") }
                }
            }
        }
    }

    func testReplayStopsOnFinalCRCFailureWithoutATail() throws {
        let walURL = tempDir.appendingPathComponent("tail-crc.wal")
        try writeEntries([
            Data(repeating: 0x11, count: 16),
            Data(repeating: 0x22, count: 16)
        ], to: walURL)
        let size = try fileSize(walURL)
        try flipByte(at: size - 1, in: walURL)

        let wal = try WriteAheadLog(logURL: walURL)
        defer { wal.close() }
        let entries = try wal.replay()
        XCTAssertEqual(entries.count, 1, "A bad final entry is a stop, not mid-log corruption")
        XCTAssertEqual(entries[0].pageIndex, 0)
    }

    func testPageStoreDoesNotClearWALWhenMidLogCRCHasAValidTail() throws {
        let storeURL = tempDir.appendingPathComponent("mid-crc.blazedb")
        let walURL = storeURL.deletingPathExtension().appendingPathExtension("wal")
        let page = 4096
        try writeEntries([
            Data(repeating: 0xA1, count: page),
            Data(repeating: 0xA2, count: page),
            Data(repeating: 0xA3, count: page)
        ], to: walURL)
        let stride = 16 + page + WriteAheadLog.commitRecordSize
        try flipByte(at: stride + 16, in: walURL)

        let sizeBefore = try fileSize(walURL)
        let tailByteBefore = try byte(at: (2 * stride) + 16, in: walURL)
        XCTAssertEqual(tailByteBefore, 0xA3)

        let wal = try WriteAheadLog(logURL: walURL)
        XCTAssertThrowsError(try wal.replay())
        wal.close()

        XCTAssertThrowsError(
            try PageStore(fileURL: storeURL, key: SymmetricKey(size: .bits256))
        )

        XCTAssertEqual(try fileSize(walURL), sizeBefore, "WAL must not be cleared after a mid-log CRC failure")
        XCTAssertEqual(try byte(at: (2 * stride) + 16, in: walURL), 0xA3, "Valid tail entry must still be on disk")
    }

    /// Whichever byte is damaged, a log with later synced commits must be refused or read in full.
    /// Dropping the rest as a torn tail would lose acknowledged writes, because open then empties the log.
    func testNoDamagedByteBeforeALaterCommitIsTakenForATornTail() throws {
        let walURL = tempDir.appendingPathComponent("any-byte.wal")
        let payloads = [
            Data(repeating: 0x11, count: 32),
            Data(repeating: 0x22, count: 32),
            Data(repeating: 0x33, count: 32)
        ]
        try writeEntries(payloads, to: walURL)
        let log = try Data(contentsOf: walURL)
        let stride = 16 + 32 + WriteAheadLog.commitRecordSize

        var dropped: [String] = []
        for offset in 0..<(2 * stride) {
            for mask: UInt8 in [0x01, 0x80, 0xFF] {
                var damaged = log
                damaged[offset] ^= mask
                try damaged.write(to: walURL)
                let wal = try WriteAheadLog(logURL: walURL)
                defer { wal.close() }
                do {
                    let entries = try wal.replay()
                    if entries.map(\.data) != payloads { dropped.append("byte \(offset) ^ \(mask): \(entries.count) of 3") }
                } catch WALError.midLogCorruption {
                    continue
                }
            }
        }
        XCTAssertEqual(dropped, [], "committed records were dropped without an error")
    }

    /// The same through the client: a damaged length field must not cost the writes behind it.
    func testOpenKeepsTheLogWhenALengthFieldIsDamaged() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        defer {
            KeyManager.setTestPBKDF2IterationsOverride(nil)
            BlazeDBClient.clearCachedKey()
        }
        let url = tempDir.appendingPathComponent("length.blazedb")
        let walURL = tempDir.appendingPathComponent("length.wal")
        let password = "DamagedLength-2026!"
        let db = try BlazeDBClient.open(at: url, password: password)
        for value in 0..<5 { _ = try db.insert(BlazeDataRecord(["value": .int(value)])) }
        db.collection.store.simulateCrashForTests()

        try withExtendedLifetime(db) {
            // The length of the first page record: byte 10 makes it reach past the end, byte 8 makes it a little shorter.
            for offset in [10, 8].map({ WriteAheadLog.startSize + $0 }) {
                let log = try Data(contentsOf: walURL)
                XCTAssertGreaterThan(log.count, WriteAheadLog.startSize + 4096, "the test needs a log to replay")
                try flipByte(at: offset, in: walURL)
                let damaged = try Data(contentsOf: walURL)
                XCTAssertThrowsError(try BlazeDBClient.open(at: url, password: password).close(), "byte \(offset)") { error in
                    guard case WALError.midLogCorruption = Self.cause(of: error) else {
                        return XCTFail("byte \(offset): expected midLogCorruption, got: \(error)")
                    }
                }
                XCTAssertTrue(try Data(contentsOf: walURL) == damaged, "byte \(offset): the refused open changed the log")
                try log.write(to: walURL)
            }
        }

        let reopened = try BlazeDBClient.open(at: url, password: password)
        defer { try? reopened.close() }
        XCTAssertEqual(try reopened.fetchAll().compactMap { $0.storage["value"]?.intValue }.sorted(), Array(0..<5))
    }

    /// Open keeps the log until the catalog is saved, and can write to it before that. A commit behind a torn
    /// record would make the next replay refuse the log, or lose that commit.
    func testCommitsAfterATornTailCanBeReplayed() throws {
        let storeURL = tempDir.appendingPathComponent("torn.blazedb")
        let walURL = tempDir.appendingPathComponent("torn.wal")
        let key = SymmetricKey(size: .bits256)
        func open() throws -> PageStore { try PageStore(fileURL: storeURL, key: key, catalogOwnsWAL: true) }

        let store = try open()
        for page in 0..<2 {
            try store.writePageUnsynchronized(index: page, plaintext: Data("page \(page)".utf8))
            try store.synchronize()
        }
        store.simulateCrashForTests()
        let log = try Data(contentsOf: walURL)
        let stride = 16 + 4096 + WriteAheadLog.commitRecordSize
        XCTAssertEqual(log.count, 2 * stride)
        let files = try Data(contentsOf: storeURL)

        for torn in [1, 2, 4, 10, 16, 100, 4096, 4120, stride - 1] {
            try files.write(to: storeURL)
            try log.prefix(stride + torn).write(to: walURL)
            let recovered = try open()
            try recovered.writePageUnsynchronized(index: 5, plaintext: Data("later".utf8))
            try recovered.synchronize()
            recovered.simulateCrashForTests()

            let reopened = try open()
            defer { reopened.simulateCrashForTests() }
            XCTAssertEqual(try reopened.readPage(index: 0), Data("page 0".utf8), "\(torn) torn bytes")
            XCTAssertEqual(try reopened.readPage(index: 5), Data("later".utf8), "\(torn) torn bytes")
        }
    }

    private static func cause(of error: Error) -> Error {
        if case BlazeDBError.transactionFailed(_, let underlying?) = error { return cause(of: underlying) }
        return error
    }

    private func writeEntries(_ payloads: [Data], to walURL: URL) throws {
        let wal = try WriteAheadLog(logURL: walURL)
        for (index, payload) in payloads.enumerated() {
            try wal.append(pageIndex: index, data: payload)
        }
        wal.close()
    }

    private func flipByte(at offset: Int, in url: URL) throws {
        let handle = try FileHandle(forUpdating: url)
        try handle.seek(toOffset: UInt64(offset))
        let original = try handle.read(upToCount: 1) ?? Data()
        XCTAssertEqual(original.count, 1)
        try handle.seek(toOffset: UInt64(offset))
        var flipped = original
        flipped[0] ^= 0xFF
        try handle.write(contentsOf: flipped)
        try handle.close()
    }

    private func fileSize(_ url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.size] as? NSNumber)?.intValue ?? 0
    }

    private func byte(at offset: Int, in url: URL) throws -> UInt8 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: 1) ?? Data()
        return data.first ?? 0
    }
}
