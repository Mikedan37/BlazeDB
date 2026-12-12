//
//  RestoreFailurePreservesDatabaseTests.swift
//  BlazeDBTests
//
//  A failed restore must not delete the live database. `restore(from:)` used to
//  unlink the open files before copying the backup, so an unreadable backup
//  left the caller with neither database.
//

import XCTest
@testable import BlazeDBCore

final class RestoreFailurePreservesDatabaseTests: XCTestCase {
    private var tempDir: URL!
    private let password = "Restore-Failure-2026!"

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoreFailure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    func testUnreadableBackupLeavesLiveRecordsInPlace() throws {
        let databaseURL = tempDir.appendingPathComponent("live.blazedb")
        let db = try BlazeDBClient(name: "restore-failure", fileURL: databaseURL, password: password)
        defer { try? db.close() }

        let originalID = try db.insert(BlazeDataRecord(["name": .string("kept")]))
        try db.persist()

        let backupURL = tempDir.appendingPathComponent("backup.blazedb")
        _ = try db.backup(to: backupURL)
        let addedID = try db.insert(BlazeDataRecord(["name": .string("also-kept")]))
        try db.persist()

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: backupURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
        }

        XCTAssertThrowsError(try db.restore(from: backupURL))

        XCTAssertEqual(try db.fetch(id: originalID)?.storage["name"]?.stringValue, "kept")
        XCTAssertEqual(try db.fetch(id: addedID)?.storage["name"]?.stringValue, "also-kept")
        XCTAssertEqual(try db.count(), 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: databaseURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: databaseURL.deletingPathExtension().appendingPathExtension("meta").path))
    }

    func testSuccessfulRestoreStillReplacesLiveData() throws {
        let databaseURL = tempDir.appendingPathComponent("live.blazedb")
        let db = try BlazeDBClient(name: "restore-success", fileURL: databaseURL, password: password)
        defer { try? db.close() }

        _ = try db.insert(BlazeDataRecord(["name": .string("original")]))
        try db.persist()

        let backupURL = tempDir.appendingPathComponent("backup.blazedb")
        _ = try db.backup(to: backupURL)
        _ = try db.insert(BlazeDataRecord(["name": .string("newer")]))
        try db.persist()
        XCTAssertEqual(try db.count(), 2)

        try db.restore(from: backupURL)

        let names = try db.fetchAll().compactMap { $0.storage["name"]?.stringValue }
        XCTAssertEqual(names, ["original"])
    }
}
