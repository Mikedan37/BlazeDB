//
//  CatalogLog.swift
//  BlazeDB
//
//  What a catalog says about the write-ahead log next to it.
//
//  Confirmed writes are in the log only, until a checkpoint. Without this note, a log that is gone looks like one that
//  was never needed: the database opens without its latest writes and says nothing.
//
//  The note is one of these:
//    needed   From before the first record of a session is written. The log has to be there.
//    unused   While everything is in the other files: after a close or persist(), after open until the first write, and in a
//             backup. A log can be missing. One with another id belongs to other files, and must not be replayed over these.
//    undone   In the copies that a rollback puts back. What the log with this id holds was undone. This version removes
//             the log when it puts the copy back. 2.8.2 does not, and then refuses the log. No later session writes to a
//             log with this id.
//
//  It is at the start of the catalog file and always has the same length, so it is changed in place. Saving the
//  catalog for it would take time that grows with the database.
//
//    {"log":"<id of the log, 36 characters> <needed, unused or undone> <crc32 of what is before it, 8 hex digits>",
//
//  It is not signed. It protects from accidents, not from someone who changes files: they could also put an older copy
//  of all files in place. Older versions ignore it, and drop it when they save the catalog.
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

struct CatalogLog: Equatable, Sendable {
    enum State: String { case needed, unused, undone }

    /// The id in block 0 of the log.
    let id: UUID
    let state: State
    var isNeeded: Bool { state == .needed }

    private static let opening = Data("{\"log\":\"".utf8), closing = Data("\",".utf8)
    private static let textLength = 36 + 1 + 6 + 1 + 8
    private static let length = opening.count + textLength + closing.count

    private var text: String {
        let note = "\(id.uuidString) \(state)"
        return note + " " + Self.checksum(note)
    }

    private init(id: UUID, state: State) {
        self.id = id
        self.state = state
    }

    private init?(text: String) {
        let parts = text.split(separator: " ").map(String.init)
        guard parts.count == 3, let id = UUID(uuidString: parts[0]), let state = State(rawValue: parts[1]),
              Self.checksum("\(parts[0]) \(parts[1])") == parts[2] else { return nil }
        self.init(id: id, state: state)
    }

    private static func checksum(_ text: String) -> String {
        let digits = String(BlazeBinaryEncoder.calculateCRC32(Data(text.utf8)), radix: 16)
        return String(repeating: "0", count: 8 - digits.count) + digits
    }

    static func needed(_ id: UUID) -> CatalogLog { CatalogLog(id: id, state: .needed) }
    static func unused(_ id: UUID) -> CatalogLog { CatalogLog(id: id, state: .unused) }

    /// The start of a catalog file, when it has room for a note.
    private static func start(of catalog: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: catalog) else { return nil }
        defer { handle.compatClose() }
        guard let start = try? handle.compatRead(upToCount: length), start.count == length,
              start.prefix(opening.count) == opening, start.suffix(closing.count) == closing else { return nil }
        return start
    }

    /// Whether there is a note that cannot be read. Nothing follows from it then.
    static func isDamaged(in catalog: URL) -> Bool {
        guard let start = start(of: catalog) else { return false }
        return read(from: catalog) == nil && start.dropFirst(opening.count).dropLast(closing.count).contains { $0 != 0x20 }
    }

    /// Nil when nothing is known: there is no log with an id, or an older version saved the catalog.
    static func read(from catalog: URL) -> CatalogLog? {
        start(of: catalog).flatMap { CatalogLog(text: String(decoding: $0.dropFirst(opening.count).dropLast(closing.count), as: UTF8.self)) }
    }

    /// A new catalog that replaces the one at `url` keeps its note. Only `write(to:)` changes it.
    static func keepingNote(of url: URL, in catalog: Data) -> Data {
        let start = start(of: url) ?? opening + Data(repeating: 0x20, count: textLength) + closing
        return start + catalog.dropFirst()
    }

    /// The note is in the file, but its sync failed. Nobody knows which one is there after a power loss.
    struct NotSynced: LocalizedError {
        let cause: Error
        var errorDescription: String? { "The note about the log could not be saved in the catalog: \(cause.localizedDescription)" }
    }

    #if DEBUG
    /// Test-only: runs after the note was written, in front of its sync.
    nonisolated(unsafe) static var beforeSyncForTests: (() throws -> Void)?
    #endif

    /// Changes the note of a catalog, and syncs it. Throws `NotSynced` when the new note can be there all the same.
    /// - Parameter makeRoom: saves a catalog of an older version again, which gives it room for the note.
    func write(to catalog: URL, makeRoom: () throws -> Void) throws {
        try Self.oneAtATime(catalog) { try writeAlone(to: catalog, makeRoom: makeRoom) }
    }

    /// Saving a catalog reads the note, and replaces the file a moment later. A note that is written in between would be
    /// lost, so only one of them runs at a time, also when they come from different queues. `body` must not wait for a
    /// queue. Recursive, because `makeRoom` saves the catalog.
    static func oneAtATime<T>(_ catalog: URL, _ body: () throws -> T) rethrows -> T {
        let lock = locks[Int(UInt(bitPattern: catalog.path.hashValue) % UInt(locks.count))]
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
    private static let locks = (0..<32).map { _ in NSRecursiveLock() }

    private func writeAlone(to catalog: URL, makeRoom: () throws -> Void) throws {
        #if DEBUG
        if ProcessInfo.processInfo.environment["BLAZEDB_FORCE_LAYOUT_SAVE_FAILURE"] == "1" { throw CocoaError(.fileWriteNoPermission) }
        #endif
        if Self.start(of: catalog) == nil { try makeRoom() }
        guard Self.start(of: catalog) != nil else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: catalog.path]) }
        try put(into: catalog)
    }

    private func put(into catalog: URL) throws {
        let handle = try FileHandle(forUpdating: catalog)
        defer { handle.compatClose() }
        // All of it is in the first block of the file, so a power loss leaves the old note or this one.
        let note = Data(text.utf8)
        let written = note.withUnsafeBytes { bytes -> Int in
            guard let base = bytes.baseAddress else { return 0 }
            return pwrite(handle.fileDescriptor, base, note.count, off_t(Self.opening.count))
        }
        let failure = CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: catalog.path])
        guard written >= 0 else { throw failure }
        do {
            #if DEBUG
            try Self.beforeSyncForTests?()
            #endif
            guard written == note.count else { throw failure }
            try BlazeAuthoritativeFileOps.syncInOrder(handle.fileDescriptor)
        } catch {
            throw NotSynced(cause: error)
        }
    }

    /// Copies the catalog of a database for a copy that is complete without a log.
    /// - Parameter undoing: true for a copy that takes back what is written to this log from now on. A backup gets an id
    ///   that no log has.
    static func copyCatalog(at source: URL, to target: URL, undoing: Bool) throws {
        try BlazeAuthoritativeFileOps.copyFile(at: source, to: target)
        guard start(of: target) != nil else { return }
        let note = undoing ? read(from: source).map { CatalogLog(id: $0.id, state: .undone) } : nil
        do {
            // A write protected catalog has a write protected copy.
            let mode = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber
            let isProtected = mode.map { $0.intValue & 0o200 == 0 } ?? false
            if isProtected { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path) }
            defer { if isProtected, let mode { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: target.path) } }
            try (note ?? unused(UUID())).put(into: target)
        } catch {
            // With the note of the original it would ask for a log that the copy does not have.
            BlazeAuthoritativeFileOps.removeItemIfExists(at: target, context: "copyCatalog(failed)")
            throw error
        }
    }
}
