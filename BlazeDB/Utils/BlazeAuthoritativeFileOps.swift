//
//  BlazeAuthoritativeFileOps.swift
//  BlazeDB
//
//  Centralized best-effort file removal with explicit logging (Pass 6).
//

import Foundation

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
