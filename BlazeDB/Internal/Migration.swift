//  Migration.swift
//  BlazeDB
//  Created by Michael Danylchuk on 6/22/25.


import Foundation

extension BlazeDBClient {

    /// Runs migration logic if the DB file's schema version is outdated
    func performMigrationIfNeeded() throws {
        let currentVersion = 1
        let existingVersion = try loadSchemaVersion()

        if existingVersion < currentVersion {
            let backupURLs = try backupBeforeMigration(version: existingVersion)
            try autoMigrateFields()
            try saveSchemaVersion(currentVersion)
            
            // Migration succeeded — remove backup files (they were only needed for rollback)
            try? FileManager.default.removeItem(at: backupURLs.blazedb)
            try? FileManager.default.removeItem(at: backupURLs.meta)
        }
    }

    /// 🧠 Reads schema version from the DB file or defaults to 0
    private func loadSchemaVersion() throws -> Int {
        let meta = try collection.fetchMeta()
        return meta["schemaVersion"]?.intValue ?? 0
    }

    /// 💾 Writes the schema version to the meta section
    private func saveSchemaVersion(_ version: Int) throws {
        // updateMeta replaces the whole map, so carry the other keys over.
        var meta = try collection.fetchMeta()
        meta["schemaVersion"] = .int(version)
        try collection.updateMeta(meta)
    }

    /// 🛡️ Backup DB file before applying migration, returns backup URLs for cleanup
    private func backupBeforeMigration(version: Int) throws -> (blazedb: URL, meta: URL) {
        let dir = fileURL.deletingLastPathComponent()
        let uuid = UUID().uuidString
        let backupURL = dir.appendingPathComponent("backup_v\(version)_\(uuid).blazedb")
        let backupMetaURL = dir.appendingPathComponent("backup_v\(version)_\(uuid).meta")
        
        // Copy database file
        try BlazeAuthoritativeFileOps.copyFile(at: fileURL, to: backupURL)
        
        // Copy meta file if it exists
        if FileManager.default.fileExists(atPath: metaURL.path) {
            try? CatalogLog.copyCatalog(at: metaURL, to: backupMetaURL, undoing: false)
        }
        
        return (backupURL, backupMetaURL)
    }

    /// ⚙️ Automatically reconciles field additions/removals
    private func autoMigrateFields() throws {
        let allRecords = try fetchAll()
        var updated = 0

        for record in allRecords {
            guard let id = record.storage["id"]?.uuidValue else { continue }
            var migrated = record.storage

            // Example: Add new field if missing
            if migrated["createdAt"] == nil {
                migrated["createdAt"] = .date(Date())
            }

            // Example: Rename fields
            // if migrated.removeValue(forKey: "oldField") != nil {
            //     migrated["newField"] = .string("migrated")
            // }

            if migrated != record.storage {
                try update(id: id, with: BlazeDataRecord(migrated))
                updated += 1
            }
        }

        BlazeLogger.info("Migration updated \(updated) records")
    }
}
