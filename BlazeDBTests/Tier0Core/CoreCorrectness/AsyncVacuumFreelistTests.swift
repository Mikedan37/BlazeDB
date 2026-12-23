import Foundation
import XCTest
@testable import BlazeDBCore

/// Async vacuum rewrites live pages at low indexes. The saved layout must not
/// keep the pre-compaction freelist, or the next insert reuses a live page.
final class AsyncVacuumFreelistTests: XCTestCase {
    private let password = "AsyncVacuumFreelist-Test-2026!"
    private var databaseURL: URL!

    override func setUp() {
        super.setUp()
        databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AsyncVacuumFreelist-\(UUID().uuidString).blazedb")
    }

    override func tearDown() {
        if let databaseURL {
            let sidecarBase = databaseURL.deletingPathExtension()
            for ext in ["meta", "wal", "salt", "backup"] {
                try? FileManager.default.removeItem(at: sidecarBase.appendingPathExtension(ext))
            }
            try? FileManager.default.removeItem(at: databaseURL)
        }
        super.tearDown()
    }

    func testAsyncVacuumDoesNotOverwriteSurvivorsOnNextInsert() async throws {
        let db = try BlazeDBClient(name: "async-vacuum-freelist", fileURL: databaseURL, password: password)
        defer { try? db.close() }

        let keepA = try await db.insert(BlazeDataRecord(["marker": .string("keep-a")]))
        let dropped = try await db.insert(BlazeDataRecord(["marker": .string("drop")]))
        let keepB = try await db.insert(BlazeDataRecord(["marker": .string("keep-b")]))
        try await db.delete(id: dropped)
        try await db.persist()

        _ = try await db.vacuum()
        _ = try await db.insert(BlazeDataRecord(["marker": .string("after-vacuum")]))

        let markerA = try await marker(of: keepA, in: db)
        let markerB = try await marker(of: keepB, in: db)
        XCTAssertEqual(markerA, "keep-a", "Survivor keep-a was overwritten after vacuum")
        XCTAssertEqual(markerB, "keep-b", "Survivor keep-b was overwritten after vacuum")
    }

    func testAsyncVacuumRejectsWhenOneIsAlreadyRunning() throws {
        let db = try BlazeDBClient(name: "async-vacuum-busy", fileURL: databaseURL, password: password)
        defer { try? db.close() }
        _ = try db.insert(BlazeDataRecord(["marker": .string("row")]))

        db.vacuumLock.lock()
        db.isVacuuming = true
        db.vacuumLock.unlock()
        defer {
            db.vacuumLock.lock()
            db.isVacuuming = false
            db.vacuumLock.unlock()
        }

        let outcome = VacuumWaitBox()
        let finished = DispatchSemaphore(value: 0)
        Task {
            do {
                _ = try await db.vacuum()
                outcome.succeeded = true
            } catch {
                outcome.error = error
            }
            finished.signal()
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        guard let error = outcome.error as? BlazeDBError else {
            XCTFail("A second vacuum should fail while one is already running, got \(String(describing: outcome.error))")
            return
        }
        guard case .databaseLocked = error else {
            XCTFail("Expected databaseLocked, got \(error)")
            return
        }
    }

    func testAsyncVacuumWaitsForTheWriteLock() throws {
        let db = try BlazeDBClient(name: "async-vacuum-lock", fileURL: databaseURL, password: password)
        defer { try? db.close() }
        _ = try db.insert(BlazeDataRecord(["marker": .string("row")]))

        let outcome = VacuumWaitBox()
        let finished = DispatchSemaphore(value: 0)
        db.writeLock.lock()
        DispatchQueue.global().async {
            let taskDone = DispatchSemaphore(value: 0)
            Task {
                do {
                    _ = try await db.vacuum()
                    outcome.succeeded = true
                } catch {
                    outcome.error = error
                }
                taskDone.signal()
                finished.signal()
            }
            taskDone.wait()
        }

        XCTAssertEqual(
            finished.wait(timeout: .now() + 0.4),
            .timedOut,
            "Vacuum must wait while a writer holds writeLock"
        )
        XCTAssertFalse(db.isVacuuming)
        db.writeLock.unlock()
        XCTAssertEqual(finished.wait(timeout: .now() + 15), .success)
        XCTAssertNil(outcome.error)
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(try db.fetchAll().count, 1)
    }

    private final class VacuumWaitBox: @unchecked Sendable {
        var succeeded = false
        var error: Error?
    }

    private func marker(of id: UUID, in db: BlazeDBClient) async throws -> String? {
        guard let record = try await db.fetch(id: id) else { return nil }
        if case let .string(value)? = record.storage["marker"] {
            return value
        }
        return nil
    }
}
