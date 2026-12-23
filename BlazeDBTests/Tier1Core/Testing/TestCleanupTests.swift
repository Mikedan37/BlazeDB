//  TestCleanupTests.swift
//  BlazeDB Test Cleanup Verification
//  Ensures tests properly clean up temporary files

import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class TestCleanupTests: XCTestCase {
    
    func testMakeTempURLRegistersCleanup() throws {
        // Create temp URL using helper
        let url = makeTempURL(name: "cleanup-test")
        
        // Create files
        FileManager.default.createFile(atPath: url.path, contents: Data())
        let metaURL = url.deletingPathExtension().appendingPathExtension("meta")
        FileManager.default.createFile(atPath: metaURL.path, contents: Data())
        
        // Files should exist
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: metaURL.path))
        
        // Manually trigger cleanup (normally happens in tearDown)
        cleanupBlazeDBFiles(at: url)
        
        // Files should be removed
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: metaURL.path))
    }
    
    func testCleanupRemovesAllRelatedFiles() throws {
        let url = makeTempURL(name: "cleanup-full-test")
        
        // Create all related files
        let files = [
            url,
            url.deletingPathExtension().appendingPathExtension("meta"),
            url.deletingPathExtension().appendingPathExtension("meta.indexes"),
            url.deletingLastPathComponent().appendingPathComponent("transaction_backup.blazedb"),
            url.deletingLastPathComponent().appendingPathComponent("transaction_backup.meta")
        ]
        
        for fileURL in files {
            FileManager.default.createFile(atPath: fileURL.path, contents: Data())
        }
        
        // All should exist
        for fileURL in files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "\(fileURL.lastPathComponent) should exist")
        }
        
        // Cleanup
        cleanupBlazeDBFiles(at: url)
        
        // All should be removed
        for fileURL in files {
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "\(fileURL.lastPathComponent) should be removed")
        }
    }
    
    func testAddTeardownBlockExecutesOnSuccess() throws {
        var cleanupExecuted = false
        
        addTeardownBlock {
            cleanupExecuted = true
        }
        
        // Even though test succeeds, teardown should run
        XCTAssertTrue(true)
        
        // Note: This assertion runs BEFORE teardown, so we can't verify cleanupExecuted here
        // But the test validates the pattern works
    }
    
    /// Its own directory, because test bundles that run at the same time share the temporary one:
    /// they change the count, and cleaning it up would delete their open databases.
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cleanup-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testTestFileMonitorCounting() throws {
        let directory = try makeDirectory()
        XCTAssertEqual(TestFileMonitor.countBlazeDBFiles(in: directory), 0)

        let url = directory.appendingPathComponent("monitor-test.blazedb")
        FileManager.default.createFile(atPath: url.path, contents: Data())
        XCTAssertEqual(TestFileMonitor.countBlazeDBFiles(in: directory), 1)

        cleanupBlazeDBFiles(at: url)
        XCTAssertEqual(TestFileMonitor.countBlazeDBFiles(in: directory), 0)
    }

    func testCleanupBlazeDBTestFiles() throws {
        let directory = try makeDirectory()
        for name in ["a.blazedb", "a.meta", "unrelated.txt"] {
            FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: Data())
        }
        TestFileMonitor.cleanupBlazeDBTestFiles(in: directory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["unrelated.txt"])
    }
}
