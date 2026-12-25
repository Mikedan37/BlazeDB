import BlazeDB
import Foundation
import os

/// The one place that knows the name of the database and where its password comes from.
enum JournalDatabase {
    private static let name = "journal"

    /// Opens the encrypted file. On the first launch it creates the file and the password.
    static func open() throws -> BlazeDBClient {
        do {
            return try BlazeDB.open(name: name, password: DatabasePassword.loadOrCreate())
        } catch {
            Logger().error("Could not open the journal: \(error)")
            throw error
        }
    }

    /// Renames the files of a journal that does not open, so `open()` starts a new one. Nothing is deleted.
    static func setAside() throws {
        let files = FileManager.default
        let folder = try files
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .appendingPathComponent("BlazeDB")
        let stamp = Int(Date().timeIntervalSince1970)
        for file in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix(name + ".") {
            try files.moveItem(at: file, to: folder.appendingPathComponent("\(stamp)-\(file.lastPathComponent)"))
        }
    }
}
