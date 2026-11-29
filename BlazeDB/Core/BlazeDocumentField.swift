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
                self = Self.vector(fromTaggedJSONObject: dict) ?? .dictionary(dict)
                return
            }
            if let arr = try? container.decode([BlazeDocumentField].self) {
                // A JSON array is an array. Promoting every numeric array to
                // `.vector` turned `[]` and integer lists into vectors and
                // rounded integers that do not fit in a Double.
                self = .array(arr)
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
            self = Self.vector(fromTaggedJSONObject: dict) ?? .dictionary(dict)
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
                    nested = .null
                }
                values.append(nested)
            }

            self = .array(values)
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
        // JSON has no vector type. A bare number array is an array, so vectors
        // use a single reserved key. Binary storage is unchanged.
        if case .vector(let components) = self {
            var container = encoder.container(keyedBy: BlazeJSONVectorKey.self)
            try container.encode(components, forKey: .blazeVector)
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
        case .data(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .dictionary(let v): try container.encode(v)
        case .vector:
            break
        case .null: try container.encodeNil()
        }
    }

    /// JSON object `{"__blazeVector":[...]}` produced by ``encode(to:)``.
    /// Any other object, including a one-key dictionary with a non-numeric
    /// array, stays a dictionary.
    private static func vector(fromTaggedJSONObject dict: [String: BlazeDocumentField]) -> BlazeDocumentField? {
        guard dict.count == 1, let tagged = dict[BlazeJSONVectorKey.blazeVector.rawValue] else {
            return nil
        }
        guard case .array(let items) = tagged else { return nil }
        var components: [Double] = []
        components.reserveCapacity(items.count)
        for item in items {
            switch item {
            case .double(let value):
                components.append(value)
            case .int(let value):
                components.append(Double(value))
            default:
                return nil
            }
        }
        return .vector(components)
    }
}

private enum BlazeJSONVectorKey: String, CodingKey {
    case blazeVector = "__blazeVector"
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

