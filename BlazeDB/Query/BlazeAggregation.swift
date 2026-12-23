//  BlazeAggregation.swift
//  BlazeDB
//  Created by Michael Danylchuk on 1/7/25.

import Foundation

// MARK: - Aggregation Types

/// Defines the types of aggregation operations supported
public enum AggregationType {
    /// Count the number of records
    case count(as: String?)
    
    /// Sum values of a numeric field
    case sum(String, as: String?)
    
    /// Calculate average of a numeric field
    case avg(String, as: String?)
    
    /// Find minimum value
    case min(String, as: String?)
    
    /// Find maximum value
    case max(String, as: String?)
}

// MARK: - Aggregation Result

/// Result of an aggregation operation
public struct AggregationResult: Codable, Equatable {
    public var values: [String: BlazeDocumentField]
    
    public init(values: [String: BlazeDocumentField] = [:]) {
        self.values = values
    }
    
    /// Access aggregation results by name
    public subscript(key: String) -> BlazeDocumentField? {
        get { return values[key] }
        set { values[key] = newValue }
    }
    
    /// Get count value
    public var count: Int? {
        return values["count"]?.intValue
    }
    
    /// Get sum value
    public func sum(_ field: String) -> Double? {
        return values[field]?.doubleValue
    }
    
    /// Get average value
    public func avg(_ field: String) -> Double? {
        return values[field]?.doubleValue
    }
    
    /// Get minimum value
    public func min(_ field: String) -> BlazeDocumentField? {
        return values[field]
    }
    
    /// Get maximum value
    public func max(_ field: String) -> BlazeDocumentField? {
        return values[field]
    }
}

// MARK: - Grouped Aggregation Result

/// Result of a grouped aggregation (GROUP BY)
public struct GroupedAggregationResult: Codable, Equatable {
    /// Aggregates by group key. Different values never share a group.
    ///
    /// A group's key is its plain key, unless another group of the same result would have the same
    /// key. Those groups get their tagged keys, so a key's spelling depends on the grouped rows
    /// (before HAVING): `"5"` is `5` on its own, and `string:5` when an int 5 is grouped too.
    ///
    /// | Value | Plain key | Tagged key |
    /// |---|---|---|
    /// | missing field | `null` | `null` |
    /// | `.null` | `null` | `null:` |
    /// | int, double, bool, uuid | its text (`5`, `5.0`, `true`, uppercase UUID) | same |
    /// | date | ISO 8601 (`2026-01-01T00:00:00Z`) | same, or `date:` + seconds since the reference date when that text does not read back as the same date |
    /// | data | `data:` + base64 | same |
    /// | array | `array` | `array:` + each element's tagged key as a component |
    /// | dictionary | `dict` | `dict:` + each name and its value's tagged key as components, in name order |
    /// | vector | `vector[<count>]` | `vector:` + its numbers joined by `,` |
    /// | string | the string | the string, or `string:` + the string when it is the tagged key of another kind of value or starts with one of these tags |
    ///
    /// A component is `<length>:<text>`: the text is Unicode-normalized (NFC), then its `%` and
    /// non-ASCII bytes are percent-encoded, and the length is that of the encoded text. Several
    /// GROUP BY fields are joined by `+`; their tagged keys write `%` and `+` inside a field as `%25` and `%2B`.
    public var groups: [String: AggregationResult]
    
    /// The grouped values behind each key, one per GROUP BY field (nil = missing field).
    /// Not part of the encoded form or of `==`.
    internal var fieldValues: [String: [BlazeDocumentField?]] = [:]
    
    private enum CodingKeys: String, CodingKey {
        case groups
    }
    
    public init(groups: [String: AggregationResult] = [:]) {
        self.groups = groups
    }
    
    /// Access groups by key
    public subscript(key: String) -> AggregationResult? {
        get { return groups[key] }
        set { groups[key] = newValue }
    }
    
    /// Get all group keys
    public var keys: [String] {
        return Array(groups.keys)
    }
    
    /// Total count across all groups
    public var totalCount: Int {
        return groups.values.compactMap { $0.count }.reduce(0, +)
    }
    
    public static func == (lhs: GroupedAggregationResult, rhs: GroupedAggregationResult) -> Bool {
        return lhs.groups == rhs.groups
    }
}

// MARK: - Aggregation Engine

/// Performs aggregation operations on records
internal struct AggregationEngine {
    
    /// Perform aggregations without grouping
    static func aggregate(
        records: [BlazeDataRecord],
        operations: [AggregationType]
    ) -> AggregationResult {
        var result = AggregationResult()
        
        for operation in operations {
            switch operation {
            case .count(let alias):
                let name = alias ?? "count"
                result.values[name] = .int(records.count)
                
            case .sum(let field, let alias):
                let name = alias ?? "sum_\(field)"
                let sum = records.compactMap { record -> Double? in
                    guard let value = record.storage[field] else { return nil }
                    switch value {
                    case .int(let v): return Double(v)
                    case .double(let v): return v
                    default: return nil
                    }
                }.reduce(0, +)
                result.values[name] = .double(sum)
                
            case .avg(let field, let alias):
                let name = alias ?? "avg_\(field)"
                let values = records.compactMap { record -> Double? in
                    guard let value = record.storage[field] else { return nil }
                    switch value {
                    case .int(let v): return Double(v)
                    case .double(let v): return v
                    default: return nil
                    }
                }
                let avg = values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
                result.values[name] = .double(avg)
                
            case .min(let field, let alias):
                let name = alias ?? "min_\(field)"
                if let minRecord = records.min(by: { r1, r2 in
                    compareFields(r1.storage[field], r2.storage[field]) == .orderedAscending
                }) {
                    result.values[name] = minRecord.storage[field] ?? .int(0)
                }
                
            case .max(let field, let alias):
                let name = alias ?? "max_\(field)"
                if let maxRecord = records.max(by: { r1, r2 in
                    compareFields(r1.storage[field], r2.storage[field]) == .orderedAscending
                }) {
                    result.values[name] = maxRecord.storage[field] ?? .int(0)
                }
            }
        }
        
        return result
    }
    
    /// Perform aggregations with grouping
    static func aggregateGrouped(
        records: [BlazeDataRecord],
        groupByFields: [String],
        operations: [AggregationType]
    ) -> GroupedAggregationResult {
        var result = GroupedAggregationResult()
        
        // Group records by field values
        let encoder = GroupKeyEncoder()
        let groups = Dictionary(grouping: records) { record -> String in
            encoder.taggedKey(for: groupByFields.map { record.storage[$0] })
        }
        let fieldValues: [[BlazeDocumentField?]] = groups.values.map { groupRecords in
            groupByFields.map { groupRecords[0].storage[$0] }
        }
        let keys = encoder.distinctKeys(
            plain: fieldValues.map { encoder.plainKey(for: $0) },
            tagged: Array(groups.keys)
        )
        
        // Aggregate each group
        for (index, groupRecords) in groups.values.enumerated() {
            result.groups[keys[index]] = aggregate(records: groupRecords, operations: operations)
            result.fieldValues[keys[index]] = fieldValues[index]
        }
        
        return result
    }
    
    /// Compare two fields for min/max operations
    private static func compareFields(_ lhs: BlazeDocumentField?, _ rhs: BlazeDocumentField?) -> ComparisonResult {
        guard let lhs = lhs, let rhs = rhs else {
            if lhs == nil && rhs == nil { return .orderedSame }
            if lhs == nil { return .orderedDescending }
            return .orderedAscending
        }
        
        switch (lhs, rhs) {
        case (.int(let l), .int(let r)):
            return l < r ? .orderedAscending : (l > r ? .orderedDescending : .orderedSame)
        case (.double(let l), .double(let r)):
            return l < r ? .orderedAscending : (l > r ? .orderedDescending : .orderedSame)
        case (.int(let l), .double(let r)):
            return Double(l) < r ? .orderedAscending : (Double(l) > r ? .orderedDescending : .orderedSame)
        case (.double(let l), .int(let r)):
            return l < Double(r) ? .orderedAscending : (l > Double(r) ? .orderedDescending : .orderedSame)
        case (.date(let l), .date(let r)):
            return l < r ? .orderedAscending : (l > r ? .orderedDescending : .orderedSame)
        case (.string(let l), .string(let r)):
            return l.compare(r)
        default:
            return .orderedSame
        }
    }
}

// MARK: - Group Key Encoding

/// Spells grouped values as keys, by the rule documented on `GroupedAggregationResult.groups`.
private struct GroupKeyEncoder {
    private static let tags = ["null:", "date:", "data:", "array:", "dict:", "vector:", "string:"]
    
    /// Shared by all records of a query, because creating a formatter is expensive.
    private let dateFormatter = ISO8601DateFormatter()
    
    /// A group keeps its plain key unless another group has the same key; those groups take their
    /// tagged keys. This repeats, because a tagged key now in use can be the plain key of a further group.
    func distinctKeys(plain: [String], tagged: [String]) -> [String] {
        var keys = plain
        while true {
            let groupsByKey = Dictionary(grouping: keys.indices) { keys[$0] }
            let colliding = groupsByKey.values.filter { $0.count > 1 }.joined().filter { keys[$0] != tagged[$0] }
            if colliding.isEmpty { return keys }
            for index in colliding { keys[index] = tagged[index] }
        }
    }
    
    /// Readable key for one group's GROUP BY values (nil = missing field); different values can share it
    func plainKey(for values: [BlazeDocumentField?]) -> String {
        return values.map { plain($0) }.joined(separator: "+")
    }
    
    /// Key for one record's GROUP BY values (nil = missing field) that no different values share
    func taggedKey(for values: [BlazeDocumentField?]) -> String {
        let keys = values.map { value -> String in
            guard let value = value else { return "null" }
            return tagged(value)
        }
        // A single key has no separator to protect, so "C++" stays "C++".
        guard keys.count > 1 else { return keys.first ?? "" }
        return keys.map(escapingSeparators).joined(separator: "+")
    }
    
    private func plain(_ value: BlazeDocumentField?) -> String {
        guard let value = value else { return "null" }
        switch value {
        case .string(let v): return v
        case .date(let v): return dateFormatter.string(from: v)
        case .array: return "array"
        case .dictionary: return "dict"
        case .vector(let v): return "vector[\(v.count)]"
        case .null: return "null"
        case .int, .double, .bool, .uuid, .data: return tagged(value)
        }
    }
    
    private func tagged(_ value: BlazeDocumentField) -> String {
        switch value {
        case .string(let v): return isKeyOfAnotherKind(v) ? "string:" + v : v
        case .int(let v): return String(v)
        case .double(let v): return String(v)
        case .bool(let v): return v ? "true" : "false"
        case .date(let v): return tagged(v)
        case .uuid(let v): return v.uuidString
        case .data(let v): return "data:" + v.base64EncodedString()
        case .array(let v): return "array:" + v.map { component(tagged($0)) }.joined()
        case .dictionary(let v):
            return "dict:" + v.sorted { $0.key < $1.key }
                .map { component($0.key) + component(tagged($0.value)) }
                .joined()
        case .vector(let v): return "vector:" + v.map { String($0) }.joined(separator: ",")
        case .null: return "null:"
        }
    }
    
    private func tagged(_ date: Date) -> String {
        let text = dateFormatter.string(from: date)
        // The ISO text has whole seconds only.
        guard dateFormatter.date(from: text) == date else {
            return "date:" + String(date.timeIntervalSinceReferenceDate)
        }
        return text
    }
    
    /// Whether a string's own text could be mistaken for a tagged key or for a non-string value's key
    private func isKeyOfAnotherKind(_ text: String) -> Bool {
        if text == "null" || text == "true" || text == "false" { return true }
        if Self.tags.contains(where: { text.hasPrefix($0) }) { return true }
        if let int = Int(text), String(int) == text { return true }
        if let double = Double(text), String(double) == text { return true }
        if text.utf8.count == 36, let uuid = UUID(uuidString: text), uuid.uuidString == text { return true }
        // Every ISO date key ends in "Z"; checking that first spares parsing most strings.
        if text.utf8.last == UInt8(ascii: "Z"), let date = dateFormatter.date(from: text) {
            return tagged(date) == text
        }
        return false
    }
    
    /// Swift strings that differ only in Unicode normalization are equal, so they share a spelling.
    private func component(_ text: String) -> String {
        return QueryBuilder.escapedCacheKeyComponent(text.precomposedStringWithCanonicalMapping)
    }
    
    /// Works on scalars: as a `Character`, a "+" followed by a combining mark is no longer "+".
    private func escapingSeparators(_ key: String) -> String {
        var escaped = String.UnicodeScalarView()
        for scalar in key.unicodeScalars {
            switch scalar {
            case "%": escaped.append(contentsOf: "%25".unicodeScalars)
            case "+": escaped.append(contentsOf: "%2B".unicodeScalars)
            default: escaped.append(scalar)
            }
        }
        return String(escaped)
    }
}
