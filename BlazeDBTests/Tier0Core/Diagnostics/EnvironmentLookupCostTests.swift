import Foundation
import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// A write asks for several environment variables, also when all diagnostics are off. It must not copy the whole
/// environment each time: that made updates of large records slower than in 2.8.2.
final class EnvironmentLookupCostTests: XCTestCase {
    private var dir: URL!
    /// So many that one copy takes some milliseconds.
    private let fillers = (0..<8_000).map { "BLAZEDB_TEST_FILLER_\($0)" }

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("environment-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for name in fillers { unsetenv(name) }
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        try? FileManager.default.removeItem(at: dir)
    }

    func testWritesDoNotCopyTheEnvironment() throws {
        let db = try BlazeDBClient(name: "app", fileURL: dir.appendingPathComponent("app.blazedb"), password: "Environment-2026!")
        defer { try? db.close() }
        func record(_ size: Int) -> BlazeDataRecord { BlazeDataRecord(["text": .string(String(repeating: "x", count: size))]) }
        let small = try db.insert(record(100)), large = try db.insert(record(6_000))
        for name in fillers { setenv(name, "a value of ordinary length", 1) }

        /// Processor time of this thread in milliseconds. A write also waits for the disk, which says nothing here.
        func now() -> Double {
            var time = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
            return Double(time.tv_sec) * 1e3 + Double(time.tv_nsec) / 1e6
        }
        /// The fastest of ten.
        func fastest(_ body: () throws -> Void) rethrows -> Double {
            var best = Double.infinity
            for _ in 0..<10 {
                let start = now()
                try body()
                best = min(best, now() - start)
            }
            return best
        }
        let copy = fastest { XCTAssertNil(ProcessInfo.processInfo.environment["BLAZEDB_NO_SUCH_VARIABLE"]) }
        let writes = [
            ("insert", try fastest { _ = try db.insert(record(100)) }),
            ("update", try fastest { try db.update(id: small, with: record(101)) }),
            ("update of a large record", try fastest { try db.update(id: large, with: record(6_001)) }),
        ]
        for (name, time) in writes {
            XCTAssertLessThan(time, copy, "\(name): \(time) ms, one copy of the environment takes \(copy) ms")
        }
    }
}
