import Foundation
import XCTest
@testable import BlazeDBCore

final class LiveQueryHandlerTests: XCTestCase {
    private struct Note: BlazeStorable { var id = UUID(); var title: String }

    private func open() throws -> BlazeDBClient {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("handler-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            KeyManager.setTestPBKDF2IterationsOverride(nil)
            try? FileManager.default.removeItem(at: dir)
        }
        return try BlazeDBClient(name: "handler", fileURL: dir.appendingPathComponent("db.blazedb"), password: "Live-Query-Handler-2026!")
    }

    /// The handler is the only owner of a model that clears the handler as it is freed, which a view model may do.
    func testAReplacedHandlerIsFreedOutsideTheLock() throws {
        final class Model: @unchecked Sendable {
            let live: BlazeLiveQuery<Note>
            let freed: XCTestExpectation
            init(_ live: BlazeLiveQuery<Note>, _ freed: XCTestExpectation) { self.live = live; self.freed = freed }
            deinit { live.onResults = nil; freed.fulfill() }
        }
        let db = try open()
        nonisolated(unsafe) let live = BlazeLiveQuery<Note>(db: db)
        let freed = expectation(description: "the model is freed"), set = expectation(description: "the handler is replaced")
        func useAModel() { let model = Model(live, freed); live.onResults = { _ in _ = model } }
        useAModel()
        // On its own thread, so a hang fails the test and does not stop it.
        Thread.detachNewThread { live.onResults = nil; set.fulfill() }
        wait(for: [freed, set], timeout: 10)
        try db.close()
    }

    /// The same for a trigger whose handler owns an object that unregisters the trigger.
    func testAnUnregisteredTriggerIsFreedOutsideTheLock() throws {
        final class Model: @unchecked Sendable {
            let db: BlazeDBClient
            let freed: XCTestExpectation
            init(_ db: BlazeDBClient, _ freed: XCTestExpectation) { self.db = db; self.freed = freed }
            deinit { db.unregisterTrigger(name: "t"); freed.fulfill() }
        }
        nonisolated(unsafe) let db = try open()
        // The two kinds of triggers are kept in different lists.
        for kind in ["createTrigger", "onInsert"] {
            let freed = expectation(description: "the model is freed, \(kind)"), removed = expectation(description: "the trigger is removed, \(kind)")
            func useAModel() {
                let model = Model(db, freed)
                if kind == "onInsert" { db.onInsert(name: "t") { _, _, _ in _ = model } } else {
                    db.createTrigger(name: "t", event: .afterInsert) { _, _ in _ = model }
                }
            }
            useAModel()
            Thread.detachNewThread { db.unregisterTrigger(name: "t"); removed.fulfill() }
            wait(for: [freed, removed], timeout: 10)
        }
        try db.close()
    }
}
