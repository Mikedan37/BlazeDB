//
//  BlazeDBBackup.swift
//  BlazeDB
//
//  Backup, export, and import functionality
//  Created by Michael Danylchuk on 11/12/25.
//

import Foundation

// MARK: - Export/Import Formats

public enum ExportFormat: Sendable {
    case json
    case cbor
    case blazedb  // Native binary format
}

public enum ImportMode: Sendable {
    case append   // Add to existing data
    case replace  // Clear and replace
    case merge    // Update existing, add new
}

// MARK: - Backup Stats

public struct BackupStats: Sendable {
    public let recordCount: Int
    public let fileSize: Int64
    public let duration: TimeInterval
    public let timestamp: Date
    
    public var description: String {
        """
        Backup Stats:
          Records: \(recordCount)
          Size: \(fileSize / 1024 / 1024) MB
          Duration: \(String(format: "%.2f", duration))s
          Created: \(timestamp.formatted())
        """
    }
}

public struct ImportStats {
    public let recordsImported: Int
    public let recordsSkipped: Int
    public let recordsUpdated: Int
    public let duration: TimeInterval
    
    public var description: String {
        """
        Import Stats:
          Imported: \(recordsImported)
          Skipped: \(recordsSkipped)
          Updated: \(recordsUpdated)
          Duration: \(String(format: "%.2f", duration))s
        """
    }
}

// MARK: - BlazeDBClient Backup Extension

extension BlazeDBClient {
    
    // MARK: - Backup Operations
    
    /// Create a full backup of the database (synchronous)
    ///
    /// Creates a complete copy of the database file and all associated metadata.
    /// The backup is encrypted with the same key as the source database.
    ///
    /// **Safety:** Requires exclusive database access. The database must be open and
    /// have exclusive file lock. Backup will fail if another process has the database open.
    ///
    /// Outside a transaction, it first takes records out of this database whose pages are all empty. A delete leaves them
    /// when the process is killed. `readAll()` names them as `empty` before that.
    ///
    /// - Parameter url: Destination URL for the backup
    /// - Returns: Statistics about the backup operation
    /// - Throws: BlazeDBError if backup fails (e.g., database locked, disk full, permission denied)
    ///
    /// ## Example
    /// ```swift
    /// let backupURL = FileManager.default.temporaryDirectory
    ///     .appendingPathComponent("backup.blazedb")
    /// let stats = try db.backup(to: backupURL)
    /// print("Backed up \(stats.recordCount) records")
    /// ```
    public func backup(to url: URL) throws -> BackupStats {
        BlazeLogger.info("Starting backup to \(url.path)")
        let startTime = Date()
        
        // The copy does not include the WAL, so the main file and the catalog have to be complete
        // and stay as they are until they are copied. persist() also checkpoints.
        writeLock.lock()
        defer { writeLock.unlock() }
        // restore(from:) takes a listed record with empty pages for one whose content is missing, and refuses the backup.
        // 2.8.2 left such records whenever the process was killed soon after a delete.
        // Not in a transaction: its rollback lists them again, and their pages may hold other records by then.
        try ensureNotClosed()
        if transactionIndexMapSnapshot == nil { try collection.removeLeftoversOfDeletes() }
        try persist()

        // What is there is removed below, and a folder would go with everything in it.
        for target in [url] + ["meta", "indexes", "salt", "wal"].map(url.deletingPathExtension().appendingPathExtension) {
            try refuseOwnFile(target)
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: target.path, isDirectory: &isFolder), isFolder.boolValue {
                throw BlazeDBError.invalidInput(reason: "\(target.lastPathComponent) is a folder. The path of a backup names its file.")
            }
        }
        
        // Count records for stats
        let recordCount = try count()
        
        // Remove existing backup if it exists (overwrite behavior)
        if FileManager.default.fileExists(atPath: url.path) {
            // Best-effort remove to avoid TOCTOU races in parallel test environments.
            BlazeAuthoritativeFileOps.removeItemIfExists(at: url, context: "backup(overwrite destination)")
        }
        // Left when the backup before this one was opened and not closed. It does not belong to this one.
        let oldWALURL = url.deletingPathExtension().appendingPathExtension("wal")
        if FileManager.default.fileExists(atPath: oldWALURL.path) { try BlazeAuthoritativeFileOps.removeForGood(oldWALURL) }
        
        // Copy database file
        try BlazeAuthoritativeFileOps.copyFile(at: fileURL, to: url)
        
        // Copy metadata
        let backupMetaURL = url.deletingPathExtension().appendingPathExtension("meta")
        if FileManager.default.fileExists(atPath: metaURL.path) {
            if FileManager.default.fileExists(atPath: backupMetaURL.path) {
                BlazeAuthoritativeFileOps.removeItemIfExists(at: backupMetaURL, context: "backup(stale meta)")
            }
            try CatalogLog.copyCatalog(at: metaURL, to: backupMetaURL, undoing: false)
        }
        
        // Copy indexes if they exist
        let indexesURL = metaURL.deletingPathExtension().appendingPathExtension("indexes")
        let backupIndexesURL = backupMetaURL.deletingPathExtension().appendingPathExtension("indexes")
        if FileManager.default.fileExists(atPath: indexesURL.path) {
            if FileManager.default.fileExists(atPath: backupIndexesURL.path) {
                BlazeAuthoritativeFileOps.removeItemIfExists(at: backupIndexesURL, context: "backup(stale indexes)")
            }
            try BlazeAuthoritativeFileOps.copyFile(at: indexesURL, to: backupIndexesURL)
        }

        // Copy per-database KDF salt sidecar (required to derive the same key after restore/open).
        let saltURL = fileURL.deletingPathExtension().appendingPathExtension("salt")
        let backupSaltURL = url.deletingPathExtension().appendingPathExtension("salt")
        if FileManager.default.fileExists(atPath: saltURL.path) {
            if FileManager.default.fileExists(atPath: backupSaltURL.path) {
                BlazeAuthoritativeFileOps.removeItemIfExists(at: backupSaltURL, context: "backup(stale salt)")
            }
            try BlazeAuthoritativeFileOps.copyFile(at: saltURL, to: backupSaltURL)
        }
        
        // Get aggregate backup size (main + metadata + optional indexes + optional salt).
        func fileSize(at path: String) -> Int64 {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = attrs[.size] as? Int64 else {
                return 0
            }
            return size
        }
        let fileSize =
            fileSize(at: url.path) +
            fileSize(at: backupMetaURL.path) +
            fileSize(at: backupIndexesURL.path) +
            fileSize(at: backupSaltURL.path)
        
        let duration = Date().timeIntervalSince(startTime)
        
        let stats = BackupStats(
            recordCount: recordCount,
            fileSize: fileSize,
            duration: duration,
            timestamp: Date()
        )
        
        BlazeLogger.info("Backup complete: \(recordCount) records, \(fileSize / 1024 / 1024) MB, \(String(format: "%.2f", duration))s")
        return stats
    }
    
    /// Create a full backup of the database (async - convenience wrapper)
    ///
    /// Creates a complete copy of the database file and all associated metadata.
    /// The backup is encrypted with the same key as the source database.
    ///
    /// - Parameter url: Destination URL for the backup
    /// - Returns: Statistics about the backup operation
    /// - Throws: BlazeDBError if backup fails
    ///
    /// ## Example
    /// ```swift
    /// let backupURL = FileManager.default.temporaryDirectory
    ///     .appendingPathComponent("ashpile-backup.blazedb")
    /// let stats = try await db.backup(to: backupURL)
    /// print(stats.description)
    /// ```
    public func backup(to url: URL) async throws -> BackupStats {
        // Delegate to synchronous version
        return try await Task { try backup(to: url) }.value
    }
    
    /// Restore database from a backup (synchronous)
    ///
    /// Replaces the current database with a backup file.
    /// **WARNING:** This destroys current data! Use with caution.
    ///
    /// **Safety:** Requires exclusive database access. The database must be open and
    /// have exclusive file lock. Restore will fail if another process has the database open.
    /// The backup file must exist and be readable. The backup must use the same encryption
    /// key as the current database.
    ///
    /// When a record of the backup cannot be read, restore throws and the current database stays as it is. To save
    /// what is left of a damaged backup, use ``recoverDatabase(at:password:to:)``.
    ///
    /// A backup of a database that already had an unreadable record is refused for the same reason. ``verifyBackup(at:)``
    /// tells you right after the backup, while the original is still there.
    ///
    /// - Parameter url: URL of the backup file
    /// - Throws: BlazeDBError if restore fails (e.g., backup not found, wrong encryption key, database locked)
    ///
    /// ## Example
    /// ```swift
    /// try db.restore(from: backupURL)
    /// print("Database restored from backup")
    /// ```
    public func restore(from url: URL) throws {
        BlazeLogger.warn("RESTORE: This will replace current database!")
        
        // Verify backup file exists
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw BlazeDBError.recordNotFound(
                id: nil,
                collection: nil,
                suggestion: "Backup file not found at \(url.path)"
            )
        }
        
        // Restoring replaces this file, so it cannot be the source as well.
        try refuseOwnFile(url)

        // Verify backup metadata exists
        let backupMetaURL = url.deletingPathExtension().appendingPathExtension("meta")
        guard FileManager.default.fileExists(atPath: backupMetaURL.path) else {
            throw BlazeDBError.corruptedData(
                location: "backup metadata",
                reason: "Backup metadata file not found at \(backupMetaURL.path). Backup may be incomplete."
            )
        }
        
        // Check the backup before touching this database: same key, and a catalog that loads.
        try requireSameSalt(asBackupAt: url)
        do {
            _ = try StorageLayout.loadSecure(from: backupMetaURL, signingKey: encryptionKey, password: password, salt: kdfSalt)
        } catch {
            throw StorageLayout.openFailure(for: error, metaURL: backupMetaURL)
        }
        try requireNoLogOf(backupAt: url)
        // Then all of it, on a copy, so that a damaged backup is refused while this database is open and stays untouched.
        do {
            if let problem = try problemOfBackup(at: url) { throw problem }
        } catch let error as NoPlaceForACopy {
            // The same check runs again below, before the old database is given up.
            BlazeLogger.warn("Could not check a copy of the backup first: \(error.reason.localizedDescription)")
        }

        writeLock.lock()
        defer { writeLock.unlock() }
        guard transactionIndexMapSnapshot == nil else {
            throw BlazeDBError.transactionFailed("Cannot restore while a transaction is open; commit or rollback first")
        }

        // Keep the current database as a transaction backup until the restored one is open. After
        // a crash or an error in between, that backup is put back.
        try persist(keepingLog: true)
        // As in vacuum(): the emptied WAL has to be synced before the files are replaced.
        try collection.store.synchronize()
        try createDurableTransactionBackups()
        // The database has no owner while its files are replaced, so keep other opens out.
        let swapLock = try FileSwapLock(for: fileURL, operation: "restore")
        defer { swapLock.release() }
        try writeDurableTransactionState(phase: Self.openPhase)
        // Readers can use the collection as soon as it is assigned, so everything else comes first.
        func useFiles(validating: Bool) throws {
            let opened = try openCollection(at: fileURL, metaURL: metaURL, validating: validating)
            do { try opened.takeOverMemoryOnlyIndexes(of: collection) } catch { try? opened.close(); throw error }
            collection = opened
        }
        do {
            try collection.close()
            try replaceFiles(withDatabaseAt: url)
            // The signature of the catalog does not show that the data file is whole.
            try useFiles(validating: true)
        } catch {
            BlazeLogger.error("Restore failed, putting the previous database back: \(error)")
            try restoreDurableTransactionBackup()
            try useFiles(validating: false)
            throw error
        }
        do {
            try clearDurableTransactionArtifacts()
        } catch {
            requireReopen()
            throw error
        }
        QueryCache.shared.clearAll()
        
        BlazeLogger.info("Database restored from backup")
    }
    
    private func replaceFiles(withDatabaseAt backup: URL) throws {
        for ext in [nil, "meta", "indexes"] as [String?] {
            let source = ext.map { backup.deletingPathExtension().appendingPathExtension($0) } ?? backup
            let target = ext.map { fileURL.deletingPathExtension().appendingPathExtension($0) } ?? fileURL
            let mode = (try? FileManager.default.attributesOfItem(atPath: target.resolvingSymlinksInPath().path))?[.posixPermissions]
            BlazeAuthoritativeFileOps.removeItemIfExists(at: target, context: "restore(replace)")
            guard FileManager.default.fileExists(atPath: source.path) else {
                if ext == "indexes" { continue }
                // The drive with the backup is gone, for example. Without this, an empty database would be opened.
                throw BlazeDBError.corruptedData(location: "backup", reason: "\(source.lastPathComponent) is missing")
            }
            try copyUnlocked(source, to: target)
            let handle = try FileHandle(forUpdating: target)
            defer { handle.compatClose() }
            try handle.compatSynchronize()
            // Who could open the database before still can.
            if let mode { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: target.path) }
        }
    }

    /// Opens this database's files again, or a copy of a backup of it.
    private func openCollection(at url: URL, metaURL: URL, validating: Bool) throws -> DynamicCollection {
        let reopened = try DynamicCollection(
            store: PageStore(fileURL: url, key: encryptionKey),
            metaURL: metaURL,
            project: project,
            encryptionKey: encryptionKey,
            password: password,
            kdfSalt: kdfSalt
        )
        if validating {
            // Before MVCC takes over the list of free pages, or a wrong one stays in the file.
            do { try reopened.validateRestoredContents() } catch { try? reopened.close(); throw error }
        }
        reopened.mvccEnabled = collection.mvccEnabled
        reopened.resyncMVCCWithCatalog()
        return reopened
    }

    /// Throws when the path leads to a file of this open database, also over a link or with other letter case. Writing
    /// there would destroy the database.
    internal func refuseOwnFile(_ url: URL) throws {
        func identity(_ url: URL) -> [NSNumber]? {
            guard let file = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path),
                  let volume = file[.systemNumber] as? NSNumber, let number = file[.systemFileNumber] as? NSNumber else { return nil }
            return [volume, number]
        }
        guard let target = identity(url) else { return }
        let base = fileURL.deletingPathExtension()
        for own in [fileURL, metaURL] + ["indexes", "salt", "wal"].map(base.appendingPathExtension) where identity(own) == target {
            throw BlazeDBError.invalidInput(reason: "\(url.lastPathComponent) is a file of the open database itself. Use another path.")
        }
    }

    /// Restore database from a backup (async - convenience wrapper)
    ///
    /// Replaces the current database with a backup file.
    /// **WARNING:** This destroys current data! Use with caution.
    ///
    /// - Parameter url: URL of the backup file
    /// - Throws: BlazeDBError if restore fails
    ///
    /// ## Example
    /// ```swift
    /// try await db.restore(from: backupURL)
    /// print("Database restored from backup")
    /// ```
    public func restore(from url: URL) async throws {
        // Delegate to synchronous version
        try await Task { try restore(from: url) }.value
    }
    
    // MARK: - Export Operations
    
    /// Export all database records to a portable format
    ///
    /// Exports can be used for:
    /// - Data migration to other systems
    /// - External analysis
    /// - Version control
    /// - Sharing datasets
    ///
    /// - Parameter format: Export format (json, cbor, or native)
    /// - Returns: Encoded data
    /// - Throws: BlazeDBError if export fails
    ///
    /// ## Example
    /// ```swift
    /// // Export as JSON
    /// let jsonData = try await db.export(format: .json)
    /// try jsonData.write(to: documentsURL.appendingPathComponent("data.json"))
    ///
    /// // Export as CBOR (more efficient)
    /// let cborData = try await db.export(format: .cbor)
    /// ```
    public func export(format: ExportFormat = .json) async throws -> Data {
        BlazeLogger.info("📤 Exporting database in \(format) format")
        
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let allRecords = try self.recordsForExport()
                    
                    let data: Data
                    switch format {
                    case .json:
                        data = try JSONEncoder().encode(allRecords)
                        
                    case .cbor:
                        // CBOR not used anymore, use JSON
                        BlazeLogger.warn("CBOR format deprecated, using JSON instead")
                        data = try JSONEncoder().encode(allRecords)
                        
                    case .blazedb:
                        // Native format: Just copy the database
                        data = try Data(contentsOf: self.fileURL)
                    }
                    
                    BlazeLogger.info("✅ Exported \(allRecords.count) records (\(data.count) bytes)")
                    continuation.resume(returning: data)
                } catch {
                    BlazeLogger.error("❌ Export failed: \(error)")
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    /// Export specific records matching a query
    ///
    /// - Parameters:
    ///   - predicate: Filter closure for records to export
    ///   - format: Export format
    /// - Returns: Encoded data of matching records
    ///
    /// ## Example
    /// ```swift
    /// // Export only open bugs
    /// let openBugsData = try await db.export(
    ///     where: { $0.storage["status"]?.stringValue == "open" },
    ///     format: .json
    /// )
    /// ```
    public func export(
        where predicate: @escaping @Sendable (BlazeDataRecord) -> Bool,
        format: ExportFormat = .json
    ) async throws -> Data {
        BlazeLogger.info("📤 Exporting filtered records in \(format) format")
        
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let allRecords = try self.recordsForExport()
                    let filtered = allRecords.filter(predicate)
                    
                    let data: Data
                    switch format {
                    case .json:
                        data = try JSONEncoder().encode(filtered)
                    case .cbor:
                        // CBOR not used anymore, use JSON
                        BlazeLogger.warn("CBOR format deprecated, using JSON instead")
                        data = try JSONEncoder().encode(filtered)
                    case .blazedb:
                        // For filtered export, use JSON
                        data = try JSONEncoder().encode(filtered)
                    }
                    
                    BlazeLogger.info("✅ Exported \(filtered.count) filtered records (\(data.count) bytes)")
                    continuation.resume(returning: data)
                } catch {
                    BlazeLogger.error("❌ Export failed: \(error)")
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    // MARK: - Import Operations
    
    /// Import records from exported data
    ///
    /// - Parameters:
    ///   - data: Exported data to import
    ///   - format: Format of the data
    ///   - mode: Import mode (append, replace, or merge)
    /// - Returns: Import statistics
    /// - Throws: BlazeDBError if import fails
    ///
    /// ## Example
    /// ```swift
    /// // Import from JSON
    /// let jsonData = try Data(contentsOf: backupURL)
    /// let stats = try await db.import(from: jsonData, format: .json, mode: .append)
    /// print("Imported \(stats.recordsImported) records")
    /// ```
    public func `import`(
        from data: Data,
        format: ExportFormat = .json,
        mode: ImportMode = .append
    ) async throws -> ImportStats {
        BlazeLogger.info("📥 Importing data in \(format) format (mode: \(mode))")
        let startTime = Date()
        
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    // Decode records
                    let records: [BlazeDataRecord]
                    switch format {
                    case .json:
                        records = try JSONDecoder().decode([BlazeDataRecord].self, from: data)
                    case .cbor:
                        // CBOR not used anymore, use JSON
                        BlazeLogger.warn("CBOR format deprecated, using JSON instead")
                        records = try JSONDecoder().decode([BlazeDataRecord].self, from: data)
                    case .blazedb:
                        // Native format import not supported in this mode
                        throw BlazeDBError.invalidData(reason: "Native .blazedb format requires restore() method")
                    }
                    
                    var imported = 0
                    var skipped = 0
                    var updated = 0
                    
                    // Handle import mode
                    if mode == .replace {
                        // Delete all existing records
                        let existingCount = try self.count()
                        _ = try self.deleteMany(where: { _ in true })
                        BlazeLogger.debug("Deleted \(existingCount) existing records for replace mode")
                    }
                    
                    // Import records
                    for record in records {
                        // Check if record has ID
                        if let existingID = record.storage["id"]?.uuidValue {
                            if mode == .merge {
                                // Try to fetch existing
                                if try self.fetch(id: existingID) != nil {
                                    // Update existing
                                    try self.update(id: existingID, with: record)
                                    updated += 1
                                } else {
                                    // Insert new
                                    _ = try self.insert(record, id: existingID)
                                    imported += 1
                                }
                            } else {
                                // Append mode: check for duplicates
                                if try self.fetch(id: existingID) != nil {
                                    skipped += 1
                                } else {
                                    _ = try self.insert(record, id: existingID)
                                    imported += 1
                                }
                            }
                        } else {
                            // No ID: always insert as new
                            _ = try self.insert(record)
                            imported += 1
                        }
                    }
                    
                    let duration = Date().timeIntervalSince(startTime)
                    
                    let stats = ImportStats(
                        recordsImported: imported,
                        recordsSkipped: skipped,
                        recordsUpdated: updated,
                        duration: duration
                    )
                    
                    BlazeLogger.info("✅ Import complete: \(stats.description)")
                    continuation.resume(returning: stats)
                    
                } catch {
                    BlazeLogger.error("❌ Import failed: \(error)")
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    // MARK: - Incremental Backup
    
    /// Create incremental backup (only records changed since last backup)
    ///
    /// - Parameters:
    ///   - url: Destination URL
    ///   - date: Only export records created or updated after this date. If the app sets `createdAt` or
    ///     `created_at` itself, that counts as the creation date, so a new record with an older date is left out.
    /// - Returns: Backup statistics
    ///
    /// ## Example
    /// ```swift
    /// // Backup last 24 hours of changes
    /// let yesterday = Date().addingTimeInterval(-86400)
    /// let stats = try await db.incrementalBackup(to: incrementalURL, since: yesterday)
    /// ```
    public func incrementalBackup(to url: URL, since date: Date) async throws -> BackupStats {
        BlazeLogger.info("🔄 Creating incremental backup (since \(date))")
        let startTime = Date()
        
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    // Fetch all records and filter by modification date
                    let allRecords = try self.recordsForExport()
                    let changedRecords = allRecords.filter { record in
                        // BlazeDB sets createdAt and updatedAt itself. An app's own created_at counts instead of createdAt.
                        func time(_ field: String) -> Date? { record.storage[field]?.dateValue }
                        return [time("updatedAt"), time("updated_at"), time("created_at") ?? time("createdAt")]
                            .contains { $0.map { $0 > date } ?? false }
                    }
                    
                    // Export as JSON
                    try self.refuseOwnFile(url)
                    let data = try JSONEncoder().encode(changedRecords)
                    try data.write(to: url.resolvingSymlinksInPath(), options: .atomic)
                    
                    let duration = Date().timeIntervalSince(startTime)
                    
                    let stats = BackupStats(
                        recordCount: changedRecords.count,
                        fileSize: Int64(data.count),
                        duration: duration,
                        timestamp: Date()
                    )
                    
                    BlazeLogger.info("✅ Incremental backup: \(changedRecords.count) records (\(data.count) bytes)")
                    continuation.resume(returning: stats)
                    
                } catch {
                    BlazeLogger.error("❌ Incremental backup failed: \(error)")
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    // MARK: - Verification
    
    /// Check that `restore(from:)` of this database would accept a backup
    ///
    /// Checks the signature of the catalog, and reads every record with all of its pages. It works on a temporary
    /// copy, so the backup itself is not changed, and keeps one record in memory at a time.
    ///
    /// - Parameter url: Backup file URL
    /// - Returns: False if a file is missing, the backup belongs to a database with another key, a record
    ///   cannot be read, or the files are a copy of a database that was not closed
    /// - Throws: An error if the backup could not be checked, for example because the disk is full
    ///
    /// ## Example
    /// ```swift
    /// if try await db.verifyBackup(at: backupURL) {
    ///     print("Backup is valid!")
    /// }
    /// ```
    public func verifyBackup(at url: URL) async throws -> Bool {
        BlazeLogger.info("🔍 Verifying backup at \(url.path)")

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try self.isIntactBackup(at: url) })
            }
        }
    }

    private func isIntactBackup(at url: URL) throws -> Bool {
        do {
            if let problem = try problemOfBackup(at: url) {
                BlazeLogger.warn("❌ Backup verification failed: \(problem)")
                return false
            }
        } catch let error as NoPlaceForACopy {
            throw error.reason
        }
        BlazeLogger.info("✅ Backup verified")
        return true
    }

    /// The files can be a copy of a database that was open or was killed. A restore uses only the data file and the catalog.
    private func requireNoLogOf(backupAt url: URL) throws {
        let base = url.deletingPathExtension()
        guard CatalogLog.read(from: base.appendingPathExtension("meta"))?.isNeeded == true else { return }
        let log = base.appendingPathExtension("wal").lastPathComponent
        throw BlazeDBError.corruptedData(
            location: url.path,
            reason: "these files are from a database that was not closed, so its latest writes can be in \(log) only, which is not "
                + "read here; no data was changed. Open them once as a database, with \(log) next to them, and close it. Then use "
                + "them again"
        )
    }

    /// The disk is full, or there is no temporary folder that can be written.
    private struct NoPlaceForACopy: Error { let reason: Error }

    /// Why `restore(from:)` would refuse this backup, or nil. It opens a copy, so nothing next to the backup changes.
    /// Throws when that copy cannot be made.
    private func problemOfBackup(at url: URL) throws -> Error? {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("blazedb-verify-\(UUID().uuidString)")
        // The catalog holds values of indexed fields, and others can read the temporary folder on Linux.
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw NoPlaceForACopy(reason: error)
        }
        defer { BlazeAuthoritativeFileOps.removeItemIfExists(at: folder, context: "problemOfBackup") }

        let copy = folder.appendingPathComponent("backup.blazedb")
        let copyMeta = folder.appendingPathComponent("backup.meta")
        for (source, target) in [(url, copy), (url.deletingPathExtension().appendingPathExtension("meta"), copyMeta)] {
            guard fm.fileExists(atPath: source.path) else {
                return BlazeDBError.corruptedData(location: "backup", reason: "\(source.lastPathComponent) is missing")
            }
            do { try copyUnlocked(source, to: target) } catch where Self.isOutOfSpace(error) { throw NoPlaceForACopy(reason: error) }
        }
        do {
            try requireSameSalt(asBackupAt: url)
            _ = try StorageLayout.loadSecure(from: copyMeta, signingKey: encryptionKey, password: password, salt: kdfSalt)
            try requireNoLogOf(backupAt: url)
            let backup = try openCollection(at: copy, metaURL: copyMeta, validating: true)
            try? backup.close()
            return nil
        } catch where Self.isOutOfSpace(error) {
            throw NoPlaceForACopy(reason: error)
        } catch {
            return error
        }
    }

    /// A file of its own that can be changed: not a link to the source, and without its write protection or the lock
    /// that the Finder can put on a file.
    private func copyUnlocked(_ source: URL, to target: URL) throws {
        try BlazeAuthoritativeFileOps.copyFile(at: source, to: target)
        #if canImport(Darwin)
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: target.path)
        #endif
        // Some file systems have no permissions. Opening the file fails later if it matters.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    private static func isOutOfSpace(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? Error).map(isOutOfSpace) ?? false
    }

    private func requireSameSalt(asBackupAt url: URL) throws {
        let backupSalt = try? Data(contentsOf: url.deletingPathExtension().appendingPathExtension("salt"))
        if let backupSalt, backupSalt != kdfSalt {
            throw BlazeDBError.invalidInput(reason: "The backup belongs to a database with a different .salt file, so its key differs. Open the backup directly instead.")
        }
    }
}

// MARK: - Internal Helpers

extension BlazeDocumentField {
    /// Helper for export
    var exportValue: Any {
        switch self {
        case .string(let v): return v
        case .int(let v): return v
        case .double(let v): return v
        case .bool(let v): return v
        case .date(let v): return v.timeIntervalSince1970
        case .uuid(let v): return v.uuidString
        case .data(let v): return v.base64EncodedString()
        case .array(let v): return v.map { $0.exportValue }
        case .dictionary(let v): return v.mapValues { $0.exportValue }
        case .vector(let v): return v
        case .null: return NSNull()
        }
    }
}

