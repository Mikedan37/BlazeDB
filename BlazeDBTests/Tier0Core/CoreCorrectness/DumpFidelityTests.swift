import XCTest
@testable import BlazeDBCore

/// A dump is a backup: it must restore, bring back the same values, and never leave out a record silently.
final class DumpFidelityTests: XCTestCase {
    private let password = "DumpFidelity-2026!"
    private var dir: URL!
    private var dump: URL { dir.appendingPathComponent("backup.blazedump") }

    override func setUpWithError() throws {
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        BlazeDBClient.clearCachedKey()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dump-fidelity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
        BlazeDBClient.clearCachedKey()
        try? FileManager.default.removeItem(at: dir)
    }

    private func open(_ name: String) throws -> BlazeDBClient {
        try BlazeDBClient(name: name, fileURL: dir.appendingPathComponent("\(name).blazedb"), password: password)
    }

    private func restored(_ records: [BlazeDataRecord]) throws -> [BlazeDataRecord] {
        let source = try open("source")
        let ids = try source.insertMany(records)
        try source.export(to: dump)
        try source.close()
        let target = try open("target")
        try BlazeDBImporter.restore(from: dump, to: target)
        try target.close()
        let reopened = try open("target")
        defer { try? reopened.close() }
        return try ids.map { try XCTUnwrap(reopened.fetch(id: $0)) }
    }

    /// Dumps write a UUID or a date in one spelling, so text in any other spelling stays text.
    func testTextThatLooksLikeAUUIDOrADateComesBackUnchanged() throws {
        let texts = [
            "550e8400-e29b-41d4-a716-446655440000", "550e8400-E29B-41D4-A716-446655440000",
            "2026-12-24T10:00:00+02:00", "2026-12-24T10:00:00+00:00", "2026-12-24T10:00:00.123Z", "2026-12-24T10:00:00z",
            "2026-1-2T3:4:5Z", "26-12-24T10:00:00Z", "202-12-24T10:00:00+02:00", "2026-02-30T10:00:00Z", "2026-12-24T24:00:00Z",
            "2026-12-24", "plain", "", "YQ==", "42", "1e5", "true", "null", "e\u{301}", "\u{E9}"
        ]
        let fields: [String: BlazeDocumentField] = [
            "list": .array(texts.map { .string($0) }),
            "nested": .dictionary(["inner": .string(texts[0]), "deeper": .dictionary(["when": .string(texts[2])])])
        ].merging(texts.enumerated().map { ("text\($0.offset)", .string($0.element)) }) { first, _ in first }
        let record = try XCTUnwrap(restored([BlazeDataRecord(fields)]).first)
        for (name, value) in fields {
            XCTAssertEqual(record.storage[name], value, name)
            if case .string(let text) = value { XCTAssertEqual(record.storage[name]?.stringValue.map { Array($0.utf8) }, Array(text.utf8), name) }
        }
    }

    func testOtherValuesComeBackUnchanged() throws {
        let fields: [String: BlazeDocumentField] = [
            "uuid": .uuid(UUID()), "date": .date(Date(timeIntervalSince1970: 1_800_000_000)), "farDate": .date(Date(timeIntervalSince1970: 317_000_000_000)),
            "bytes": .data(Data([0, 255])), "noBytes": .data(Data()), "min": .int(.min), "max": .int(.max), "pi": .double(3.14159265358979),
            "big": .double(1e300), "null": .null, "bool": .bool(true), "vector": .vector([0.5, -2, 1_048_576]),
            "ids": .array([.int(1_703_371_234_567), .int(16_777_217)]), "prices": .array([.double(3.14159265358979), .int(2)]),
            "large": .array([.int(9_007_199_254_740_993)]), "most": .array([.int(.max)]), "small": .array([.int(3_000_001)]), "none": .array([]),
            // An app's own dictionary that looks like the tag for binary values.
            "tagLike": .dictionary(["_blazeType": .string("data"), "_blazeValue": .string("hi there")])
        ]
        let record = try XCTUnwrap(restored([BlazeDataRecord(fields)]).first)
        for (name, value) in fields { XCTAssertEqual(record.storage[name], value, name) }
    }

    /// The database keeps about 6 digits. A dump written before the first reopen must not hold more.
    func testNewVectorIsDumpedAsItIsStored() throws {
        let record = try XCTUnwrap(restored([BlazeDataRecord(["v": .vector([0.1, 0.2])])]).first)
        XCTAssertEqual(record.storage["v"], .vector([0.1, 0.2].map(VectorComponent.stored)))
    }

    struct DumpedOrder: BlazeStorable, Equatable {
        var id = UUID(), customer = UUID(), note = "550e8400-e29b-41d4-a716-446655440000", upper = "550E8400-E29B-41D4-A716-446655440000"
        var due = Date(timeIntervalSince1970: 1_800_000_000), dueText = "2026-12-24T10:00:00Z", optional: String?
        var stamps = [1_703_371_234_567, 16_777_217], prices = [3.14159265358979, 2.0], tags: [String] = [], small = [1, 2], bytes = Data([1, 2])
    }

    func testTypedValuesComeBackUnchanged() throws {
        let order = DumpedOrder()
        let source = try open("source")
        try source.insert(order)
        try source.export(to: dump)
        try source.close()
        let target = try open("target")
        defer { try? target.close() }
        try BlazeDBImporter.restore(from: dump, to: target)
        XCTAssertEqual(try target.fetchAll(DumpedOrder.self), [order])
    }

    /// Queries compare stored values, so a restored row has to hold text where a new one does.
    func testQueriesFindRestoredTypedRows() throws {
        let source = try open("source"), day = 86_400.0, start = Date(timeIntervalSince1970: 1_800_000_000)
        for n in 0..<4 { try source.insert(DumpedOrder(due: start + Double(n) * day)) }
        try source.export(to: dump)
        let target = try open("target")
        try BlazeDBImporter.restore(from: dump, to: target)
        for db in [source, target] {
            try db.insert(DumpedOrder(due: start + 4 * day))
            XCTAssertEqual(try db.query(DumpedOrder.self).where(\.upper, equals: DumpedOrder().upper).all().count, 5, db.name)
            XCTAssertEqual(try db.query(DumpedOrder.self).where(\.due, greaterThan: start + day).all().count, 3, db.name)
            let rows: [BlazeDataRecord] = try db.query().orderBy("due", descending: true).execute().records
            let days: [Date?] = rows.map { $0.storage["due"]?.dateValue }
            let expected: [Date?] = [4, 3, 2, 1, 0].map { start + $0 * day }
            XCTAssertEqual(days, expected, db.name)
            try db.close()
        }
    }

    /// A number out of range cannot be decoded. Skipping it would hide it, and retrying it never ended.
    func testValueThatCannotBeDecodedIsRefused() throws {
        let documents = [
            "[1e999]", "[1, [2, 1e999]]", "{\"a\": 1, \"b\": {\"c\": 1e999}}",
            "[{\"_blazeType\": \"data\", \"_blazeValue\": \"hi there\"}]"
        ]
        for json in documents {
            XCTAssertThrowsError(try JSONDecoder().decode(BlazeDocumentField.self, from: Data(json.utf8)), json)
        }
    }

    func testExportWritesToTheTargetOfALink() throws {
        let db = try open("source"), link = dir.appendingPathComponent("latest.blazedump")
        defer { try? db.close() }
        try Data("old".utf8).write(to: dump)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dump)
        try db.insert(BlazeDataRecord(["n": .int(1)]))
        try db.export(to: link)
        XCTAssertEqual(try DatabaseDump.decodeAndVerify(Data(contentsOf: dump)).records.count, 1)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), dump.path)
    }

    /// Encoding these values again gives other bytes than 1e+16 and -0.
    func testDumpIsRecognizedByItsOwnBytes() throws {
        let record = try XCTUnwrap(restored([BlazeDataRecord(["n": .double(1e16), "zero": .double(-0.0)])]).first)
        XCTAssertEqual(record.storage["n"]?.doubleValue, 1e16)
        XCTAssertEqual(record.storage["zero"]?.doubleValue, 0)
    }

    func testDumpOfANewerFormatSaysSo() throws {
        let newer = try currentDump().replacingOccurrences(of: "\"formatVersion\":1", with: "\"formatVersion\":7")
        XCTAssertThrowsError(try DatabaseDump.decodeAndVerify(Data(newer.utf8))) { XCTAssertTrue("\($0)".contains("format version 7"), "\($0)") }
    }

    /// The decoder reads the first of two lists. Only one of them would be covered by the hash.
    func testSecondListOfRecordsIsRefused() throws {
        for original in [Self.dumpOf282, try currentDump()] {
            let start = try XCTUnwrap(original.range(of: ",\"records\":"))
            let before = String(original[..<start.lowerBound]), after = String(original[start.lowerBound...])
            let edited = String(original[start.upperBound...].dropLast()).replacingOccurrences(of: "plain", with: "HACKED")
            for key in [",\"records\": ", ",\"rec\\u006frds\":"] {
                let changed: String = before + key + edited + after
                XCTAssertThrowsError(try DatabaseDump.decodeAndVerify(Data(changed.utf8)), key)
            }
        }
    }

    func testFailedExportKeepsTheEarlierDump() throws {
        let db = try open("source")
        defer { try? db.close() }
        try db.insert(BlazeDataRecord(["n": .int(1)]))
        try db.export(to: dump)
        let before = try Data(contentsOf: dump)
        // The file can be written, but nothing new can be put next to it.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        try db.insert(BlazeDataRecord(["n": .int(2)]))
        XCTAssertThrowsError(try db.export(to: dump))
        XCTAssertEqual(try Data(contentsOf: dump), before)
    }

    func testChangedDumpIsStillRefused() throws {
        for original in [Self.dumpOf282, try currentDump()] {
            for (old, new) in [("plain", "plaim"), ("446655440000", "446655440001"), ("\"recordCount\":2", "\"recordCount\":3"), ("\"databaseName\":\"old\"", "\"databaseName\":\"odd\"")] {
                let changed = original.replacingOccurrences(of: old, with: new)
                XCTAssertNotEqual(changed, original, old)
                XCTAssertThrowsError(try DatabaseDump.decodeAndVerify(Data(changed.utf8)), old)
            }
        }
    }

    private func currentDump() throws -> String {
        let db = try open("old")
        defer { try? db.close() }
        try db.insert(BlazeDataRecord(["name": .string("plain"), "ref": .string("x-446655440000")]))
        try db.insert(BlazeDataRecord(["ref": .string("550e8400-e29b-41d4-a716-446655440000")]))
        try db.export(to: dump)
        return String(decoding: try Data(contentsOf: dump), as: UTF8.self)
    }

    // MARK: - A dump written by 2.8.2

    /// Written by the released 2.8.2, which cannot restore it itself: "Header hash mismatch".
    private static let dumpOf282 = #"""
    {"header":{"databaseId":"44988214-C893-4E55-B70E-3FFEABACED40","databaseName":"old","exportedAt":"2026-12-24T05:30:05Z","formatVersion":1,"schemaVersion":{"major":0,"minor":0},"toolVersion":"BlazeDB-1.0"},"manifest":{"combinedHash":"039493d9aa2b2434fff210cbb3895338129f9144ef1db431e9f5fb279146b79b","headerHash":"6a7d806d43e6577fc1312a72c921a24e139fdd2e09f3ce92f36107fe8edbb458","payloadHash":"72fc312dc5b2d97d83a2a393104cd28cb3377742ad1d24eeae216ecf620f42e0","payloadSize":381,"recordCount":2},"records":[{"storage":{"_blazeKind":"_kv","_kvKey":"job:42","_kvValue":"AQID+g==","createdAt":"2026-12-24T05:30:05Z","id":"DF66D774-8717-A3C6-7568-0FC821B37A23","project":"Default"}},{"storage":{"createdAt":"2026-12-24T05:30:05Z","id":"F42DE29E-D485-416F-8D18-4BF1F48BBCA7","name":"plain","project":"Default","ref":"550e8400-e29b-41d4-a716-446655440000","when":"2026-12-24T10:00:00+02:00"}}]}
    """#

    func testDumpOf282CanBeRestored() throws {
        try Data(Self.dumpOf282.utf8).write(to: dump)
        let target = try open("target")
        defer { try? target.close() }
        try BlazeDBImporter.restore(from: dump, to: target)
        XCTAssertEqual(try target.get(key: "job:42"), Data([1, 2, 3, 250]), "the bytes were stored as base64 text")

        let id = try XCTUnwrap(UUID(uuidString: "F42DE29E-D485-416F-8D18-4BF1F48BBCA7"))
        let record = try XCTUnwrap(target.fetch(id: id))
        XCTAssertEqual(record.storage["name"], .string("plain"))
        XCTAssertEqual(record.storage["ref"], .string("550e8400-e29b-41d4-a716-446655440000"))
        XCTAssertEqual(record.storage["when"], .string("2026-12-24T10:00:00+02:00"))

        try target.put(key: "job:42", value: Data([9]))
        XCTAssertEqual(try target.get(key: "job:42"), Data([9]))
    }

    // MARK: - Damaged records

    func testExportStopsAtADamagedRecordButNotAtADeletedOne() async throws {
        let url = dir.appendingPathComponent("source.blazedb")
        let pages = try makeSource()
        try patch(url, page: pages[1], with: Data(repeating: 0, count: 4096))
        try exportExpecting(4)
        try patch(url, page: pages[2], at: 60, with: Data(repeating: 0xAB, count: 16))
        try exportExpecting(nil)

        let db = try open("source")
        for format in [ExportFormat.json, .cbor] {
            do {
                _ = try await db.export(format: format)
                XCTFail("\(format) left out a damaged record")
            } catch BlazeDBError.corruptedData {}
            do {
                _ = try await db.export(where: { _ in true }, format: format)
                XCTFail("\(format) with a filter left out a damaged record")
            } catch BlazeDBError.corruptedData {}
        }
        do {
            _ = try await db.incrementalBackup(to: dir.appendingPathComponent("incremental.json"), since: .distantPast)
            XCTFail("an incremental backup left out a damaged record")
        } catch BlazeDBError.corruptedData {}
        try await db.close()
    }

    func testIncrementalBackupHoldsNewAndChangedRecords() async throws {
        for mvcc in [false, true] {
            let db = try open("incremental-\(mvcc)")
            db.setMVCCEnabled(mvcc)
            let old = Date(timeIntervalSince1970: 1_600_000_000)
            // Two unchanged and two changed records, with the field that BlazeDB sets and with an app's own one.
            let ids = try Self.insertAll(db, ["createdAt", "createdAt", "created_at", "created_at"].map { BlazeDataRecord([$0: .date(old)]) })
            for index in [1, 3] { try Self.setNumber(db, ids[index], 10) }
            _ = try Self.insertAll(db, [BlazeDataRecord(["n": .int(3)])])
            let stats = try await db.incrementalBackup(to: dump, since: Date(timeIntervalSince1970: 1_700_000_000))
            XCTAssertEqual(stats.recordCount, 3, "mvcc=\(mvcc)")
            // A typed model stores its own date as text.
            try Self.insertTyped(db, DumpedNote(createdAt: Date()))
            let withTyped = try await db.incrementalBackup(to: dump, since: Date(timeIntervalSince1970: 1_700_000_000))
            XCTAssertEqual(withTyped.recordCount, 4, "typed, mvcc=\(mvcc)")
            try await db.close()
        }
    }

    struct DumpedNote: BlazeStorable { var id = UUID(); var createdAt: Date }

    // Synchronous, because these have asynchronous variants too.
    private static func insertTyped(_ db: BlazeDBClient, _ note: DumpedNote) throws { try db.insert(note) }
    private static func insertAll(_ db: BlazeDBClient, _ records: [BlazeDataRecord]) throws -> [UUID] { try db.insertMany(records) }
    private static func setNumber(_ db: BlazeDBClient, _ id: UUID, _ n: Int) throws { try db.updateFields(id: id, fields: ["n": .int(n)]) }

    private func makeSource() throws -> [Int] {
        let db = try open("source")
        let ids = try db.insertMany((0..<5).map { BlazeDataRecord(["n": .int($0)]) })
        try db.persist()
        let pages = ids.compactMap { db.collection.indexMap[$0]?.first }
        try db.close()
        return pages
    }

    /// - Parameter count: The records the dump must hold, or nil if the export must fail.
    private func exportExpecting(_ count: Int?, file: StaticString = #filePath, line: UInt = #line) throws {
        let db = try open("source")
        defer { try? db.close() }
        guard let count else {
            XCTAssertThrowsError(try db.export(to: dump), file: file, line: line)
            return
        }
        try db.export(to: dump)
        XCTAssertEqual(try DatabaseDump.decodeAndVerify(Data(contentsOf: dump)).records.count, count, file: file, line: line)
    }

    private func patch(_ url: URL, page: Int, at offset: Int = 0, with bytes: Data) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(page * 4096 + offset))
        handle.write(bytes)
    }
}

/// `get` with a plain UUID is a typed read like `fetch` and `query`.
final class TypedGetTests: XCTestCase {
    struct GetInvoice: BlazeStorable { var id = UUID(); var total: Int }
    struct GetAccount: BlazeStorable { var id = UUID(); var name: String? }
    struct GetPrice: BlazeStorable { var id = UUID(); var price: Double }

    private func withDatabase(_ body: (BlazeDBClient) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("typed-get-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try BlazeDBClient(name: "typed", fileURL: dir.appendingPathComponent("typed.blazedb"), password: "TypedGet-2026-Strong!")
        defer { try? db.close() }
        try body(db)
    }

    func testGetReturnsOnlyItsOwnType() throws {
        try withDatabase { db in
            let invoice = GetInvoice(total: 7)
            try db.put(invoice)
            let account: GetAccount? = try db.get(invoice.id.uuidString)
            XCTAssertNil(account, "saving this value would replace the invoice")
            let same: GetInvoice? = try db.get(invoice.id.uuidString)
            XCTAssertEqual(same?.total, 7)
            let named: GetInvoice? = try db.get("getinvoice:\(invoice.id.uuidString)")
            XCTAssertEqual(named?.total, 7)
        }
    }

    /// Rows without a kind come from versions that did not store one.
    func testGetStillReturnsRowsWithoutAKind() throws {
        try withDatabase { db in
            let id = try db.insert(BlazeDataRecord(["total": .int(3)]))
            let invoice: GetInvoice? = try db.get(id.uuidString)
            XCTAssertEqual(invoice?.total, 3)
        }
    }

    /// 5.0 is stored as an integer and 5.5 as a double.
    func testTypedChartKeepsWholeNumbers() throws {
        try withDatabase { db in
            for price in [5.0, 5.5, 6.0] { try db.put(GetPrice(price: price)) }
            let points: [BlazeGraphPoint<Double, Int>] = try db.graph().x("price").y(.count).toPointsTyped()
            XCTAssertEqual(points.map(\.x), [5.0, 5.5, 6.0])
            let optional: [BlazeGraphPoint<Double?, Int>] = try db.graph().x("price").y(.count).toPointsTyped()
            XCTAssertEqual(optional.map(\.x), [5.0, 5.5, 6.0])
        }
    }
}
