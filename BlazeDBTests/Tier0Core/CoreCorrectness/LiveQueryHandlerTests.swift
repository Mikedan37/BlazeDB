import Foundation
import XCTest
@testable import BlazeDBCore

final class LiveQueryHandlerTests: XCTestCase {
    private struct Note: BlazeStorable { var id = UUID(); var title: String }

    /// The handler is the only owner of a model that clears the handler as it is freed, which a view model may do.
    func testAReplacedHandlerIsFreedOutsideTheLock() throws {
        final class Model: @unchecked Sendable {
            let live: BlazeLiveQuery<Note>
            let freed: XCTestExpectation
            init(_ live: BlazeLiveQuery<Note>, _ freed: XCTestExpectation) { self.live = live; self.freed = freed }
            deinit { live.onResults = nil; freed.fulfill() }
        }
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        defer { KeyManager.setTestPBKDF2IterationsOverride(nil) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("handler-\(UUID().uuidString).blazedb")
        defer {
            for type in ["blazedb", "meta", "wal", "salt"] {
                try? FileManager.default.removeItem(at: file.deletingPathExtension().appendingPathExtension(type))
            }
        }
        let db = try BlazeDBClient(name: "handler", fileURL: file, password: "Live-Query-Handler-2026!")
        nonisolated(unsafe) let live = BlazeLiveQuery<Note>(db: db)
        let freed = expectation(description: "the model is freed"), set = expectation(description: "the handler is replaced")
        func useAModel() { let model = Model(live, freed); live.onResults = { _ in _ = model } }
        useAModel()
        // On its own thread, so a hang fails the test and does not stop it.
        Thread.detachNewThread { live.onResults = nil; set.fulfill() }
        wait(for: [freed, set], timeout: 10)
        try db.close()
    }
}
