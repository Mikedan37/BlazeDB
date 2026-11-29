//
//  JSONNumericArrayDecodeTests.swift
//  BlazeDBTests — JSON import must not turn number arrays into vectors
//
//  `import(from:format: .json)` decodes records with JSONDecoder. A bare JSON
//  array is an array. Treating every numeric array as a vector made `[]` and
//  integer lists unreadable through `arrayValue`, and integers that do not fit
//  in a Double were rounded. Vectors use the reserved `__blazeVector` object.

import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

final class JSONNumericArrayDecodeTests: XCTestCase {

    func testJSONIntegerArrayKeepsExactInts() throws {
        let original = BlazeDocumentField.array([
            .int(1),
            .int(0),
            .int(9007199254740993)
        ])
        let decoded = try roundTrip(original)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.arrayValue?.compactMap(\.intValue), [1, 0, 9007199254740993])
    }

    func testJSONEmptyArrayStaysEmptyArray() throws {
        let decoded = try roundTrip(.array([]))
        XCTAssertEqual(decoded, .array([]))
        XCTAssertEqual(decoded.arrayValue, [])
    }

    func testJSONDoubleArrayStaysArray() throws {
        let original = BlazeDocumentField.array([.double(1.5), .double(-2.5)])
        XCTAssertEqual(try roundTrip(original), original)
    }

    func testJSONMixedArrayStaysArray() throws {
        let original = BlazeDocumentField.array([.string("a"), .int(1)])
        XCTAssertEqual(try roundTrip(original), original)
    }

    func testJSONVectorRoundTripKeepsVector() throws {
        let original = BlazeDocumentField.vector([1.5, -2.5, 0])
        XCTAssertEqual(try roundTrip(original), original)
    }

    func testImportShapePreservesIntegerArrays() throws {
        let record = BlazeDataRecord([
            "title": .string("note"),
            "tags": .array([]),
            "ids": .array([.int(1), .int(9007199254740993)])
        ])
        let data = try JSONEncoder().encode([record])
        let decoded = try JSONDecoder().decode([BlazeDataRecord].self, from: data)
        XCTAssertEqual(decoded, [record])
    }

    func testTaggedVectorObjectIsNotADictionary() throws {
        let json = Data(#"{"__blazeVector":[1.5,-2]}"#.utf8)
        let decoded = try JSONDecoder().decode(BlazeDocumentField.self, from: json)
        XCTAssertEqual(decoded, .vector([1.5, -2]))
    }

    func testOrdinaryOneKeyDictionaryStaysDictionary() throws {
        let original = BlazeDocumentField.dictionary([
            "scores": .array([.int(1), .int(2)])
        ])
        XCTAssertEqual(try roundTrip(original), original)
    }

    private func roundTrip(_ field: BlazeDocumentField) throws -> BlazeDocumentField {
        let data = try JSONEncoder().encode(field)
        return try JSONDecoder().decode(BlazeDocumentField.self, from: data)
    }
}
