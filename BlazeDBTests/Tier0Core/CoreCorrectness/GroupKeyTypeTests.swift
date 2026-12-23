//
//  GroupKeyTypeTests.swift
//  BlazeDBTests — #361, #444: grouped keys keep different values apart and keep their type
//
//  A group key is a string, so two different values must never be spelled the same
//  way, and a graph must plot the grouped value itself rather than that spelling.
//  Encoding tests call `AggregationEngine` directly: the record codec does not store a
//  `.vector` exactly, and the engine is what spells the key.
//

import Foundation
import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class GroupKeyTypeTests: XCTestCase {
    private var dbURL: URL?
    private var client: BlazeDBClient?

    /// 2026-01-01T00:00:00Z
    private let wholeSecond = Date(timeIntervalSinceReferenceDate: 788_918_400)

    override func setUpWithError() throws {
        try super.setUpWithError()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("GroupKeyType-\(UUID().uuidString).blazedb")
        dbURL = url
        client = try BlazeDBClient(name: "GroupKeyType", fileURL: url, password: "GroupKeyType-Pass_123!")
    }

    override func tearDownWithError() throws {
        try? client?.close()
        client = nil
        if let dbURL {
            let base = dbURL.deletingPathExtension()
            for ext in ["blazedb", "meta", "wal", "salt", "indexes"] {
                try? FileManager.default.removeItem(at: base.appendingPathExtension(ext))
            }
        }
        dbURL = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    /// Count the rows per group, one GROUP BY field per column; nil leaves the field out.
    private func grouped(_ rows: [[BlazeDocumentField?]]) -> GroupedAggregationResult {
        let fields = (0..<(rows.first?.count ?? 0)).map { "field\($0)" }
        let records = rows.map { row -> BlazeDataRecord in
            var storage: [String: BlazeDocumentField] = [:]
            for (field, value) in zip(fields, row) {
                storage[field] = value
            }
            return BlazeDataRecord(storage)
        }
        return AggregationEngine.aggregateGrouped(
            records: records,
            groupByFields: fields,
            operations: [.count(as: nil)]
        )
    }

    private func grouped(column values: [BlazeDocumentField?]) -> GroupedAggregationResult {
        grouped(values.map { [$0] })
    }

    /// Pairwise different values, each next to the texts its key could be confused with.
    private func distinctValues() throws -> [BlazeDocumentField] {
        let uuid = try XCTUnwrap(UUID(uuidString: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"))
        let scalars: [BlazeDocumentField] = [
            .string(""), .string("plain"), .string("C++"), .string("a%2Bb"),
            .int(5), .string("5"), .string("05"), .double(5.0), .string("5.0"),
            .double(1e16), .string("1e+16"), .double(.infinity), .string("inf"),
            .bool(true), .string("true"), .bool(false), .string("false"),
            .uuid(uuid), .string(uuid.uuidString), .string(uuid.uuidString.lowercased()),
            .date(wholeSecond), .string("2026-01-01T00:00:00Z"),
            .date(wholeSecond.addingTimeInterval(0.25)), .date(wholeSecond.addingTimeInterval(0.75)),
            .string("date:788918400.25"),
            .data(Data("open".utf8)), .string("data:b3Blbg=="), .data(Data()), .string("data:"),
            .null, .string("null"), .string("null:"), .string("string:null"), .string("string:string:null")
        ]
        let containers: [BlazeDocumentField] = [
            .array([]), .array([.array([])]), .array([.null]), .string("array:"),
            .array([.int(1)]), .array([.string("1")]), .array([.int(1), .int(2)]), .array([.int(2), .int(1)]),
            .array([.string("ab"), .string("c")]), .array([.string("a"), .string("bc")]),
            .array([.array([.string("a"), .string("b")]), .array([.string("c")])]),
            .array([.array([.string("a")]), .array([.string("b"), .string("c")])]),
            .array([.double(1), .double(2)]), .vector([1, 2]), .vector([2, 1]), .vector([1]), .vector([]),
            .dictionary([:]), .dictionary(["a": .int(1)]), .dictionary(["a": .int(2)]),
            .dictionary(["b": .int(1)]), .dictionary(["a": .string("1")]),
            .dictionary(["a": .int(1), "b": .int(2)]), .array([.string("a"), .int(1)])
        ]
        return scalars + containers
    }

    private func seed(_ values: [BlazeDocumentField?], field: String) throws -> BlazeDBClient {
        let db = try XCTUnwrap(client)
        for value in values {
            var storage: [String: BlazeDocumentField] = ["value": .double(1)]
            storage[field] = value
            _ = try db.insert(BlazeDataRecord(storage))
        }
        return db
    }

    /// Records whose X order (1, 2, 3, 10) differs from both insertion and text order.
    private func seedSteps() throws -> BlazeDBClient {
        let db = try XCTUnwrap(client)
        for (step, value) in [(3, 4.0), (10, 8.0), (1, 1.0), (2, 2.0)] {
            _ = try db.insert(BlazeDataRecord(["step": .int(step), "value": .double(value)]))
        }
        return db
    }

    /// Dynamic type and text of every X in `bucket`, in the order the graph presents them.
    /// Dates read as seconds since the reference date, so that fractions show.
    private func plottedX(_ db: BlazeDBClient, ascending: Bool = true) throws -> [String] {
        try db.graph().x("bucket").y(.count).sorted(ascending: ascending).toPoints().map { point in
            if let date = point.x as? Date { return "Date \(date.timeIntervalSinceReferenceDate)" }
            let x: Any = point.x
            return "\(type(of: x)) \(x)"
        }
    }

    // MARK: - Group keys

    func testMissingNullAndNullStringAreThreeGroups() throws {
        let values: [BlazeDocumentField?] = [nil, .null, .null, .string("null"), .string("null"), .string("null")]
        let result = try seed(values, field: "status").query().groupBy("status").count().execute().grouped

        XCTAssertEqual(result.groups.count, 3)
        XCTAssertEqual(result.groups["null"]?.count, 1, "the missing-field group keeps the documented key")
        XCTAssertEqual(result.groups.values.compactMap(\.count).sorted(), [1, 2, 3])
    }

    func testStoredArraysAndDictionariesGroupByContent() throws {
        let values: [BlazeDocumentField] = [
            .array([.int(1), .int(2)]), .array([.int(1), .int(2)]), .array([.int(3)]),
            .dictionary(["a": .int(1), "b": .int(2)]), .dictionary(["b": .int(2), "a": .int(1)]),
            .dictionary(["a": .int(1)])
        ]
        let result = try seed(values, field: "tags").query().groupBy("tags").count().execute().grouped

        XCTAssertEqual(result.groups.values.compactMap(\.count).sorted(), [1, 1, 2, 2])
    }

    func testVectorsGroupByContent() {
        let result = grouped(column: [.vector([1, 2]), .vector([1, 2]), .vector([3, 4])])

        XCTAssertEqual(result.groups.values.compactMap(\.count).sorted(), [1, 2])
    }

    func testDifferentValuesNeverShareAGroupAndEqualValuesAlwaysDo() throws {
        let values = try distinctValues()
        XCTAssertEqual(Set(values).count, values.count, "fixture values must be pairwise different")

        let column: [BlazeDocumentField?] = values
        let result = grouped(column: column + column + [nil, nil])
        XCTAssertEqual(result.groups.count, values.count + 1)
        XCTAssertEqual(Set(result.groups.values.compactMap(\.count)), [2])

        // Any text the encoder produces may also be stored as a string.
        let withKeyTexts = Set(values + result.keys.map { BlazeDocumentField.string($0) })
        XCTAssertEqual(grouped(withKeyTexts.map { [$0] }).groups.count, withKeyTexts.count)

        // The same values must stay apart as elements and as entries.
        let nested: [BlazeDocumentField] = withKeyTexts.map { BlazeDocumentField.array([$0]) }
            + withKeyTexts.map { BlazeDocumentField.dictionary(["a": $0]) }
        XCTAssertEqual(grouped(column: nested).groups.count, nested.count)
    }

    func testCanonicallyEqualStringsShareAGroupInsideContainers() {
        let composed = "\u{E9}"
        let decomposed = "e\u{301}"
        let result = grouped(column: [
            .array([.string(composed)]), .array([.string(decomposed)]),
            .dictionary([composed: .int(1)]), .dictionary([decomposed: .int(1)])
        ])

        XCTAssertEqual(result.groups.values.compactMap(\.count), [2, 2])
    }

    func testSeveralFieldsKeepTheirBoundaries() throws {
        var column: [BlazeDocumentField?] = try distinctValues()
        column.append(nil)
        let rows: [[BlazeDocumentField?]] = column.flatMap { first in column.map { second in [first, second] } }
        XCTAssertEqual(grouped(rows).groups.count, rows.count)

        let separators: [[BlazeDocumentField?]] = [
            [.string("a+b"), .string("c")],
            [.string("a"), .string("b+c")],
            [.string("a%2Bb"), .string("c")],
            // A combining mark makes the "+" before it part of another character.
            [.string("a+\u{301}b"), .string("\u{301}c")],
            [.string("a"), .string("\u{301}b+\u{301}c")]
        ]
        XCTAssertEqual(grouped(separators).groups.count, separators.count)
    }

    func testKeysHaveTheirDocumentedSpelling() throws {
        let uuid = try XCTUnwrap(UUID(uuidString: "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0"))
        let letters: [String: BlazeDocumentField] = [
            "a": .int(1), "b": .int(2), "c": .int(3), "d": .int(4),
            "e": .int(5), "f": .int(6), "g": .int(7), "h": .int(8)
        ]
        let expected: [(BlazeDocumentField?, String)] = [
            (.string("open"), "open"),
            (.string("C++"), "C++"),
            (.string("100%"), "100%"),
            (.int(5), "5"),
            (.double(5), "5.0"),
            (.bool(true), "true"),
            (.uuid(uuid), "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"),
            (.date(wholeSecond), "2026-01-01T00:00:00Z"),
            (.data(Data("open".utf8)), "data:b3Blbg=="),
            (nil, "null"),
            // Tagged, because the bare text would be another value's key.
            (.string("5"), "string:5"),
            (.date(wholeSecond.addingTimeInterval(0.25)), "date:788918400.25"),
            (.vector([1, 2]), "vector:1.0,2.0"),
            (.dictionary(letters), "dict:1:a1:11:b1:21:c1:31:d1:41:e1:51:f1:61:g1:71:h1:8"),
            // Composed to one letter first; the length counts the encoded text.
            (.array([.string("e\u{301}%")]), "array:9:%C3%A9%25")
        ]
        for (value, key) in expected {
            XCTAssertEqual(grouped(column: [value]).keys, [key])
        }
        XCTAssertEqual(grouped([[.string("open"), .int(5), nil]]).keys, ["open+5+null"])
    }

    func testGroupedResultEncodesOnlyItsGroups() throws {
        let original = grouped(column: [.int(5), .string("5"), nil])
        let data = try JSONEncoder().encode(original)

        XCTAssertEqual(try JSONDecoder().decode(GroupedAggregationResult.self, from: data), original)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Array(object.keys), ["groups"])
        XCTAssertEqual(GroupedAggregationResult(groups: original.groups), original)
    }

    // MARK: - Graph X values

    func testIntegerXStaysIntegerInNumericOrder() throws {
        let db = try seedSteps()

        let ascending = try db.graph().x("step").y(.sum("value")).toPoints()
        XCTAssertEqual(ascending.map { $0.x as? Int }, [1, 2, 3, 10])

        let descending = try db.graph().x("step").y(.sum("value")).sorted(ascending: false).toPoints()
        XCTAssertEqual(descending.map { $0.x as? Int }, [10, 3, 2, 1])
    }

    func testTypedPointsMatchIntegerX() throws {
        let points: [BlazeGraphPoint<Int, Double>] = try seedSteps()
            .graph().x("step").y(.sum("value")).toPointsTyped()

        XCTAssertEqual(points.map(\.x), [1, 2, 3, 10])
        XCTAssertEqual(points.map(\.y), [1, 2, 4, 8])
    }

    func testMovingAverageUsesNumericNeighbours() throws {
        let points: [BlazeGraphPoint<Int, Double>] = try seedSteps()
            .graph().x("step").y(.sum("value")).movingAverage(3).toPointsTyped()

        let expected = [1.0, 1.5, 7.0 / 3.0, 14.0 / 3.0]
        XCTAssertEqual(points.count, expected.count)
        for (point, average) in zip(points, expected) {
            XCTAssertEqual(point.y, average, accuracy: 1e-9)
        }
    }

    func testDoubleDateBoolAndUUIDXKeepTheirType() throws {
        let later = wholeSecond.addingTimeInterval(0.5)
        let low = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let high = try XCTUnwrap(UUID(uuidString: "F0000000-0000-0000-0000-000000000000"))
        let db = try XCTUnwrap(client)
        let rows: [[String: BlazeDocumentField]] = [
            ["ratio": .double(10.5), "at": .date(later), "done": .bool(true), "owner": .uuid(high)],
            ["ratio": .double(9.5), "at": .date(wholeSecond), "done": .bool(false), "owner": .uuid(low)]
        ]
        for row in rows {
            _ = try db.insert(BlazeDataRecord(row))
        }

        XCTAssertEqual(try db.graph().x("ratio").y(.count).toPoints().map { $0.x as? Double }, [9.5, 10.5])
        XCTAssertEqual(try db.graph().x("at").y(.count).toPoints().map { $0.x as? Date }, [wholeSecond, later])
        XCTAssertEqual(try db.graph().x("done").y(.count).toPoints().map { $0.x as? Bool }, [false, true])
        XCTAssertEqual(try db.graph().x("owner").y(.count).toPoints().map { $0.x as? UUID }, [low, high])
    }

    func testMixedKindsHaveOneOrderInEachDirection() throws {
        let low = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let high = try XCTUnwrap(UUID(uuidString: "F0000000-0000-0000-0000-000000000000"))
        // The two large integers share one nearest Double, and they and the two dates have keys
        // that sort the other way round, so neither pair is ordered by its Double or its key.
        let values: [BlazeDocumentField?] = [
            .string("b"), .double(.nan), .int(-9_007_199_254_740_992), .uuid(high), .double(2.5), .bool(true),
            .string("10"), .double(3), .date(wholeSecond.addingTimeInterval(1)), .int(10), .uuid(low),
            .int(-9_007_199_254_740_993), .string("a"), .bool(false), .int(3),
            .date(wholeSecond.addingTimeInterval(0.25)), .int(2)
        ]
        let db = try seed(values, field: "bucket")

        XCTAssertEqual(try plottedX(db), [
            "Bool false", "Bool true",
            "Int -9007199254740993", "Int -9007199254740992",
            "Int 2", "Double 2.5", "Int 3", "Double 3.0", "Int 10", "Double nan",
            "Date 788918400.25", "Date 788918401.0",
            "UUID 00000000-0000-0000-0000-000000000001", "UUID F0000000-0000-0000-0000-000000000000",
            "String 10", "String a", "String b"
        ])
        // Equal X values (3 and 3.0) keep their order in both directions.
        XCTAssertEqual(try plottedX(db, ascending: false), [
            "String b", "String a", "String 10",
            "UUID F0000000-0000-0000-0000-000000000000", "UUID 00000000-0000-0000-0000-000000000001",
            "Date 788918401.0", "Date 788918400.25",
            "Double nan", "Int 10", "Int 3", "Double 3.0", "Double 2.5", "Int 2",
            "Int -9007199254740992", "Int -9007199254740993",
            "Bool true", "Bool false"
        ])
    }

    func testValuesWithoutAScalarXKeepTheirKeyText() throws {
        let db = try seed([nil, .null, .data(Data("open".utf8)), .array([.int(1)])], field: "bucket")

        XCTAssertEqual(try plottedX(db), [
            "String array:1:1", "String data:b3Blbg==", "String null", "String null:"
        ])
    }
}
