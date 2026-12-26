import Foundation
import XCTest
@testable import BlazeDBCore

/// What a drive was given before a power loss, without any error of the disk. A drive that loses its own cache is not in it.
///
/// On Apple's systems a plain `fsync` hands the blocks of a file to the drive, but not its new length. So what was
/// appended is not there, and what was written in place later is. Only a sync that keeps the order saves everything.
/// That is how it was on real APFS and HFS+ volumes, see `Scripts/check-power-loss.py`.
final class PowerLossTests: XCTestCase {
    private typealias Files = [String: Data]
    private typealias Model = [UUID: Int]
    private let password = "Power-Loss-2026!"
    private var folder: URL!
    private var copy: URL!

    /// Everything that the last ordered sync saved. Files that came or were replaced after it are not in it.
    nonisolated(unsafe) private static var saved: [String: (inode: UInt64, data: Data)] = [:]

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("power-loss-\(UUID().uuidString)")
        copy = folder.appendingPathComponent("copy")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        Self.saved = [:]
        saveEverySync()
    }

    override func tearDown() {
        BlazeAuthoritativeFileOps.orderedSyncForTests = nil
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - The drive

    private static func inode(_ path: String) -> UInt64? {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    private static func save(_ folder: URL) {
        saved = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix("app.") && !name.hasSuffix(".lock") {
            let path = folder.appendingPathComponent(name).path
            guard let inode = inode(path), let data = FileManager.default.contents(atPath: path) else { continue }
            saved[name] = (inode, data)
        }
    }

    /// Whether the file is the log, and how long it is.
    private static func logLength(_ fd: Int32, in folder: URL) -> Int? {
        var status = stat()
        guard fstat(fd, &status) == 0, UInt64(status.st_ino) == inode(folder.appendingPathComponent("app.wal").path) else { return nil }
        return Int(status.st_size)
    }

    private func saveEverySync() {
        let folder = folder!
        BlazeAuthoritativeFileOps.orderedSyncForTests = { _ in
            Self.save(folder)
            return nil
        }
    }

    /// The next syncs of a log with records report an error, although everything gets to the disk.
    private func failNextSyncsOfTheLog(_ count: Int) {
        let folder = folder!
        nonisolated(unsafe) var left = count
        BlazeAuthoritativeFileOps.orderedSyncForTests = { fd in
            guard left > 0, let length = Self.logLength(fd, in: folder) else {
                Self.save(folder)
                return nil
            }
            // The first failure is the one of the commit. When the sync of the cut fails, the cut does not get there.
            if left == count, length > WriteAheadLog.startSize { Self.save(folder) }
            left -= 1
            return EIO
        }
    }

    /// The files after a power loss right now. The length of a file is the saved one. Blocks that were written in place
    /// after that got to the drive, or did not.
    private func afterPowerLoss(inPlaceWritesArrive: Bool) -> Files {
        Self.saved.reduce(into: [:]) { files, file in
            let path = folder.appendingPathComponent(file.key).path
            var data = file.value.data
            if inPlaceWritesArrive, Self.inode(path) == file.value.inode, let now = FileManager.default.contents(atPath: path) {
                data = now.prefix(data.count) + data.dropFirst(now.count)
            }
            files[file.key] = data
        }
    }

    // MARK: - Helpers

    private func open(_ folder: URL) throws -> BlazeDBClient {
        BlazeDBClient.clearCachedKey()
        return try BlazeDBClient(name: "app", fileURL: folder.appendingPathComponent("app.blazedb"), password: password)
    }

    private func record(_ n: Int, large: Bool = false) -> BlazeDataRecord {
        BlazeDataRecord(["n": .int(n), "text": .string(String(repeating: "\(n) ", count: large ? 2_500 : 1))])
    }

    private func values(_ db: BlazeDBClient) throws -> Model {
        try db.fetchAll().reduce(into: [:]) { $0[try XCTUnwrap($1.storage["id"]?.uuidValue)] = $1.storage["n"]?.intValue }
    }

    /// What a database has that is opened after a power loss right now.
    private func open(inPlaceWritesArrive: Bool) throws -> Model {
        let hook = BlazeAuthoritativeFileOps.orderedSyncForTests
        BlazeAuthoritativeFileOps.orderedSyncForTests = nil
        defer { BlazeAuthoritativeFileOps.orderedSyncForTests = hook }
        let files = afterPowerLoss(inPlaceWritesArrive: inPlaceWritesArrive)
        for name in try FileManager.default.contentsOfDirectory(atPath: copy.path) { try FileManager.default.removeItem(at: copy.appendingPathComponent(name)) }
        for (name, data) in files { try data.write(to: copy.appendingPathComponent(name)) }
        let db = try open(copy)
        let found = try values(db)
        try db.close()
        return found
    }

    private func assertNothingIsLost(_ model: Model, _ what: String, line: UInt = #line) {
        for arrive in [true, false] {
            do {
                XCTAssertEqual(try open(inPlaceWritesArrive: arrive), model, "\(what), later writes in place arrived: \(arrive)", line: line)
            } catch { XCTFail("\(what), later writes in place arrived: \(arrive): \(error)", line: line) }
        }
    }

    // MARK: - Tests

    func testEveryConfirmedWriteSurvivesAPowerLoss() throws {
        var db = try open(folder)
        var model: Model = [:]
        // Long enough for checkpoints that nobody asked for, after 100 changes.
        for n in 0..<150 {
            let ids = model.keys.sorted { $0.uuidString < $1.uuidString }
            let what: String
            switch n % 10 {
            case 3 where !ids.isEmpty:
                what = "update"
                try db.updateFields(id: ids[n % ids.count], fields: ["n": .int(-n)])
                model[ids[n % ids.count]] = -n
            case 5 where !ids.isEmpty:
                what = "delete"
                try db.delete(id: ids[n % ids.count])
                model[ids[n % ids.count]] = nil
            case 6:
                what = "insertMany"
                for (at, id) in try db.insertMany((0..<5).map { record(n * 100 + $0) }).enumerated() { model[id] = n * 100 + at }
            case 7:
                what = "transaction"
                try db.beginTransaction()
                model[try db.insert(record(n))] = n
                if let id = ids.first {
                    try db.delete(id: id)
                    model[id] = nil
                }
                try db.commitTransaction()
            case 8 where n % 60 == 8:
                what = "persist"
                try db.persist()
            case 9 where n % 60 == 29:
                what = "close and open"
                try db.close()
                assertNothingIsLost(model, "\(n) close")
                db = try open(folder)
                    default:
                what = "insert"
                model[try db.insert(record(n, large: n % 4 == 0))] = n
            }
            assertNothingIsLost(model, "\(n) \(what)")
        }
        try db.close()
        assertNothingIsLost(model, "the last close")
    }

    func testAWriteThatThrewDoesNotComeBack() throws {
        let calls: [(String, (BlazeDBClient, UUID) throws -> Void)] = [
            ("insert", { db, _ in _ = try db.insert(self.record(1_000)) }),
            ("insertMany", { db, _ in _ = try db.insertMany((0..<4).map { self.record(1_000 + $0) }) }),
            ("update", { db, id in try db.updateFields(id: id, fields: ["n": .int(1_000)]) }),
            ("delete", { db, id in try db.delete(id: id) }),
        ]
        for (what, call) in calls {
            // The sync of the cut can fail as well.
            for failures in [1, 2] {
                for next in ["nothing", "insert", "close"] where failures == 1 || next != "nothing" {
                    let name = "\(what), \(failures) failures, then \(next)"
                    for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) where file.hasPrefix("app.") {
                        try FileManager.default.removeItem(at: folder.appendingPathComponent(file))
                    }
                    saveEverySync()
                    let db = try open(folder)
                    var model: Model = [:]
                    for n in 0..<3 { model[try db.insert(record(n))] = n }
                    failNextSyncsOfTheLog(failures)
                    XCTAssertThrowsError(try call(db, try XCTUnwrap(model.keys.first)), name)
                    switch next {
                    case "insert": model[try db.insert(record(7))] = 7
                    case "close": try db.close()
                    default: break
                    }
                    if next != "close" { XCTAssertEqual(try values(db), model, name) }
                    assertNothingIsLost(model, name)
                    if next != "close" { try db.close() }
                }
            }
        }
    }

    /// Without the ordered sync, a power loss can take the last writes, as in 2.8.2. The database has to open with the others.
    func testAFileSystemWithoutTheOrderedSyncDoesNotLockTheDatabase() throws {
        let folder = folder!
        var db = try open(folder)
        var model: Model = [:]
        for n in 0..<3 { model[try db.insert(record(n))] = n }
        try db.close()
        BlazeAuthoritativeFileOps.orderedSyncForTests = { fd in
            // A commit only gets a plain sync. The start of the log and the note in the catalog get the complete one.
            if let length = Self.logLength(fd, in: folder), length > WriteAheadLog.startSize { return ENOTSUP }
            Self.save(folder)
            return ENOTSUP
        }
        db = try open(folder)
        let before = model
        for n in 3..<8 {
            model[try db.insert(record(n))] = n
            assertNothingIsLost(before, "insert \(n)")
        }
        // A kill takes nothing.
        Self.save(folder)
        assertNothingIsLost(model, "kill")
        try db.close()
        assertNothingIsLost(model, "close")
    }
}
