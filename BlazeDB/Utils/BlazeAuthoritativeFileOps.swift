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
    /// Hands files of one folder, and their names in it, over to the drive. Skips missing files.
    static func synchronize(_ urls: [URL]) throws {
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { handle.compatClose() }
            try handle.compatSynchronize()
        }
        if let folder = urls.first?.deletingLastPathComponent() {
            try DurabilityManager.fsyncDirectory(at: folder)
        }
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
        try DurabilityManager.fsyncDirectory(at: url.deletingLastPathComponent())
    }

    /// Removes a file or directory if present. On failure, logs a warning (does not throw).
    static func removeItemIfExists(at url: URL, context: String) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        do {
            try fm.removeItem(at: url)
        } catch {
            BlazeLogger.warn("\(context): could not remove \(url.path): \(error.localizedDescription)")
        }
    }
}
