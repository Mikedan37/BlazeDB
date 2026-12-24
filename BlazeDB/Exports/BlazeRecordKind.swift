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

    /// The kinds a typed read of `type` accepts: its own name and the ones it had before.
    static func names<T: BlazeStorable>(of type: T.Type) -> Set<String> {
        Set([normalizedName(for: type)] + type.previousTypeNames.map { $0.lowercased() })
    }
}

/// Picks the rows of one typed read. Rows of another kind are not `T`, even when they would decode:
/// Codable ignores fields it does not know, and writing such a value back would replace the row.
final class TypedRows<T: BlazeStorable>: @unchecked Sendable {
    private let names: Set<String>
    private let lock = NSLock()
    private var foundOwnKind = false
    private var otherKinds: Set<String> = []

    /// - Parameter namespace: Another kind the caller asked for by name.
    init(also namespace: String? = nil) {
        names = BlazeRecordKind.names(of: T.self).union(namespace.map { [$0] } ?? [])
    }

    /// Rows without a kind come from versions that did not store one, or from untyped inserts.
    func accepts(_ record: BlazeDataRecord) -> Bool {
        guard let kind = record.storage[BlazeRecordKind.storageKey]?.stringValue?.lowercased() else { return true }
        let accepted = names.contains(kind)
        lock.withLock {
            if accepted { foundOwnKind = true } else { otherKinds.insert(kind) }
        }
        return accepted
    }

    func decode(_ records: [BlazeDataRecord]) -> [T] {
        var failures = 0
        var firstError: Error?
        let rows = records.compactMap { record -> T? in
            guard accepts(record) else { return nil }
            do {
                return try T.fromBlazeRecord(record)
            } catch {
                // A row without a kind may simply be something else.
                if record.storage[BlazeRecordKind.storageKey] != nil {
                    failures += 1
                    firstError = firstError ?? error
                }
                return nil
            }
        }
        if let firstError {
            BlazeLogger.error("\(failures) stored \(T.self) rows cannot be decoded as \(T.self) and are not in the result. First error: \(firstError)")
        }
        warnIfTypeWasRenamed()
        return rows
    }

    /// For a read of one row by its id.
    func acceptsOrWarns(_ record: BlazeDataRecord) -> Bool {
        if accepts(record) { return true }
        warnIfTypeWasRenamed()
        return false
    }

    /// Nothing of this kind, but other kinds are there: that is what a renamed type looks like.
    private func warnIfTypeWasRenamed() {
        let skipped = lock.withLock { foundOwnKind ? [] : otherKinds.sorted() }
        guard !skipped.isEmpty, TypedRowsWarnings.isFirst(String(reflecting: T.self)) else { return }
        BlazeLogger.warn("A read of kind '\(BlazeRecordKind.normalizedName(for: T.self))' found only rows of: \(skipped.joined(separator: ", ")). If \(T.self) was renamed, list its old name in previousTypeNames.")
    }
}

private enum TypedRowsWarnings {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var warned: Set<String> = []

    static func isFirst(_ type: String) -> Bool {
        lock.withLock { warned.insert(type).inserted }
    }
}
