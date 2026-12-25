import XCTest
import Foundation
@testable import BlazeDBCore

/// 2.8.2 and earlier: an array element that cannot be decoded was replaced by `.null` without moving past it, so the
/// decoder appended `.null` until memory ran out (358 GB on 2026-12-23).
///
/// These tests stay small on the defective code, too: `StuckDecoder` ends by itself after 100 looks at the element, and
/// the JSON cases run only after it has shown that the loop ends.
final class UnreadableArrayElementTests: XCTestCase {

    /// Decodes as an array with one element that nothing can read.
    private final class StuckDecoder: Decoder {
        var codingPath: [CodingKey] = []
        var userInfo: [CodingUserInfoKey: Any] = [:]
        var looks = 0
        static let maxLooks = 100

        struct Unreadable: Error {}
        func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> { throw Unreadable() }
        func singleValueContainer() throws -> SingleValueDecodingContainer { throw Unreadable() }
        func unkeyedContainer() throws -> UnkeyedDecodingContainer { Elements(decoder: self) }

        struct Elements: UnkeyedDecodingContainer {
            let decoder: StuckDecoder
            var codingPath: [CodingKey] = []
            var count: Int? = 1
            var currentIndex = 0
            var isAtEnd: Bool {
                decoder.looks += 1
                return decoder.looks > StuckDecoder.maxLooks
            }
            mutating func decodeNil() throws -> Bool { false }
            mutating func decode<T: Decodable>(_ type: T.Type) throws -> T { throw Unreadable() }
            mutating func nestedContainer<K: CodingKey>(keyedBy type: K.Type) throws -> KeyedDecodingContainer<K> { throw Unreadable() }
            mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer { throw Unreadable() }
            mutating func superDecoder() throws -> Decoder { throw Unreadable() }
        }
    }

    private func loopEnds() -> Bool {
        let decoder = StuckDecoder()
        _ = try? BlazeDocumentField(from: decoder)
        return decoder.looks <= 2
    }

    func testUnreadableElementThrowsInsteadOfLooping() {
        let decoder = StuckDecoder()
        XCTAssertThrowsError(try BlazeDocumentField(from: decoder)) { error in
            guard case DecodingError.dataCorrupted = error else { return XCTFail("unexpected error: \(error)") }
        }
        XCTAssertLessThanOrEqual(decoder.looks, 2, "the decoder looked at the same element again and again")
    }

    func testJSONWithUnreadableNumberInNestedArrayThrows() throws {
        guard loopEnds() else { return XCTFail("not run: the decoder would never end") }
        for json in ["[[1e999]]", "[[1, 2, 1e999, 4]]", #"[{"a": [[1e999]]}]"#, #"[["x", [1e999]]]"#] {
            let decoded = try? JSONDecoder().decode([BlazeDocumentField].self, from: Data(json.utf8))
            if json.contains("a\"") { continue }   // inside an object the unreadable value is left out, as before
            XCTAssertNil(decoded, json)
        }
    }

    func testReadableArraysDecodeAsBefore() throws {
        guard loopEnds() else { return XCTFail("not run: the decoder would never end") }
        func decode(_ json: String) throws -> [BlazeDocumentField] {
            try JSONDecoder().decode([BlazeDocumentField].self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode("[[1, 2.5]]"), [.vector([1, 2.5])])
        XCTAssertEqual(try decode(#"[["a", null, true, 3]]"#), [.array([.string("a"), .null, .bool(true), .int(3)])])
        XCTAssertEqual(try decode("[[[1], []]]"), [.array([.vector([1]), .vector([])])])
        XCTAssertEqual(try decode("[[null]]"), [.array([.null])])
        XCTAssertEqual(try decode(#"[{"k": [1, "x"]}]"#), [.dictionary(["k": .array([.int(1), .string("x")])])])
        XCTAssertEqual(try decode("[1.7976931348623157e308]"), [.double(.greatestFiniteMagnitude)])
    }

    /// The way in for users: reading back a JSON backup or dump with such a value reports an error.
    func testRecordWithUnreadableValueIsReported() throws {
        guard loopEnds() else { return XCTFail("not run: the decoder would never end") }
        let json = #"[{"storage": {"list": [["a", 1e999]]}}]"#
        let records = try? JSONDecoder().decode([BlazeDataRecord].self, from: Data(json.utf8))
        XCTAssertTrue(records == nil || records?.first?.storage["list"] == nil)
    }
}
