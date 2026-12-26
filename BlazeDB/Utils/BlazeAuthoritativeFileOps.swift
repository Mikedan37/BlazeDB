//
//  BlazeAuthoritativeFileOps.swift
//  BlazeDB
//
//  Centralized best-effort file removal with explicit logging (Pass 6).
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

/// Best-effort filesystem operations where silent `try?` would hide failures on recovery/cleanup paths.
enum BlazeAuthoritativeFileOps {
    #if DEBUG
    enum Step { case syncFile, syncFolder, remove }
    /// Test-only: runs before the step. When it throws, the step fails.
    nonisolated(unsafe) static var beforeStepForTests: ((Step, URL) throws -> Void)?
    #endif

    static func syncFolder(of url: URL) throws {
        let folder = url.deletingLastPathComponent()
        #if DEBUG
        try beforeStepForTests?(.syncFolder, folder)
        #endif
        try DurabilityManager.fsyncDirectory(at: folder)
    }

    /// Syncs, and has the drive keep the order: what is written after this must not get there before it.
    static func syncInOrder(_ fd: Int32) throws {
        #if canImport(Darwin)
        // `fsync` leaves the order to the drive here.
        var code = fcntl(fd, F_BARRIERFSYNC) == -1 ? errno : 0
        #else
        var code = fsync(fd) == 0 ? 0 : errno
        #endif
        #if DEBUG
        if let failure = nextOrderedSyncFailsForTests {
            nextOrderedSyncFailsForTests = nil
            code = failure
        }
        #endif
        // Some file systems do not know that call. After any other failure the system may have dropped what it could not
        // write, and a second sync would report success without it.
        if [ENOTSUP, EOPNOTSUPP, EINVAL, ENOTTY].contains(code) { code = fsync(fd) == 0 ? 0 : errno }
        guard code == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
                NSLocalizedDescriptionKey: "Sync failed: \(String(cString: strerror(code)))"
            ])
        }
    }

    #if DEBUG
    /// Test-only: the error of the next sync that has to keep the order.
    nonisolated(unsafe) static var nextOrderedSyncFailsForTests: Int32?
    #endif

    private static func syncAndClose(_ handle: FileHandle, _ url: URL) throws {
        defer { handle.compatClose() }
        #if DEBUG
        try beforeStepForTests?(.syncFile, url)
        #endif
        try handle.compatSynchronize()
    }

    private static func remove(_ url: URL) throws {
        #if DEBUG
        try beforeStepForTests?(.remove, url)
        #endif
        try FileManager.default.removeItem(at: url)
    }

    /// Copies the content also when `source` is a link. `copyItem` would copy the link, and such a backup changes with
    /// the database.
    static func copyFile(at source: URL, to target: URL) throws {
        // A link that leads nowhere cannot be resolved, and would be copied itself.
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: source.path])
        }
        try FileManager.default.copyItem(at: source.resolvingSymlinksInPath(), to: target)
    }

    /// Removes a file so that it stays away after a power loss too. Fine when there is none.
    static func removeForGood(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) { try remove(url) }
        try syncFolder(of: url)
    }

    /// Changes the content of an existing JSON file in place. A crash in between can leave a mix of old and new.
    static func overwriteJSON(_ url: URL, with data: Data) throws {
        let handle = try FileHandle(forUpdating: url)
        do {
            // Spaces cover what is left of longer old content.
            let oldSize = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
            try handle.compatWrite(data + Data(repeating: 0x20, count: max(0, oldSize - data.count)))
        } catch {
            handle.compatClose()
            throw error
        }
        try syncAndClose(handle, url)
    }

    /// Hands files of one folder, and their names in it, over to the drive. Skips missing files.
    static func synchronize(_ urls: [URL]) throws {
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            try syncAndClose(FileHandle(forReadingFrom: url), url)
        }
        if let url = urls.first { try syncFolder(of: url) }
    }

    /// Replaces a file so that after a crash or power loss it has either the old or the new content.
    /// When this throws before the replacement, the old content is still in place.
    static func replace(_ url: URL, with data: Data) throws {
        let temporary = url.appendingPathExtension("new")
        do {
            try data.write(to: temporary)
            try synchronize([temporary])
            guard rename(temporary.path, url.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                    NSLocalizedDescriptionKey: "Could not replace \(url.path): \(String(cString: strerror(errno)))"
                ])
            }
        } catch {
            removeItemIfExists(at: temporary, context: "replace(temporary)")
            throw error
        }
        try syncFolder(of: url)
    }

    /// Removes a file or directory if present. On failure, logs a warning (does not throw).
    static func removeItemIfExists(at url: URL, context: String) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try remove(url)
        } catch {
            BlazeLogger.warn("\(context): could not remove \(url.path): \(error.localizedDescription)")
        }
    }
}
