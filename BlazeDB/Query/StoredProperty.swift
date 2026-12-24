//
//  StoredProperty.swift
//  BlazeDB
//
//  Finds the name of the property a key path points to.
//

import Foundation

/// The property of a model that a key path points to. Typed queries look it up in records by name.
///
/// Since macOS 13.3, iOS 16.4, tvOS 16.4 and watchOS 9.4 a key path describes itself as `\Note.title`.
/// Older systems print only its class. There the name is found by the position of the property in
/// the struct, for which a value of the model is needed.
final class StoredProperty<Model>: @unchecked Sendable {
    private let describedName: String?
    private let type: Any.Type
    private let offset: Int?
    private let lock = NSLock()
    private var foundName: String?
    private var hasLooked = false

    init<Value>(_ keyPath: KeyPath<Model, Value>) {
        type = Value.self
        if KeyPathDescriptions.haveNames {
            let description = "\(keyPath)"
            describedName = description.lastIndex(of: ".").map { String(description[description.index(after: $0)...]) } ?? description
            offset = nil
        } else {
            describedName = nil
            offset = MemoryLayout<Model>.offset(of: keyPath)
        }
    }

    /// The name, or nil if it cannot be found: for a computed property, for a property of a property,
    /// for a class, or without an example.
    /// - Parameter example: Any value of the model. Only used on older systems, until the name is known.
    func name(example: () -> Model?) -> String? {
        if let describedName { return describedName }
        lock.lock()
        defer { lock.unlock() }
        if hasLooked { return foundName }
        guard let example = example() else { return nil }
        hasLooked = true
        foundName = StoredFields.of(example)?.first { $0.offset == offset && $0.type == type }?.name
        if foundName == nil {
            BlazeLogger.error("A query uses a property of \(Model.self) whose name cannot be found on this system version, so it finds nothing. Use the field name as a string instead.")
        }
        return foundName
    }
}

enum KeyPathDescriptions {
    /// Lets tests take the path of older systems.
    nonisolated(unsafe) static var ignoredForTests = false

    static var haveNames: Bool {
        guard !ignoredForTests else { return false }
        if #available(macOS 13.3, iOS 16.4, tvOS 16.4, watchOS 9.4, *) { return true }
        return false
    }
}

enum StoredFields {
    /// The stored properties of a struct. They lie in the order of their declaration, each at the
    /// next multiple of its alignment.
    static func of<Model>(_ value: Model) -> [(name: String, offset: Int, type: Any.Type)]? {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .struct else { return nil }
        var end = 0
        var fields: [(name: String, offset: Int, type: Any.Type)] = []
        for child in mirror.children {
            guard let name = child.label else { return nil }
            func layout<Field>(_ field: Field) -> (type: Any.Type, size: Int, alignment: Int) {
                (Field.self, MemoryLayout<Field>.size, MemoryLayout<Field>.alignment)
            }
            let field = _openExistential(child.value, do: layout)
            let offset = (end + field.alignment - 1) / field.alignment * field.alignment
            fields.append((name, offset, field.type))
            end = offset + field.size
        }
        // A mirror can be customized, and a field can hide its real type. Then the sum is wrong.
        return end == MemoryLayout<Model>.size ? fields : nil
    }
}
