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
        if let container = try? decoder.singleValueContainer() {
            if container.decodeNil() {
                self = .null
                return
            }
            if let v = try? container.decode(Int.self) { self = .int(v); return }
            if let v = try? container.decode(Bool.self) { self = .bool(v); return }
            if let v = try? container.decode(Double.self) { self = .double(v); return }
            if let v = try? container.decode(UUID.self) { self = .uuid(v); return }
            if let v = try? container.decode(Date.self) { self = .date(v); return }
            if let v = try? container.decode(String.self) { self = .string(v); return }
            if let v = try? container.decode(Data.self) { self = .data(v); return }
            if let dict = try? container.decode([String: BlazeDocumentField].self) {
                self = try Self.interpretingWireDictionary(dict)
                return
            }
            if let arr = try? container.decode([BlazeDocumentField].self) {
                var doubles: [Double] = []
                var isNumericVector = true
                for item in arr {
                    if case .double(let d) = item {
                        doubles.append(d)
                    } else if case .int(let i) = item {
                        doubles.append(Double(i))
                    } else {
                        isNumericVector = false
                        break
                    }
                }
                self = isNumericVector ? .vector(doubles) : .array(arr)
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
                }
            }
            self = try Self.interpretingWireDictionary(dict)
            return
        }

        if var unkeyed = try? decoder.unkeyedContainer() {
            var values: [BlazeDocumentField] = []
            var doubles: [Double] = []
            var isNumericVector = true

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
                    nested = .null
                }
                values.append(nested)
                if case .double(let d) = nested {
                    doubles.append(d)
                } else if case .int(let i) = nested {
                    doubles.append(Double(i))
                } else {
                    isNumericVector = false
                }
            }

            self = isNumericVector ? .vector(doubles) : .array(values)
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
        case .vector(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }

    /// Dump JSON writes `Data` as `{"_blazeType":"data","_blazeValue":"<base64>"}`.
    /// Any other object stays a dictionary.
    private static func interpretingWireDictionary(_ dict: [String: BlazeDocumentField]) throws -> BlazeDocumentField {
        guard dict.count == 2,
              case .string(let tag)? = dict[WireKey.typeKey],
              tag == WireKey.dataTag else {
            return .dictionary(dict)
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
            return DynamicCollection.cachedISO8601Formatter.date(from: isoString)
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

