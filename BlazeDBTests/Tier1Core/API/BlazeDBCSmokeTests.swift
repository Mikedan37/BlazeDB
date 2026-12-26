import Foundation
import XCTest
@testable import BlazeDBC
@testable import BlazeDBCore

private func openDatabase(at url: URL) throws -> OpaquePointer {
    try XCTUnwrap(blazedb_open(url.path, "DemoPass123!"), "blazedb_open should succeed")
}

private func putValue(_ db: OpaquePointer?, _ key: String, _ value: [UInt8]) -> Int32 {
    blazedb_put(db, key, value, value.count)
}

/// Calls blazedb_get with garbage in both out-parameters and checks that a failure clears them.
private func getValue(_ db: OpaquePointer?, _ key: String) -> (code: Int32, value: [UInt8]?) {
    var data = UnsafeMutableRawPointer(bitPattern: 0xBAD0)
    var length = 77
    let code = blazedb_get(db, key, &data, &length)
    guard code == 0 else {
        XCTAssertNil(data, "a failed get must clear the data pointer")
        XCTAssertEqual(length, 0, "a failed get must clear the length")
        return (code, nil)
    }
    defer { blazedb_free(data) }
    return (code, Array(UnsafeRawBufferPointer(start: data, count: length)))
}

private func deleteValue(_ db: OpaquePointer?, _ key: String) -> Int32 {
    blazedb_delete(db, key)
}

private func lastErrorMessage() -> String {
    String(cString: blazedb_last_error_message())
}

/// Checks that open returns NULL and reports `code` with a message, and returns the message.
@discardableResult
private func assertOpenFails(
    _ path: String?,
    password: String? = "DemoPass123!",
    code: Int32,
    _ cause: String,
    line: UInt = #line
) -> String {
    let db = blazedb_open(path, password)
    XCTAssertNil(db, "\(cause): open must return NULL", line: line)
    blazedb_close(db)

    let message = lastErrorMessage()
    XCTAssertEqual(blazedb_last_error(), code, "\(cause): \(message)", line: line)
    XCTAssertFalse(message.isEmpty, "\(cause): a failed open must have a message", line: line)
    if let password, !password.isEmpty {
        XCTAssertFalse(message.contains(password), "\(cause): the message must not contain the password", line: line)
    }
    return message
}

/// Exercises the stable C ABI via the Swift @_cdecl entry points.
final class BlazeDBCSmokeTests: NonCryptoKDFHarness {
    func testOpenPutGetFreeDeleteClose() throws {
        let url = makeTempURL(name: "c-abi-smoke")
        defer { cleanupBlazeDBFiles(at: url) }

        let path = url.path
        let password = "DemoPass123!"

        let db = path.withCString { pathC in
            password.withCString { passC in
                blazedb_open(pathC, passC)
            }
        }
        XCTAssertNotNil(db, "blazedb_open should succeed")
        defer { blazedb_close(db) }

        let key = "job:42"
        let payload = Array("hello-bytes".utf8)

        let putRC = key.withCString { keyC in
            payload.withUnsafeBytes { raw in
                blazedb_put(db, keyC, raw.baseAddress, payload.count)
            }
        }
        XCTAssertEqual(putRC, 0, "BLAZEDB_OK")

        // get → free → get → free
        for _ in 0..<2 {
            var data: UnsafeMutableRawPointer?
            var length = 0
            let getRC = key.withCString { keyC in
                blazedb_get(db, keyC, &data, &length)
            }
            XCTAssertEqual(getRC, 0)
            XCTAssertEqual(length, payload.count)
            XCTAssertNotNil(data)
            if let data {
                let bytes = Array(UnsafeBufferPointer(
                    start: data.assumingMemoryBound(to: UInt8.self),
                    count: length
                ))
                XCTAssertEqual(bytes, payload)
                blazedb_free(data)
            }
        }

        let delRC = key.withCString { keyC in blazedb_delete(db, keyC) }
        XCTAssertEqual(delRC, 0)

        var data: UnsafeMutableRawPointer?
        var length = 0
        let missingRC = key.withCString { keyC in
            blazedb_get(db, keyC, &data, &length)
        }
        XCTAssertEqual(missingRC, 1, "BLAZEDB_NOT_FOUND")
        XCTAssertNil(data)
        XCTAssertEqual(length, 0)
    }

    func testOpenRejectsNullAndEmptyPassword() {
        let url = makeTempURL(name: "c-abi-auth")
        defer { cleanupBlazeDBFiles(at: url) }
        let path = url.path

        XCTAssertNil(path.withCString { blazedb_open($0, nil) })
        XCTAssertNil(path.withCString { pathC in
            "".withCString { blazedb_open(pathC, $0) }
        })
    }

    // MARK: - Last open error

    /// A closed database with one value, alone in its directory.
    private func makeClosedDatabase(value: [UInt8] = [1]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("c-abi-last-error-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("app.blazedb")
        let db = try openDatabase(at: url)
        XCTAssertEqual(putValue(db, "key", value), 0)
        blazedb_close(db)
        return url
    }

    private func sidecar(_ ext: String, of url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension(ext)
    }

    func testLastErrorReportsWrongPassword() throws {
        let url = try makeClosedDatabase()
        assertOpenFails(url.path, password: "WrongPass456!", code: 5, "wrong password after a successful open")

        // As in a new process: the engine then finds a wrong password only through the catalog signature.
        BlazeDBClient.clearSessionKeys()
        let message = assertOpenFails(url.path, password: "WrongPass456!", code: 5, "wrong password on a first open")
        for cause in ["password", ".meta", ".salt"] {
            XCTAssertTrue(message.contains(cause), "the message must name every possible cause: \(message)")
        }
    }

    /// The same catalog with a signature that no key made.
    private func withOtherSignature(_ catalog: Data) throws -> Data {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: catalog) as? [String: Any])
        json["signature"] = Data(count: 32).base64EncodedString()
        return try JSONSerialization.data(withJSONObject: json)
    }

    func testLastErrorReportsDamagedAndMissingFiles() throws {
        // `damage` maps the file's content to its new content; nil removes the file.
        let cases: [(cause: String, ext: String, code: Int32, mention: String, damage: (Data) throws -> Data?)] = [
            ("garbage catalog", "meta", 3, "app.meta", { _ in Data("garbage".utf8) }),
            ("missing catalog", "meta", 3, "app.meta", { _ in nil }),
            ("altered catalog", "meta", 5, ".meta", withOtherSignature),
            ("altered salt", "salt", 5, ".salt", { Data($0.map { ~$0 }) }),
            ("missing salt", "salt", 5, ".salt", { _ in nil }),
            ("empty salt", "salt", 3, "app.salt", { _ in Data() }),
            ("missing data file", "blazedb", 3, "app.blazedb", { _ in nil }),
            ("damage in the middle of the write-ahead log", "wal", 3, "write-ahead log", { _ in
                Data(repeating: 0x5A, count: 64)
            })
        ]

        for (cause, ext, code, mention, damage) in cases {
            let url = try makeClosedDatabase()
            let file = sidecar(ext, of: url)
            if let content = try damage(Data(contentsOf: file)) {
                try content.write(to: file)
            } else {
                try FileManager.default.removeItem(at: file)
            }
            let message = assertOpenFails(url.path, code: code, cause)
            XCTAssertTrue(message.contains(mention), "\(cause): \(message)")
        }
    }

    /// Changes the catalog and signs it with the database's own key, or leaves it unsigned as BlazeDB 1.0 did.
    private func editCatalog(of url: URL, signed: Bool = true, _ edit: (inout StorageLayout) -> Void) throws {
        let meta = sidecar("meta", of: url)
        let db = try openDatabase(at: url)
        let call = try XCTUnwrap(beginCall(on: db))
        let key = call.client.encryptionKey
        let salt = call.client.kdfSalt
        call.callsInProgress.leave()
        blazedb_close(db)

        var layout = try StorageLayout.loadSecure(from: meta, signingKey: key, password: "DemoPass123!", salt: salt)
        edit(&layout)
        if signed {
            try layout.saveSecure(to: meta, signingKey: key)
        } else {
            try layout.save(to: meta)
        }
    }

    func testLastErrorReportsUnsupportedVersion() throws {
        for version in ["2.0.0", "unknown"] {
            let url = try makeClosedDatabase()
            try editCatalog(of: url) { $0.metaData["formatVersion"] = .string(version) }
            let message = assertOpenFails(url.path, code: 7, "format version \(version)")
            XCTAssertTrue(message.contains(version), "the message must name the version: \(message)")
        }
    }

    func testLastErrorReportsFailedReads() throws {
        for failure in [EIO, EACCES] {
            let url = try makeClosedDatabase()
            // Without its schema version the database is migrated, and that reads every record.
            try editCatalog(of: url) { $0.metaData["schemaVersion"] = nil }
            PageStore._setReadFailureForTests(failure)
            defer { PageStore._setReadFailureForTests(nil) }

            let message = assertOpenFails(url.path, code: 2, "errno \(failure) on a page read")
            XCTAssertTrue(message.contains("app.blazedb"), "the message must name the file: \(message)")
        }
    }

    /// Open compares an unsigned catalog with the pages before it accepts and signs it.
    func testLastErrorReportsFailedReadsForAnUnsignedCatalog() throws {
        for (listsRecord, failure) in [(true, EIO), (true, EACCES), (false, EIO), (false, EACCES)] {
            let cause = "errno \(failure), unsigned catalog that lists \(listsRecord ? "the" : "no") record"
            let url = try makeClosedDatabase()
            try editCatalog(of: url, signed: false) {
                if !listsRecord { $0.indexMap = [:] }
            }
            PageStore._setReadFailureForTests(failure)
            defer { PageStore._setReadFailureForTests(nil) }

            let message = assertOpenFails(url.path, code: 2, cause)
            XCTAssertTrue(message.contains("app.blazedb"), "\(cause): \(message)")

            // The failed open must not have changed the catalog.
            PageStore._setReadFailureForTests(nil)
            if listsRecord {
                let db = try openDatabase(at: url)
                XCTAssertEqual(getValue(db, "key").value, [1], cause)
                blazedb_close(db)
            } else {
                assertOpenFails(url.path, code: 3, "readable again, \(cause)")
            }
        }
    }

    func testGetReportsFailedReads() throws {
        let url = try makeClosedDatabase()
        for failure in [EIO, EACCES] {
            // A new handle has nothing cached, so get must read the page.
            let db = try openDatabase(at: url)
            defer { blazedb_close(db) }

            PageStore._setReadFailureForTests(failure)
            defer { PageStore._setReadFailureForTests(nil) }
            XCTAssertEqual(getValue(db, "key").code, 2, "errno \(failure): BLAZEDB_IO_ERROR")

            PageStore._setReadFailureForTests(nil)
            XCTAssertEqual(getValue(db, "key").value, [1], "get must work once the page can be read again")
        }
    }

    /// Inverts one byte of the data file, in which the first record starts at page 0.
    private func invertByte(at offset: Int, of url: URL) throws {
        var data = try Data(contentsOf: url)
        data[offset] ^= 0xFF
        try data.write(to: url)
    }

    func testGetPutAndDeleteReportAChangedPage() throws {
        let largeValue = [UInt8](repeating: 7, count: 5000) // needs one overflow page, which is page 1
        let cases: [(cause: String, value: [UInt8], offset: Int)] = [
            ("magic", [1], 0),
            ("length", [1], 8),
            ("nonce", [1], 9),
            ("tag", [1], 21),
            ("ciphertext", [1], 37),
            ("ciphertext of an overflow page", largeValue, 4096 + 44)
        ]

        for (cause, value, offset) in cases {
            let url = try makeClosedDatabase(value: value)
            try invertByte(at: offset, of: url)
            let db = try openDatabase(at: url)
            defer { blazedb_close(db) }

            XCTAssertEqual(getValue(db, "key").code, 3, "get, changed \(cause): BLAZEDB_CORRUPT")
            XCTAssertEqual(putValue(db, "key", [2]), 3, "put, changed \(cause): BLAZEDB_CORRUPT")
            XCTAssertEqual(deleteValue(db, "key"), 3, "delete, changed \(cause): BLAZEDB_CORRUPT")
        }
    }

    func testLastErrorReportsWrongPasswordDespiteAChangedPage() throws {
        let url = try makeClosedDatabase()
        try invertByte(at: 37, of: url)
        BlazeDBClient.clearSessionKeys() // as in a new process
        assertOpenFails(url.path, password: "WrongPass456!", code: 5, "wrong password for a database with a changed page")
    }

    func testGetReportsAnUnknownPageVersionAsAnInternalError() throws {
        let url = try makeClosedDatabase()
        try invertByte(at: 4, of: url) // 0x02 becomes 0xFD
        let db = try openDatabase(at: url)
        defer { blazedb_close(db) }

        // A newer release may have written the page, so the version does not prove damage.
        XCTAssertEqual(getValue(db, "key").code, 6, "BLAZEDB_INTERNAL_ERROR")
    }

    func testLastErrorReportsDatabaseInUse() throws {
        let url = try makeClosedDatabase()
        let db = try openDatabase(at: url)
        defer { blazedb_close(db) }

        let message = assertOpenFails(url.path, code: 2, "second open of an open database")
        XCTAssertTrue(message.contains("app.blazedb"), "the message must name the file: \(message)")
        XCTAssertEqual(getValue(db, "key").value, [1], "the first handle must keep working")
    }

    /// A directory in place of a file cannot be opened by any user, root included.
    func testLastErrorReportsDirectoryInPlaceOfAFile() throws {
        for ext in ["salt", "wal"] {
            let url = try makeClosedDatabase()
            let file = sidecar(ext, of: url)
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)

            let message = assertOpenFails(url.path, code: 2, "a directory in place of .\(ext)")
            XCTAssertTrue(message.contains("app.\(ext)"), "the message must name the file: \(message)")
            XCTAssertTrue(message.contains("Is a directory"), "the message must give the reason: \(message)")
        }
    }

    func testLastErrorReportsUnreadableFiles() throws {
        for ext in ["meta", "blazedb"] {
            let url = try makeClosedDatabase()
            let file = sidecar(ext, of: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
            try XCTSkipIf((try? Data(contentsOf: file)) != nil, "file permissions do not apply to this user")

            let message = assertOpenFails(url.path, code: 2, "unreadable .\(ext)")
            XCTAssertTrue(message.contains("app.\(ext)"), "the message must name the file: \(message)")
        }
    }

    func testLastErrorReportsInvalidArguments() throws {
        let path = try makeClosedDatabase().path
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        let missingParent = directory.path + "/missing/app.blazedb"
        let dotDotPath = directory.path + "/../\(directory.lastPathComponent)/app.blazedb"
        let password = "DemoPass123!"
        BlazeDBClient.clearSessionKeys() // with a session, a weak password is only a wrong one

        // Every code is 4, so no two neighbours share a mention: an open that records nothing must fail its row.
        let cases: [(cause: String, path: String?, password: String?, mention: String)] = [
            ("NULL path", nil, password, "path is NULL"),
            ("NULL password", path, nil, "password is NULL"),
            ("empty path", "", password, "path is NULL"),
            ("empty password", path, "", "password is NULL"),
            ("missing parent directory", missingParent, password, "Parent directory does not exist"),
            ("absolute path with '..' to an existing database", dotDotPath, password, "path traversal"),
            ("weak password", path, "short1", "Password rejected")
        ]

        for (cause, path, password, mention) in cases {
            let message = assertOpenFails(path, password: password, code: 4, cause)
            XCTAssertTrue(message.contains(mention), "\(cause): \(message)")
        }
    }

    func testOnlyOpenChangesTheLastError() throws {
        let url = try makeClosedDatabase()
        let db = try openDatabase(at: url)
        XCTAssertEqual(putValue(db, "", [1]), 4, "BLAZEDB_INVALID_ARGUMENT")
        XCTAssertEqual(blazedb_last_error(), 0, "a failed put must not set the last error")
        XCTAssertEqual(lastErrorMessage(), "")

        let message = assertOpenFails(url.path, code: 2, "second open of an open database")
        let pointer = blazedb_last_error_message()
        XCTAssertEqual(putValue(db, "other", [2]), 0)
        XCTAssertEqual(putValue(db, "", [2]), 4)
        XCTAssertEqual(getValue(db, "missing").code, 1)
        XCTAssertEqual(deleteValue(db, ""), 4)
        XCTAssertEqual(deleteValue(db, "other"), 0)
        blazedb_close(db)
        XCTAssertEqual(putValue(db, "key", [2]), 4)
        XCTAssertEqual(blazedb_last_error(), 2, "only open may change the last error")
        XCTAssertEqual(blazedb_last_error_message(), pointer)
        XCTAssertEqual(String(cString: pointer), message, "the message must stay valid until the next open")

        let reopened = try openDatabase(at: url)
        defer { blazedb_close(reopened) }
        XCTAssertEqual(blazedb_last_error(), 0, "a successful open must reset the last error")
        XCTAssertEqual(lastErrorMessage(), "")
    }

    func testLastErrorIsPerThread() throws {
        let url = try makeClosedDatabase()
        let db = try openDatabase(at: url)
        defer { blazedb_close(db) }
        let message = assertOpenFails(url.path, code: 2, "second open of an open database")

        let finished = DispatchGroup()
        finished.enter()
        Thread.detachNewThread {
            defer { finished.leave() }
            XCTAssertEqual(blazedb_last_error(), 0, "a new thread has not opened anything")
            XCTAssertEqual(lastErrorMessage(), "")
            assertOpenFails(nil, code: 4, "NULL path on another thread")
        }
        finished.wait()

        XCTAssertEqual(blazedb_last_error(), 2, "another thread's open must not change this thread's error")
        XCTAssertEqual(lastErrorMessage(), message)
    }

    // MARK: - Handle lifetime

    func testHandlesAreNeverReused() throws {
        let url = makeTempURL(name: "c-abi-handles")
        var handles: [UInt] = []

        for _ in 0..<8 {
            let db = try openDatabase(at: url)
            handles.append(UInt(bitPattern: db))
            blazedb_close(db)
        }

        XCTAssertEqual(Set(handles).count, handles.count, "a closed handle's value must not be issued again")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(handles.min()), 4096, "handles must stay out of the first page")
    }

    func testConcurrentOpensGiveDistinctUsableHandles() {
        let lock = NSLock()
        nonisolated(unsafe) var handles: [UInt] = [] // guarded by lock
        let finished = DispatchGroup()

        for index in 0..<8 {
            let path = makeTempURL(name: "c-abi-concurrent-open-\(index)").path
            finished.enter()
            Thread.detachNewThread {
                defer { finished.leave() }
                guard let db = blazedb_open(path, "DemoPass123!") else {
                    return XCTFail("blazedb_open should succeed")
                }
                lock.lock()
                defer { lock.unlock() }
                handles.append(UInt(bitPattern: db))
            }
        }
        finished.wait()

        XCTAssertEqual(handles.count, 8)
        XCTAssertEqual(Set(handles).count, handles.count, "two open databases must not share a handle")
        let databases = handles.map { OpaquePointer(bitPattern: $0) }
        for (index, db) in databases.enumerated() {
            XCTAssertEqual(putValue(db, "key", [UInt8(index)]), 0)
        }
        for (index, db) in databases.enumerated() {
            XCTAssertEqual(getValue(db, "key").value, [UInt8(index)])
            blazedb_close(db)
        }
    }

    func testSecondCloseDoesNothing() throws {
        let url = makeTempURL(name: "c-abi-double-close")
        let payload = Array("kept".utf8)

        let db = try openDatabase(at: url)
        XCTAssertEqual(putValue(db, "key", payload), 0)
        blazedb_close(db)
        blazedb_close(db)

        let reopened = try openDatabase(at: url)
        defer { blazedb_close(reopened) }
        XCTAssertEqual(getValue(reopened, "key").value, payload)
    }

    func testCallsAfterCloseReturnInvalidArgument() throws {
        let db = try openDatabase(at: makeTempURL(name: "c-abi-closed"))
        XCTAssertEqual(putValue(db, "key", [1, 2, 3]), 0)
        blazedb_close(db)

        XCTAssertEqual(putValue(db, "key", [4]), 4, "BLAZEDB_INVALID_ARGUMENT")
        XCTAssertEqual(getValue(db, "key").code, 4)
        XCTAssertEqual(deleteValue(db, "key"), 4)
    }

    #if os(Linux)
    /// Touching freed memory kills the process, so run these tests in a child and assert on how it ends.
    func testUseAfterCloseAndSecondCloseDoNotCrash() throws {
        for name in ["testCallsAfterCloseReturnInvalidArgument", "testSecondCloseDoesNothing"] {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0])
            child.arguments = ["BlazeDB_Tier1.BlazeDBCSmokeTests/\(name)"]
            let output = Pipe()
            child.standardOutput = output
            try child.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            child.waitUntilExit()

            XCTAssertEqual(child.terminationStatus, 0, "\(name) must not crash or fail")
            XCTAssertTrue(text.contains("Executed 1 test, with 0 failures"), "\(name) must run and pass")
        }
    }
    #endif

    func testStaleHandleDoesNotReachANewDatabase() throws {
        let payload = Array("belongs to the open database".utf8)
        let stale = try openDatabase(at: makeTempURL(name: "c-abi-stale"))
        blazedb_close(stale)

        let db = try openDatabase(at: makeTempURL(name: "c-abi-live"))
        defer { blazedb_close(db) }
        XCTAssertEqual(putValue(db, "key", payload), 0)

        XCTAssertEqual(putValue(stale, "key", [0]), 4, "BLAZEDB_INVALID_ARGUMENT")
        XCTAssertEqual(deleteValue(stale, "key"), 4)
        blazedb_close(stale)

        XCTAssertEqual(getValue(db, "key").value, payload)
        XCTAssertEqual(putValue(db, "other", payload), 0)
    }

    func testNeverIssuedHandlesAreRejected() {
        let allocation = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 16)
        allocation.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
        defer { allocation.deallocate() }

        for handle in [OpaquePointer(bitPattern: 1), OpaquePointer(allocation)] {
            XCTAssertEqual(putValue(handle, "key", [1]), 4, "BLAZEDB_INVALID_ARGUMENT")
            XCTAssertEqual(getValue(handle, "key").code, 4)
            XCTAssertEqual(deleteValue(handle, "key"), 4)
            blazedb_close(handle)
        }
    }

    func testCloseClosesAndReleasesTheClient() throws {
        let db = try openDatabase(at: makeTempURL(name: "c-abi-release"))
        weak var releasedClient: BlazeDBClient?

        do {
            let call = try XCTUnwrap(beginCall(on: db))
            let client = call.client
            call.callsInProgress.leave()
            releasedClient = client
            XCTAssertFalse(client.isClosed)
            blazedb_close(db)
            XCTAssertTrue(client.isClosed)
        }

        XCTAssertNil(releasedClient, "nothing may keep the client alive after close")
    }

    func testCloseWaitsForCallsInProgress() throws {
        let payload = Array("still readable".utf8)
        let db = try openDatabase(at: makeTempURL(name: "c-abi-close-waits"))
        XCTAssertEqual(putValue(db, "key", payload), 0)
        let handle = UInt(bitPattern: db) // OpaquePointer is not Sendable

        let call = try XCTUnwrap(beginCall(on: db))
        let closeReturned = DispatchGroup()
        closeReturned.enter()
        Thread.detachNewThread {
            blazedb_close(OpaquePointer(bitPattern: handle))
            closeReturned.leave()
        }

        let deadline = Date(timeIntervalSinceNow: 30)
        while getValue(db, "key").code == 0, Date() < deadline {}
        XCTAssertEqual(getValue(db, "key").code, 4, "close must reject new calls while it waits")

        XCTAssertEqual(closeReturned.wait(timeout: .now() + 1), .timedOut, "close must wait for the call")
        XCTAssertFalse(call.client.isClosed)
        XCTAssertEqual(try call.client.get(key: "key"), Data(payload))

        call.callsInProgress.leave()
        XCTAssertEqual(closeReturned.wait(timeout: .now() + 30), .success)
        XCTAssertTrue(call.client.isClosed)
    }

    func testPutGetAndDeleteStayInProgressUntilTheEngineIsDone() throws {
        let operations: [(name: String, run: @Sendable (OpaquePointer?) -> Int32)] = [
            ("put", { putValue($0, "key", [2]) }),
            ("get", { getValue($0, "key").code }),
            ("delete", { deleteValue($0, "key") })
        ]

        for (name, run) in operations {
            let db = try openDatabase(at: makeTempURL(name: "c-abi-in-progress-\(name)"))
            XCTAssertEqual(putValue(db, "key", [1]), 0)
            let handle = UInt(bitPattern: db) // OpaquePointer is not Sendable
            let box = try XCTUnwrap(beginCall(on: db))
            box.callsInProgress.leave()

            // Every call reads through this queue first, so the block stops it inside the engine.
            let engineHeld = DispatchSemaphore(value: 0)
            let releaseEngine = DispatchSemaphore(value: 0)
            box.client.collection.queue.async(flags: .barrier) {
                engineHeld.signal()
                releaseEngine.wait()
            }
            engineHeld.wait()

            let callReturned = DispatchGroup()
            callReturned.enter()
            Thread.detachNewThread {
                XCTAssertEqual(run(OpaquePointer(bitPattern: handle)), 0, "\(name) must complete normally")
                callReturned.leave()
            }
            let deadline = Date(timeIntervalSinceNow: 30)
            while Date() < deadline, box.callsInProgress.wait(timeout: .now()) == .success {}

            let closeReturned = DispatchGroup()
            closeReturned.enter()
            Thread.detachNewThread {
                blazedb_close(OpaquePointer(bitPattern: handle))
                closeReturned.leave()
            }
            while Date() < deadline, let probe = beginCall(on: db) {
                probe.callsInProgress.leave()
            }

            // The count itself: the held engine would block a close that did not wait for the call.
            XCTAssertEqual(box.callsInProgress.wait(timeout: .now() + 0.5), .timedOut, "\(name) must stay counted")
            XCTAssertEqual(closeReturned.wait(timeout: .now()), .timedOut, "close must wait for \(name)")
            XCTAssertFalse(box.client.isClosed)

            releaseEngine.signal()
            XCTAssertEqual(callReturned.wait(timeout: .now() + 30), .success)
            XCTAssertEqual(closeReturned.wait(timeout: .now() + 30), .success)
            XCTAssertTrue(box.client.isClosed)
        }
    }

    func testCloseRacingPutAndGet() throws {
        let payload = Array("racing-bytes".utf8)

        for _ in 0..<5 {
            let db = try openDatabase(at: makeTempURL(name: "c-abi-race"))
            XCTAssertEqual(putValue(db, "key", payload), 0)
            let handle = UInt(bitPattern: db) // OpaquePointer is not Sendable

            let started = DispatchGroup()
            let finished = DispatchGroup()
            for worker in 0..<4 {
                started.enter()
                finished.enter()
                Thread.detachNewThread {
                    defer { finished.leave() }
                    let db = OpaquePointer(bitPattern: handle)

                    func callOnce() -> Int32 {
                        guard worker.isMultiple(of: 2) else { return putValue(db, "key", payload) }
                        let (code, value) = getValue(db, "key")
                        if code == 0 {
                            XCTAssertEqual(value, payload)
                        }
                        return code
                    }

                    XCTAssertEqual(callOnce(), 0, "the handle is still open")
                    started.leave()

                    // Reached only if close never rejects new calls; it would wait for these workers forever.
                    let deadline = Date(timeIntervalSinceNow: 20)
                    var code: Int32 = 0
                    while code == 0, Date() < deadline {
                        code = callOnce()
                    }
                    XCTAssertEqual(code, 4, "close must reject new calls, and nothing else may fail a call")
                }
            }

            started.wait()
            for _ in 0..<2 {
                finished.enter()
                Thread.detachNewThread {
                    blazedb_close(OpaquePointer(bitPattern: handle))
                    finished.leave()
                }
            }
            finished.wait()

            XCTAssertEqual(getValue(db, "key").code, 4, "BLAZEDB_INVALID_ARGUMENT")
        }
    }
}
