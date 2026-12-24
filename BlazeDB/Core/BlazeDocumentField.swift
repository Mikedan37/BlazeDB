import Foundation

public enum BlazeDocumentField: Codable, Equatable, Hashable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case date(Date)
    case uuid(UUID)
    case data(Data)
    case array([BlazeDocumentField])
    case dictionary([String: BlazeDocumentField])
    case vector([Double])
    case null

    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }
        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }
    
    public var value: Any {
        switch self {
        case .string(let v): return v
        case .int(let v): return v
        case .double(let v): return v
        case .bool(let v): return v
        case .date(let v): return v
        case .uuid(let v): return v
        case .data(let v): return v
        case .array(let v): return v
        case .dictionary(let v): return v
        case .vector(let v): return v
        case .null: return NSNull()
        }
    }
    
    public init(from decoder: Decoder) throws {
        // Prefer single-value decoding first so scalar payloads do not fail on
        // eager keyed/unkeyed container probes.
        let inDump = decoder.userInfo[.blazeDump] != nil
        if let container = try? decoder.singleValueContainer() {
            if container.decodeNil() {
                self = .null
                return
            }
            if let v = try? container.decode(Int.self) { self = .int(v); return }
            if let v = try? container.decode(Bool.self) { self = .bool(v); return }
            if let v = try? container.decode(Double.self) { self = .double(v); return }
            if inDump, let text = try? container.decode(String.self) {
                self = Self.dumpedText(text, asDate: { try? container.decode(Date.self) })
                return
            }
            if let v = try? container.decode(UUID.self) { self = .uuid(v); return }
            if let v = try? container.decode(Date.self) { self = .date(v); return }
            if let v = try? container.decode(String.self) { self = .string(v); return }
            if let v = try? container.decode(Data.self) { self = .data(v); return }
            if let dict = try? container.decode([String: BlazeDocumentField].self) {
                self = try Self.interpretingWireDictionary(dict, inDump: inDump)
                return
            }
            if let arr = try? container.decode([BlazeDocumentField].self) {
                self = Self.list(arr, inDump: inDump)
                return
            }
        }

        if let keyed = try? decoder.container(keyedBy: DynamicKey.self) {
            var dict: [String: BlazeDocumentField] = [:]
            for key in keyed.allKeys {
                if let nested = try? keyed.decode(BlazeDocumentField.self, forKey: key) {
                    dict[key.stringValue] = nested
                    continue
                }
                if let intValue = try? keyed.decode(Int.self, forKey: key) {
                    dict[key.stringValue] = .int(intValue)
                    continue
                }
                if let boolValue = try? keyed.decode(Bool.self, forKey: key) {
                    dict[key.stringValue] = .bool(boolValue)
                    continue
                }
                if let doubleValue = try? keyed.decode(Double.self, forKey: key) {
                    dict[key.stringValue] = .double(doubleValue)
                    continue
                }
                if let stringValue = try? keyed.decode(String.self, forKey: key) {
                    dict[key.stringValue] = .string(stringValue)
                    continue
                }
                // Throws. Leaving the field out would lose it without a trace.
                dict[key.stringValue] = try keyed.decode(BlazeDocumentField.self, forKey: key)
            }
            self = try Self.interpretingWireDictionary(dict, inDump: inDump)
            return
        }

        if var unkeyed = try? decoder.unkeyedContainer() {
            var values: [BlazeDocumentField] = []

            while !unkeyed.isAtEnd {
                let nested: BlazeDocumentField
                if let decoded = try? unkeyed.decode(BlazeDocumentField.self) {
                    nested = decoded
                } else if let intValue = try? unkeyed.decode(Int.self) {
                    nested = .int(intValue)
                } else if let boolValue = try? unkeyed.decode(Bool.self) {
                    nested = .bool(boolValue)
                } else if let doubleValue = try? unkeyed.decode(Double.self) {
                    nested = .double(doubleValue)
                } else if let stringValue = try? unkeyed.decode(String.self) {
                    nested = .string(stringValue)
                } else if (try? unkeyed.decodeNil()) == true {
                    nested = .null
                } else {
                    // Throws. A failed decode does not move on, so going on would never end.
                    nested = try unkeyed.decode(BlazeDocumentField.self)
                }
                values.append(nested)
            }

            self = Self.list(values, inDump: inDump)
            return
        }

        throw DecodingError.typeMismatch(
            BlazeDocumentField.self,
            DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "Invalid value type for BlazeDocumentField"
            )
        )
    }
    
    public func encode(to encoder: Encoder) throws {
        if case .data(let bytes) = self {
            // JSON has no binary type. A bare base64 string is decoded as `.string`
            // before `.data`, so export/import dropped every blob (`dataValue` became nil).
            // A two-key object keeps the bytes distinguishable from a user string.
            var tagged = encoder.container(keyedBy: WireKey.self)
            try tagged.encode(WireKey.dataTag, forKey: .type)
            try tagged.encode(bytes.base64EncodedString(), forKey: .value)
            return
        }

        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .date(let v): try container.encode(v)
        case .uuid(let v): try container.encode(v)
        case .data:
            break
        case .array(let v): try container.encode(v)
        case .dictionary(let v): try container.encode(v)
        case .vector(let v):
            // Until it is read from disk, a vector can hold more digits than the database stores.
            try container.encode(encoder.userInfo[.blazeDump] == nil ? v : v.map(VectorComponent.stored))
        case .null: try container.encodeNil()
        }
    }

    /// A dump writes UUIDs and dates in one spelling only, so any other spelling was text. Outside of a
    /// dump, such as in JSON written by hand, every spelling counts.
    private static func dumpedText(_ text: String, asDate date: () -> Date?) -> BlazeDocumentField {
        if let id = UUID(uuidString: text), id.uuidString == text { return .uuid(id) }
        if text.utf8.count >= 20, text.utf8.last == UInt8(ascii: "Z"), let date = date(), date.ISO8601Format() == text {
            return .date(date)
        }
        return .string(text)
    }

    /// The value as a typed model stores it: UUIDs and dates as text.
    var withUUIDsAndDatesAsText: BlazeDocumentField {
        switch self {
        case .uuid(let id): return .string(id.uuidString)
        case .date(let date): return .string(date.ISO8601Format())
        case .array(let values): return .array(values.map(\.withUUIDsAndDatesAsText))
        case .dictionary(let values): return .dictionary(values.mapValues(\.withUUIDsAndDatesAsText))
        default: return self
        }
    }

    /// JSON does not tell a vector from an array of numbers. In a dump, numbers with more digits than
    /// a stored vector keeps were an array, and would lose those digits as a vector.
    private static func list(_ values: [BlazeDocumentField], inDump: Bool) -> BlazeDocumentField {
        if inDump, values.isEmpty { return .array([]) }
        var numbers: [Double] = []
        for value in values {
            switch value {
            case .int(let int) where !inDump || Int(exactly: VectorComponent.stored(Double(int))) == int: numbers.append(Double(int))
            case .double(let double) where !inDump || VectorComponent.stored(double) == double: numbers.append(double)
            default: return .array(values)
            }
        }
        return .vector(numbers)
    }

    /// Dump JSON writes `Data` as `{"_blazeType":"data","_blazeValue":"<base64>"}`.
    /// Any other object stays a dictionary.
    private static func interpretingWireDictionary(_ dict: [String: BlazeDocumentField], inDump: Bool) throws -> BlazeDocumentField {
        guard dict.count == 2,
              case .string(let tag)? = dict[WireKey.typeKey],
              tag == WireKey.dataTag else {
            return .dictionary(dict)
        }
        if inDump {
            // The hash covers it, so anything else than base64 here is a dictionary of the app.
            guard case .string(let encoded)? = dict[WireKey.valueKey],
                  let raw = Data(base64Encoded: encoded), raw.base64EncodedString() == encoded else {
                return .dictionary(dict)
            }
            return .data(raw)
        }
        guard case .string(let encoded)? = dict[WireKey.valueKey] else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "Data field tag is missing its base64 value"
                )
            )
        }
        if encoded.isEmpty {
            return .data(Data())
        }
        guard let raw = Data(base64Encoded: encoded) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "Data field tag is not valid base64"
                )
            )
        }
        return .data(raw)
    }

    private enum WireKey: String, CodingKey {
        case type = "_blazeType"
        case value = "_blazeValue"

        static let dataTag = "data"
        static let typeKey = "_blazeType"
        static let valueKey = "_blazeValue"
    }
}

extension CodingUserInfoKey {
    /// Set while a dump is written or read. Other JSON is not written by BlazeDB alone.
    static let blazeDump = CodingUserInfoKey(rawValue: "BlazeDB.dump")!
}

public extension BlazeDocumentField {
    var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }
    
    var intValue: Int? {
        switch self {
        case let .int(value):
            return value
        case let .double(value):
            guard value.isFinite else { return nil }
            let truncated = value.rounded(.towardZero)
            guard truncated >= Double(Int.min), truncated <= Double(Int.max) else {
                return nil
            }
            return Int(truncated)
        default:
            return nil
        }
    }
    
    var doubleValue: Double? {
        if case let .double(value) = self { return value }
        if case let .int(value) = self { return Double(value) }
        return nil
    }
    
    var dateValue: Date? {
        if case let .date(value) = self { return value }
        if case let .double(timestamp) = self { return Date(timeIntervalSinceReferenceDate: timestamp) }
        if case let .int(timestamp) = self { return Date(timeIntervalSinceReferenceDate: Double(timestamp)) }
        if case let .string(isoString) = self {
            // Typed models store dates to the second, without a fraction.
            return DynamicCollection.cachedISO8601Formatter.date(from: isoString)
                ?? DynamicCollection.wholeSecondISO8601Formatter.date(from: isoString)
        }
        return nil
    }
    
    var dataValue: Data? {
        if case let .data(value) = self { return value }
        return nil
    }
    
    var uuidValue: UUID? {
        if case let .uuid(value) = self { return value }
        if case let .string(value) = self { return UUID(uuidString: value) }
        return nil
    }
    
    var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        if case let .int(value) = self { return value != 0 }
        return nil
    }
    
    var arrayValue: [BlazeDocumentField]? {
        if case let .array(value) = self { return value }
        return nil
    }
    
    var dictionaryValue: [String: BlazeDocumentField]? {
        if case let .dictionary(value) = self { return value }
        return nil
    }
}

