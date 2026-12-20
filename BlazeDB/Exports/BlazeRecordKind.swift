import Foundation

public enum BlazeRecordKind {
    public static let storageKey = "_blazeKind"

    public static func normalizedName(for type: Any.Type) -> String {
        String(describing: type).lowercased()
    }

    public static func recordMatchesNamespace(_ record: BlazeDataRecord, normalizedNamespace norm: String) -> Bool {
        guard let have = record.storage[storageKey]?.stringValue?.lowercased() else { return false }
        return have == norm
    }

    /// Typed reads keep legacy rows that have no stored kind, and reject rows
    /// whose `_blazeKind` belongs to a different `BlazeStorable` type.
    public static func recordAllowsType(_ record: BlazeDataRecord, _ type: Any.Type) -> Bool {
        guard let have = record.storage[storageKey]?.stringValue?.lowercased() else {
            return true
        }
        return have == normalizedName(for: type)
    }
}
