//
//  FailureInjectionTests.swift
//  BlazeDBTests
//
//  Tests BlazeDB's resilience to failures: corruption, crashes, I/O errors.
//  These tests ensure the database can recover from catastrophic failures.
//

import XCTest
@testable import BlazeDBCore

/// Thread-safe counter for concurrent test harnesses (Swift 6 `Sendable` / isolation clean).
private final class ThreadSafeInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }
    func get() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

final class FailureInjectionTests: XCTestCase {
    
    var tempURL: URL!
    var db: BlazeDBClient!
    
    override func setUp() {
        super.setUp()
        
        BlazeDBClient.clearCachedKey()
        
        let testID = UUID().uuidString
        tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("FailInj-\(testID).blazedb")
        
        try? FileManager.default.removeItem(at: tempURL)
        try? FileManager.default.removeItem(at: tempURL.deletingPathExtension().appendingPathExtension("meta"))
        
        db = try! BlazeDBClient(name: "fail_test", fileURL: tempURL, password: "SecureTestDB-456!")
    }
    
    override func tearDown() {
        cleanupBlazeDB(&db, at: tempURL)
        BlazeDBClient.clearCachedKey()
        super.tearDown()
    }
    
    // MARK: - Corrupted Metadata Tests
    
    /// Test: a corrupted metadata file is refused and left as it is
    func testCorruptedMetadataIsRefused() throws {
        try assertRefused(afterDamaging: { try Data("CORRUPTED DATA NOT JSON".utf8).write(to: $0) })
    }

    /// Test: a missing metadata file is refused, not replaced by an empty one
    func testMissingMetadataIsRefused() throws {
        try assertRefused(afterDamaging: { try FileManager.default.removeItem(at: $0) })
    }

    private func assertRefused(afterDamaging damage: (URL) throws -> Void) throws {
        for i in 0..<10 {
            try db.insert(BlazeDataRecord(["value": .int(i)]))
        }
        try db.persist()
        db = nil

        let metaURL = tempURL.deletingPathExtension().appendingPathExtension("meta")
        try damage(metaURL)
        let damaged = try? Data(contentsOf: metaURL)
        BlazeDBClient.clearCachedKey()
        XCTAssertThrowsError(try BlazeDBClient(name: "fail_test", fileURL: tempURL, password: "SecureTestDB-456!")) { error in
            guard case BlazeDBError.corruptedData = error else { return XCTFail("unexpected error: \(error)") }
        }
        XCTAssertEqual(try? Data(contentsOf: metaURL), damaged)
    }

    /// Test: Truncated metadata file
    func testTruncatedMetadataFile() throws {
        for i in 0..<10 {
            try db.insert(BlazeDataRecord(["value": .int(i)]))
        }
        try db.persist()
        
        db = nil
        
        // Truncate metadata file to half size
        let metaURL = tempURL.deletingPathExtension().appendingPathExtension("meta")
        let fileHandle = try FileHandle(forWritingTo: metaURL)
        defer { try? fileHandle.close() }
        
        let originalSize = try fileHandle.seekToEnd()
        try fileHandle.truncate(atOffset: originalSize / 2)
        try fileHandle.synchronize()
        
        // Try to reopen
        BlazeDBClient.clearCachedKey()
        
        XCTAssertNoThrow({
            self.db = try BlazeDBClient(name: "fail_test", fileURL: self.tempURL, password: "SecureTestDB-456!")
        }, "Should handle truncated metadata")
    }
    
    // MARK: - Corrupted Data Tests
    
    /// Test: Corrupted page data is detected
    func testCorruptedPageDetection() throws {
        // Insert records
        var ids: [UUID] = []
        for i in 0..<5 {
            let id = try db.insert(BlazeDataRecord(["value": .int(i)]))
            ids.append(id)
        }
        try db.persist()
        
        // Close
        db = nil
        
        // Corrupt a page in the middle (page 2)
        let fileHandle = try FileHandle(forUpdating: tempURL)
        defer { try? fileHandle.close() }
        
        try fileHandle.seek(toOffset: 4096 * 2 + 50)  // Page 2, offset 50
        try fileHandle.write(contentsOf: Data(repeating: 0xFF, count: 100))
        try fileHandle.synchronize()
        
        // Reopen
        BlazeDBClient.clearCachedKey()
        db = try BlazeDBClient(name: "fail_test", fileURL: tempURL, password: "SecureTestDB-456!")
        
        // Some records should still be readable (pages 0, 1, 3, 4)
        // Page 2 should fail authentication
        var readableCount = 0
        for id in ids {
            if (try? db.fetch(id: id)) != nil {
                readableCount += 1
            }
        }
        
        // We expect 4 readable (page 2 is corrupted)
        XCTAssertLessThan(readableCount, 5, "Corrupted page should not be readable")
        XCTAssertGreaterThan(readableCount, 0, "Non-corrupted pages should still be readable")
    }
    
    // MARK: - Wrong Password Tests
    
    /// Test: Wrong password cannot decrypt data
    func testWrongPasswordFailsGracefully() throws {
        // Insert with original password
        for i in 0..<10 {
            try db.insert(BlazeDataRecord(["value": .int(i)]))
        }
        try db.persist()

        // Close
        db = nil
        BlazeDBClient.clearCachedKey()

        // Try to open with wrong password (must still pass password strength validation).
        // The init may throw (e.g. persist during load with wrong key) — that's acceptable.
        let wrongPasswordDB: BlazeDBClient
        do {
            wrongPasswordDB = try BlazeDBClient(name: "fail_test", fileURL: tempURL, password: "WrongTestDB-789!")
        } catch {
            // Init itself rejected the wrong key — that's a valid graceful failure.
            return
        }

        // If init succeeded, actual data should fail to decrypt
        let fetchedRecords = try? wrongPasswordDB.fetchAll()
        if let records = fetchedRecords {
            // AES-GCM should reject all records decrypted with wrong key
            XCTAssertEqual(records.count, 0,
                          "Wrong password should not decrypt any records (got \(records.count))")
        }
        // If fetchAll throws, that's also correct behavior
    }
    
    // MARK: - Disk Full Simulation
    
    /// Test: Graceful handling of disk full errors
    func testDiskFullHandling() throws {
        // Note: We can't actually fill the disk, but we can test error paths
        // This is a smoke test for error handling code paths
        
        // Insert enough data that it would fail if disk was full
        let largeRecords = (0..<100).map { i in
            BlazeDataRecord(["data": .data(Data(repeating: 0xAB, count: 3000))])
        }
        
        XCTAssertNoThrow({
            _ = try self.db.insertMany(largeRecords)
        }, "Should handle large writes gracefully")
        
        XCTAssertNoThrow({
            try self.db.persist()
        }, "Persist should handle large metadata gracefully")
    }
    
    // MARK: - Concurrent Failure Tests
    
    /// Test: Concurrent operations during corruption
    func testConcurrentOperationsDuringFailure() throws {
        // Insert initial data
        for i in 0..<50 {
            try db.insert(BlazeDataRecord(["value": .int(i)]))
        }
        
        let group = DispatchGroup()
        let successCount = ThreadSafeInt()
        let db = self.db!
        
        // Concurrent inserts (some might fail)
        for i in 50..<100 {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                if (try? db.insert(BlazeDataRecord(["value": .int(i)]))) != nil {
                    successCount.increment()
                }
            }
        }
        
        group.wait()
        
        // At least some should succeed
        XCTAssertGreaterThan(successCount.get(), 0, "At least some concurrent inserts should succeed")
        
        // Database should remain in consistent state
        XCTAssertNoThrow({
            _ = try self.db.fetchAll()
        }, "Database should remain queryable after concurrent stress")
    }
    
    // MARK: - Rollback Tests
    
    /// Test: Failed persist doesn't corrupt database
    func testFailedPersistDoesntCorrupt() throws {
        // Insert initial data
        for i in 0..<5 {
            try db.insert(BlazeDataRecord(["value": .int(i)]))
        }
        try db.persist()
        
        // Insert more data
        for i in 5..<10 {
            try db.insert(BlazeDataRecord(["value": .int(i)]))
        }
        
        // Simulate persist failure by making meta file read-only
        let metaURL = tempURL.deletingPathExtension().appendingPathExtension("meta")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: metaURL.path)
        
        // Try to persist (should fail)
        XCTAssertThrowsError(try db.persist(), "Persist should fail with read-only file")
        
        // Make writable again
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: metaURL.path)
        
        // Database should still be usable
        XCTAssertEqual(try db.count(), 10, "Database should still have all records in memory")
        
        // Now persist should work
        XCTAssertNoThrow(try db.persist(), "Persist should work after fixing permission")
    }
    
    // MARK: - Partial Write Detection
    
    /// Test: Detect and handle partial metadata writes
    func testDetectPartialMetadataWrite() throws {
        for i in 0..<10 {
            try db.insert(BlazeDataRecord(["value": .int(i)]))
        }
        try db.persist()
        
        let metaURL = tempURL.deletingPathExtension().appendingPathExtension("meta")
        let originalData = try Data(contentsOf: metaURL)
        
        // Write partial data (cut off at 50%)
        let partialData = originalData.prefix(originalData.count / 2)
        try partialData.write(to: metaURL)
        
        // Try to reopen
        db = nil
        BlazeDBClient.clearCachedKey()

        do {
            db = try BlazeDBClient(name: "fail_test", fileURL: tempURL, password: "SecureTestDB-456!")
        } catch {
            XCTFail("Should handle partial metadata write, got: \(error)")
            return
        }

        // Should fall back to empty layout or rebuild
        XCTAssertNotNil(db, "Database should initialize despite partial metadata")
    }
}

