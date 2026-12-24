import Foundation

/// Entry point for opening an encrypted BlazeDB database in application code.
///
/// Call ``open(name:password:)`` to use the platform default directory, or ``open(at:password:)`` for a specific file URL.
/// The returned ``BlazeDBClient`` is your handle for typed ``BlazeStorable`` reads and writes (`put`, `get`, namespace `query`).
///
/// For SwiftUI, open once and inject the client with `.blazeDBEnvironment(_:)`. See <doc:SwiftUIIntegration> in this module.
public enum BlazeDB {
    /// Default app entrypoint: open an encrypted database by name in the platform default directory.
    ///
    /// Use this for most app code. The returned handle is where you call `put`, `get`, and `query(_:)`.
    ///
    /// ```swift
    /// let db = try BlazeDB.open(name: "demo", password: "pass-123")
    /// ```
    public static func open(name: String, password: String) throws -> BlazeDBClient {
        try BlazeDBClient.open(named: name, password: password)
    }

    /// Open or create an encrypted database at an exact file URL.
    ///
    /// Use this when you already manage the database file path yourself.
    ///
    /// ```swift
    /// let dbURL = URL(fileURLWithPath: "/tmp/demo.blazedb")
    /// let db = try BlazeDB.open(at: dbURL, password: "pass-123")
    /// ```
    public static func open(at url: URL, password: String) throws -> BlazeDBClient {
        try BlazeDBClient.open(at: url, password: password)
    }
}

public final class BlazeNamespaceQueryBuilder: @unchecked Sendable {
    private var builder: QueryBuilder
    private let namespace: String

    fileprivate init(db: BlazeDBClient, namespace: String) {
        self.namespace = namespace.lowercased()
        self.builder = db.query()
    }

    @discardableResult
    public func `where`(_ field: String, equals value: BlazeDocumentField) -> Self {
        builder = builder.where(field, equals: value)
        return self
    }

    @discardableResult
    public func `where`(_ field: String, equals string: String) -> Self {
        `where`(field, equals: .string(string))
    }

    @discardableResult
    public func `where`(_ field: String, _ match: BlazeNamespaceQueryPredicate) -> Self {
        switch match {
        case .equals(let value):
            return `where`(field, equals: value)
        }
    }

    @discardableResult
    public func orderBy(_ field: String, descending: Bool = false) -> Self {
        builder = builder.orderBy(field, descending: descending)
        return self
    }

    @discardableResult
    public func limit(_ count: Int) -> Self {
        builder = builder.limit(count)
        return self
    }

    /// The rows of this namespace. When it names `T`, also those stored under a previous name of `T`.
    private func rows<T: BlazeStorable>(of type: T.Type) -> QueryBuilder {
        let known = BlazeRecordKind.names(of: type)
        let names = known.contains(namespace) ? known : [namespace]
        return builder.where { record in
            names.contains { BlazeRecordKind.recordMatchesNamespace(record, normalizedNamespace: $0) }
        }
    }

    /// Execute and decode all matching rows as a typed array.
    ///
    /// ```swift
    /// let openBugs: [Bug] = try db.query("bug")
    ///     .where("status", equals: "open")
    ///     .all()
    /// ```
    public func all<T: BlazeStorable>() throws -> [T] {
        TypedRows<T>(also: namespace).decode(try rows(of: T.self).all())
    }

    public func all<T: BlazeStorable>() async throws -> [T] {
        TypedRows<T>(also: namespace).decode(try await rows(of: T.self).all())
    }

    /// Execute and decode the first matching row, or `nil`.
    public func first<T: BlazeStorable>() throws -> T? {
        TypedRows<T>(also: namespace).decode(try rows(of: T.self).limit(1).all()).first
    }

    public func first<T: BlazeStorable>() async throws -> T? {
        TypedRows<T>(also: namespace).decode(try await rows(of: T.self).limit(1).all()).first
    }
}

public enum BlazeNamespaceQueryPredicate {
    case equals(BlazeDocumentField)
    public static func equals(_ text: String) -> BlazeNamespaceQueryPredicate { .equals(.string(text)) }
}

private enum BlazeRecordKeyParser {
    static func parse(_ key: String) throws -> (namespace: String?, id: UUID) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            throw BlazeDBError.invalidInput(reason: "Record key cannot be empty")
        }
        if let u = UUID(uuidString: trimmed) {
            return (nil, u)
        }
        guard let colon = trimmed.lastIndex(of: ":") else {
            throw BlazeDBError.invalidInput(reason: "Key must be a UUID or \"namespace:UUID\" (got: \(key))")
        }
        let idPart = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        let nsPart = trimmed[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = UUID(uuidString: idPart), !nsPart.isEmpty else {
            throw BlazeDBError.invalidInput(reason: "Key must be a UUID or \"namespace:UUID\" (got: \(key))")
        }
        return (String(nsPart), id)
    }
}

extension BlazeDBClient {
    /// Default write API: store one model value.
    @discardableResult
    public func put<T: BlazeStorable>(_ value: T) throws -> Bool {
        try upsert(value)
    }

    public func put<T: BlazeStorable>(_ values: [T]) throws {
        for v in values {
            try upsert(v)
        }
    }

    /// Default read API: fetch one typed value by key (`UUID` or `namespace:UUID`).
    ///
    /// ```swift
    /// let bug: Bug? = try db.get("bug:\(id.uuidString)")
    /// ```
    public func get<T: BlazeStorable>(_ key: String) throws -> T? {
        let (ns, id) = try BlazeRecordKeyParser.parse(key)
        guard let record = try fetch(id: id) else { return nil }
        if let ns {
            let want = ns.lowercased()
            let names = BlazeRecordKind.names(of: T.self)
            if let have = record.storage[BlazeRecordKind.storageKey]?.stringValue?.lowercased(), have != want,
               !(names.contains(want) && names.contains(have)) {
                return nil
            }
        } else {
            // Saving another kind of row as a T would replace it.
            let rows = TypedRows<T>()
            guard rows.accepts(record) else {
                rows.warnIfTypeWasRenamed()
                return nil
            }
        }
        return try T.fromBlazeRecord(record)
    }

    public func query(_ namespace: String) -> BlazeNamespaceQueryBuilder {
        BlazeNamespaceQueryBuilder(db: self, namespace: namespace)
    }
}
