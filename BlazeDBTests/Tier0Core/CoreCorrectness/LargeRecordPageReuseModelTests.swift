import Foundation
import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// Large records span several pages. Random inserts, updates and deletes free and
/// reuse those pages; every live record must keep its own bytes, in the same
/// session and after a reopen. MVCC mode needs #560 as well, so it is not covered here.
final class LargeRecordPageReuseModelTests: XCTestCase {
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    func testReusedPagesKeepEveryLargeRecord() throws { try runModel(mvcc: false) }

    private func runModel(mvcc: Bool) throws {
        let saved = KeyManager.currentTestPBKDF2IterationsOverride()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        defer { KeyManager.setTestPBKDF2IterationsOverride(saved) }
        for seed in UInt64(1)...6 { try runSeed(seed, mvcc: mvcc) }
    }

    private func runSeed(_ seed: UInt64, mvcc: Bool) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("large-reuse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("m.blazedb")
        func open() throws -> BlazeDBClient {
            let db = try BlazeDBClient(name: "large_reuse", fileURL: url, password: "LargeReuse-Pass_123!")
            if mvcc { db.setMVCCEnabled(true) }
            return db
        }
        var rng = Seeded(state: seed)
        var model: [UUID: String] = [:]
        func payload(_ n: Int, _ rng: inout Seeded) -> String {
            let size = [40, 900, 6_000, 14_000, 30_000].randomElement(using: &rng)!
            return "\(seed)-\(n)-" + String(repeating: String(UnicodeScalar(UInt8(97 + n % 26))), count: size)
        }
        func check(_ db: BlazeDBClient, _ when: String) throws {
            var bad: [String] = []
            for (id, want) in model {
                let got = (try? db.fetch(id: id))??.storage["payload"]?.stringValue
                if got != want { bad.append(got == nil ? "missing" : "wrong bytes") }
            }
            XCTAssertTrue(bad.isEmpty, "seed \(seed) mvcc=\(mvcc) \(when): \(bad.count) of \(model.count) records damaged: \(Set(bad))")
        }
        var db = try open()
        for step in 0..<120 {
            let ids = model.keys.sorted { $0.uuidString < $1.uuidString }
            switch Int.random(in: 0..<10, using: &rng) {
            case 0..<4:
                let p = payload(step, &rng)
                model[try db.insert(BlazeDataRecord(["payload": .string(p)]))] = p
            case 4..<7 where !ids.isEmpty:
                let id = ids.randomElement(using: &rng)!, p = payload(step, &rng)
                try db.update(id: id, with: BlazeDataRecord(["payload": .string(p)])); model[id] = p
            default:
                guard let id = ids.randomElement(using: &rng) else { continue }
                try db.delete(id: id); model[id] = nil
            }
        }
        try check(db, "same session")
        try db.persist(); try db.close()
        db = try open()
        try check(db, "after reopen")
        try db.close()
    }
}
