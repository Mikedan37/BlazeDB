// What went wrong in BlazeDB 2.8.2 and on the way to its fixes, as an app would meet it. They assert the right behaviour,
// with default settings (except the PBKDF2 count, to be fast). Where the right behaviour is to refuse, they check that
// nothing on the disk changed. Numbers such as #593 are the pull requests or issues that fixed it. Run against 2.8.2, 60
// of the 68 fail or hang, three of them only in some runs. One needs a hook that 2.8.2 does not have. The other 7
// guard against mistakes that were possible in the fixes.
import Foundation
import XCTest
import BlazeDBCore
@testable import class BlazeDBCore.KeyManager

class Regressions282Case: XCTestCase {
    var dir: URL!
    var url: URL { dir.appendingPathComponent("app.blazedb") }
    let password = "Regressions-2.8.2!"

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("regressions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        try? FileManager.default.removeItem(at: dir)
    }

    func open(_ password: String? = nil) throws -> BlazeDBClient {
        try BlazeDBClient(name: "app", fileURL: url, password: password ?? self.password)
    }
    func rec(_ name: String, size: Int = 0) -> BlazeDataRecord {
        BlazeDataRecord(["name": .string(name), "body": .string(String(repeating: "x", count: size))])
    }
    func names(_ db: BlazeDBClient) -> String {
        do { return try db.fetchAll().compactMap { $0.storage["name"]?.stringValue }.sorted().joined(separator: ",") } catch { return "ERROR \(error)" }
    }
    func name(_ db: BlazeDBClient, _ id: UUID) -> String {
        do { return try db.fetch(id: id)?.storage["name"]?.stringValue ?? "nil" } catch { return "ERROR \(error)" }
    }
    func rows(_ db: BlazeDBClient) -> Int { (try? db.count()) ?? -1 }
    func attempt(_ label: String, _ body: () throws -> Void) -> String {
        do { try body(); return "\(label): ok" } catch { return "\(label): threw \(error)" }
    }
    /// What the test saw. Set BLAZEDB_REGRESSION_NOTES to print it.
    func note(_ text: String) {
        guard ProcessInfo.processInfo.environment["BLAZEDB_REGRESSION_NOTES"] != nil else { return }
        print("\(name): \(text)")
    }

    /// The process is killed: the files as they are now, put back at the same path after the old client is gone.
    /// Everything written so far is in them, as after a kill (not a power loss).
    func crash(_ db: BlazeDBClient) throws {
        let fm = FileManager.default
        let saved = fm.temporaryDirectory.appendingPathComponent("regressions-crash-\(UUID().uuidString)")
        try fm.copyItem(at: dir, to: saved)
        try? db.close()
        try fm.removeItem(at: dir)
        try fm.moveItem(at: saved, to: dir)
    }
}
