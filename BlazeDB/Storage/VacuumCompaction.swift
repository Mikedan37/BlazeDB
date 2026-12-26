//
//  VacuumCompaction.swift
//  BlazeDB
//
//  VACUUM operation: Compact database by removing deleted/obsolete data
//
//  Similar to SQLite's VACUUM command - rewrites the database file
//  to reclaim wasted space from deleted records.
//
//  Created: 2025-11-13
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Storage health information
public struct StorageHealth {
    public let fileSizeBytes: Int
    public let activeDataBytes: Int
    public let wastedSpaceBytes: Int
    public let totalPages: Int
    public let activePages: Int
    /// Pages no live record uses, including MVCC pages waiting to be reused.
    /// `wastedSpaceBytes` leaves those reusable pages out while MVCC is on.
    public let obsoletePages: Int
    
    public var wastedPercentage: Double {
        guard fileSizeBytes > 0 else { return 0 }
        return Double(wastedSpaceBytes) / Double(fileSizeBytes)
    }
    
    public var needsVacuum: Bool {
        wastedPercentage > 0.5  // >50% wasted
    }
    
    public var description: String {
        """
        Storage Health:
          File size:       \(fileSizeBytes / 1_000_000) MB
          Active data:     \(activeDataBytes / 1_000_000) MB
          Wasted space:    \(wastedSpaceBytes / 1_000_000) MB (\(String(format: "%.1f", wastedPercentage * 100))%)
          Total pages:     \(totalPages)
          Active pages:    \(activePages)
          Obsolete pages:  \(obsoletePages)
          Needs VACUUM:    \(needsVacuum ? "⚠️ YES" : "✅ NO")
        """
    }
}

extension BlazeDBClient {
    
    // MARK: - Storage Health
    
    /// Get current storage health metrics
    public func getStorageHealth() throws -> StorageHealth {
        let collection = self.collection
        return try collection.queue.sync {
            // Get file size
            let fileSize = try collection.store.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let layout = try collection.loadLayoutForMutation()
            
            let activePages = Set(collection.indexMap.values.flatMap { $0 }).count
            let pageGCStats = collection.versionManager.pageGC.getStats()
            let persistedDeletedPages = layout.deletedPages.count
            
            // Both pools hold pages no live record uses, so both are obsolete. Only
            // persisted deleted pages count as waste while MVCC is on: its free pages are
            // reused by the next writes, and counting them would trigger auto-vacuum
            // after normal update/GC churn (free list ≫ active data).
            let pageSize = 4096
            let totalPages = fileSize / pageSize
            let freeMVCCPages = pageGCStats.freePagesAvailable
            let obsoletePages = persistedDeletedPages + freeMVCCPages
            let wastedPages = persistedDeletedPages + (collection.mvccEnabled ? 0 : freeMVCCPages)
            
            let activeDataBytes = activePages * pageSize
            let wastedBytes = wastedPages * pageSize
            
            return StorageHealth(
                fileSizeBytes: fileSize,
                activeDataBytes: activeDataBytes,
                wastedSpaceBytes: wastedBytes,
                totalPages: totalPages,
                activePages: activePages,
                obsoletePages: obsoletePages
            )
        }
    }
    
    /// Print storage health to console
    public func printStorageHealth() throws {
        let health = try getStorageHealth()
        BlazeLogger.debug("\n" + health.description)
    }
    
    // MARK: - VACUUM Operation
    
    /// Compact the database by removing deleted/obsolete data (CRASH-SAFE)
    ///
    /// This operation:
    /// 1. Creates a new database file
    /// 2. Copies only active records
    /// 3. Persists and fsyncs new file
    /// 4. Atomically replaces old file with new
    /// 5. Recovers from crashes at any point
    ///
    /// CRASH SAFETY:
    /// - Old file kept as backup until new file confirmed
    /// - Atomic file replacement (POSIX rename)
    /// - Recovery on startup if crash during VACUUM
    /// - Write-ahead log for VACUUM operation
    ///
    /// WARNING: This is a blocking operation that can take seconds/minutes.
    /// Run during maintenance windows or show progress UI.
    ///
    /// - Returns: Bytes reclaimed
    @discardableResult
    public func vacuum() throws -> Int {
        try ensureNotClosed()

        // Exclude writers / txn commit paths for the whole storage swap (#295).
        // `writeLock` is recursive so nested client helpers remain safe.
        writeLock.lock()
        defer { writeLock.unlock() }

        vacuumLock.lock()
        guard !isVacuuming else {
            vacuumLock.unlock()
            throw BlazeDBError.databaseLocked(
                operation: "VACUUM",
                timeout: nil
            )
        }
        isVacuuming = true
        vacuumLock.unlock()
        
        defer {
            vacuumLock.lock()
            isVacuuming = false
            vacuumLock.unlock()
        }

        guard transactionIndexMapSnapshot == nil else {
            throw BlazeDBError.transactionFailed(
                "Cannot VACUUM while a transaction is open; commit or rollback first"
            )
        }

        let activeCollection = collection

        let reclaimed = try activeCollection.queue.sync(flags: .barrier) {
            let collection = activeCollection
            // From here on, readers wait for the new collection instead of picking up this one.
            // We own the queue, so no thread that holds it can be waiting for this lock.
            collectionLock.lock()
            defer { collectionLock.unlock() }
            BlazeLogger.info("🗑️ VACUUM: Starting CRASH-SAFE database compaction...")

            let startTime = Date()

            // Flush WAL commits and checkpoint before measuring / copying.
            // Commits are durable in the WAL after synchronize(); the main file
            // stays empty until checkpoint (see WALCommitBoundaryTests).
            // We're already inside queue.sync(.barrier), so call store/layout directly.
            try collection.store.synchronize()
            try collection.saveLayout()
            try collection.store.checkpoint()
            // The emptied WAL has to be synced before the files are replaced. After a power loss, the old one would
            // be replayed over the compacted file.
            try collection.store.synchronize()

            // Remove leftovers before the intent log exists. Recovery acts on these files only
            // when it finds the log, and must never see a backup from an earlier run.
            let dataBackupURL = collection.store.fileURL
                .deletingPathExtension()
                .appendingPathExtension("vacuum_backup.blazedb")
            let metaBackupURL = collection.metaURL
                .deletingPathExtension()
                .appendingPathExtension("vacuum_backup.meta")
            BlazeAuthoritativeFileOps.removeItemIfExists(at: dataBackupURL, context: "VACUUM(stale data backup)")
            BlazeAuthoritativeFileOps.removeItemIfExists(at: metaBackupURL, context: "VACUUM(stale meta backup)")

            // CRASH SAFETY: Write VACUUM intent log
            let vacuumLogURL = collection.store.fileURL
                .deletingPathExtension()
                .appendingPathExtension("vacuum_in_progress")
            try Data().write(to: vacuumLogURL, options: .atomic)
            
            // Kept when even the way back fails: the next open then restores the backup.
            var keepIntentLog = false
            defer {
                if !keepIntentLog {
                    BlazeAuthoritativeFileOps.removeItemIfExists(at: vacuumLogURL, context: "VACUUM(intent log)")
                }
            }
            
            // Get current file size
            let oldSize = try collection.store.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            
            // The compacted file replaces this one, so a record that cannot be read now would be gone.
            // We are on collection.queue already, so this must not enter it again.
            let report = try collection.mvccReport() ?? collection._readAllNoSync()
            let activeRecords = try report.requireComplete(exceptLeftovers: collection.isLeftoverOfDelete)
            let missing = collection.indexMap.count - activeRecords.count - report.unreadable.count
            guard missing <= 0 else {
                throw BlazeDBError.corruptedData(
                    location: collection.store.fileURL.path,
                    reason: "VACUUM stopped: \(missing) records cannot be read and would be lost"
                )
            }
            BlazeLogger.info("   📊 Found \(activeRecords.count) active records")
            
            // Create temporary database
            let tempURL = collection.store.fileURL
                .deletingPathExtension()
                .appendingPathExtension("vacuum.blazedb")
            let tempMetaURL = collection.metaURL
                .deletingPathExtension()
                .appendingPathExtension("vacuum.meta")
            
            // Clean up any existing temp files
            BlazeAuthoritativeFileOps.removeItemIfExists(at: tempURL, context: "VACUUM(temp data)")
            BlazeAuthoritativeFileOps.removeItemIfExists(at: tempMetaURL, context: "VACUUM(temp meta)")
            let tempWALURL = tempURL.deletingPathExtension().appendingPathExtension("wal")
            BlazeAuthoritativeFileOps.removeItemIfExists(at: tempWALURL, context: "VACUUM(temp wal)")
            defer { BlazeAuthoritativeFileOps.removeItemIfExists(at: tempWALURL, context: "VACUUM(temp wal)") }
            
            // Create new store
            let tempStore = try PageStore(fileURL: tempURL, key: collection.encryptionKey)
            let tempCollection = try DynamicCollection(
                store: tempStore,
                metaURL: tempMetaURL,
                project: collection.project,
                encryptionKey: collection.encryptionKey
            )
            
            BlazeLogger.info("   ✅ Created temporary database")
            
            tempCollection.copiesRecords = true

            // Copy all active records (this rewrites them compactly)
            for (index, record) in activeRecords.enumerated() {
                _ = try tempCollection.insert(record)
                
                if index % 1000 == 0 {
                    BlazeLogger.debug("   📝 Copied \(index)/\(activeRecords.count) records...")
                }
            }

            // The compacted collection starts with an empty catalog. insert() only
            // publishes the rows it just wrote, so schema version, ordering flags,
            // and triggers would disappear when the new meta file replaces the old
            // one. Copy the source metadata after the row copy, before persist()
            // rewrites the signed layout.
            let sourceMetadata = try collection.fetchMeta()
            if !sourceMetadata.isEmpty {
                try tempCollection.updateMeta(sourceMetadata)
            }

            // insert() only fills indexes that exist, and the new collection has none yet.
            for fields in collection.secondaryIndexDefinitions.values where !fields.isEmpty {
                try tempCollection.createIndex(on: fields)
            }
            tempCollection.fieldTypes = collection.fieldTypes
            if !collection.cachedSearchIndexedFields.isEmpty {
                #if !BLAZEDB_LINUX_CORE
                try tempCollection.enableSearch(on: collection.cachedSearchIndexedFields)
                #endif
            }

            // Persist and FSYNC the new database (CRASH SAFETY!)
            try tempCollection.persist()
            try tempCollection.close()
            
            // CRITICAL: Ensure all data is on disk before replacing files
            // This is the "barrier" - if we crash before this, old DB is still intact
            BlazeLogger.info("   ✅ Persisted compacted database (fsynced to disk)")
            
            // Get new file size
            let newSize = try tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let reclaimed = oldSize - newSize
            
            BlazeLogger.info("   ✅ Copied all records to compacted database")
            
            // CRASH SAFETY: Use atomic file replacement
            // Strategy: Keep old file as .backup until new file is confirmed
            
            // Step 1: Rename old files to .backup (atomic on POSIX)
            let originalDataURL = collection.store.fileURL
            let originalMetaURL = collection.metaURL
            let originalProject = collection.project
            let originalKey = collection.encryptionKey
            let originalPassword = collection.password
            let originalSalt = collection.kdfSalt
            func reopen() throws {
                let reopened = try DynamicCollection(
                    store: PageStore(fileURL: originalDataURL, key: originalKey),
                    metaURL: originalMetaURL,
                    project: originalProject,
                    encryptionKey: originalKey,
                    password: originalPassword,
                    kdfSalt: originalSalt
                )
                reopened.mvccEnabled = collection.mvccEnabled
                reopened.resyncMVCCWithCatalog()
                try reopened.takeOverMemoryOnlyIndexes(of: collection)
                self.collection = reopened
            }
            
            // Between closing the old file and opening the new one the database has no owner, and the
            // intent log would tell another open to undo this vacuum.
            let swapLock: FileSwapLock
            do {
                swapLock = try FileSwapLock(for: originalDataURL, operation: "VACUUM")
            } catch {
                BlazeAuthoritativeFileOps.removeItemIfExists(at: tempURL, context: "VACUUM(gave up)")
                BlazeAuthoritativeFileOps.removeItemIfExists(at: tempMetaURL, context: "VACUUM(gave up meta)")
                throw error
            }
            defer { swapLock.release() }

            // Release the live file handles before swapping files in place. Everything is saved, so no start of the log stays
            // either. 2.8.2 refuses a log with one.
            collection.store.close(keepingWAL: false, catalog: collection.metaURL)
            collection.releaseAfterDirectStoreClose()
            
            // ATOMIC: Rename old → backup (if crash here, old file still exists)
            do {
                try FileManager.default.moveItem(at: originalDataURL, to: dataBackupURL)
                do {
                    if ProcessInfo.processInfo.environment["BLAZEDB_SIMULATE_VACUUM_BACKUP_FAILURE"] != nil {
                        throw BlazeDBError.transactionFailed("Simulated VACUUM backup failure")
                    }
                    try FileManager.default.moveItem(at: originalMetaURL, to: metaBackupURL)
                } catch {
                    do {
                        if ProcessInfo.processInfo.environment["BLAZEDB_SIMULATE_VACUUM_BACKUP_FAILURE"] == "twice" {
                            throw BlazeDBError.transactionFailed("Simulated VACUUM move back failure")
                        }
                        try FileManager.default.moveItem(at: dataBackupURL, to: originalDataURL)
                    } catch {
                        keepIntentLog = true
                    }
                    throw error
                }
            } catch {
                // Without its data file, reopening would start an empty one. The next open puts it back.
                if !keepIntentLog { try reopen() }
                throw BlazeDBError.transactionFailed("VACUUM could not back up the database files", underlyingError: error)
            }
            
            BlazeLogger.info("   ✅ Old files backed up")
            
            // Step 2: Rename new → current (atomic on POSIX)
            // If crash here, we have backup to restore from
            do {
                // TEST HOOK: simulate rename failure for fault-injection tests
                if ProcessInfo.processInfo.environment["BLAZEDB_SIMULATE_VACUUM_RENAME_FAILURE"] != nil {
                    BlazeLogger.warn("   ⚠️ Simulating VACUUM rename failure (test hook)")
                    throw BlazeDBError.transactionFailed("Simulated VACUUM rename failure")
                }

                #if DEBUG
                vacuumSwapHookForTests?()
                #endif
                try FileManager.default.moveItem(at: tempURL, to: originalDataURL)
                try FileManager.default.moveItem(at: tempMetaURL, to: originalMetaURL)
                
                BlazeLogger.info("   ✅ New files activated")

                try reopen()
                
                // Step 3: Success! Create success marker
                let successMarkerURL = originalDataURL
                    .deletingPathExtension()
                    .appendingPathExtension("vacuum_success")
                try Data().write(to: successMarkerURL, options: .atomic)
                
                // Step 4: Safe to delete backups now
                BlazeAuthoritativeFileOps.removeItemIfExists(at: dataBackupURL, context: "VACUUM(post-success data backup)")
                BlazeAuthoritativeFileOps.removeItemIfExists(at: metaBackupURL, context: "VACUUM(post-success meta backup)")
                BlazeAuthoritativeFileOps.removeItemIfExists(at: successMarkerURL, context: "VACUUM(success marker)")
                
                BlazeLogger.info("   ✅ Backup files cleaned up")
                
            } catch {
                // ROLLBACK: Restore from backup if new file activation failed
                BlazeLogger.error("   ❌ VACUUM failed during file replacement, rolling back...")
                
                // Restore old files
                BlazeAuthoritativeFileOps.removeItemIfExists(at: originalDataURL, context: "VACUUM(rollback partial)")
                BlazeAuthoritativeFileOps.removeItemIfExists(at: originalMetaURL, context: "VACUUM(rollback partial meta)")
                do {
                    try FileManager.default.moveItem(at: dataBackupURL, to: originalDataURL)
                } catch {
                    keepIntentLog = true
                    BlazeLogger.error("VACUUM rollback: could not restore data from backup: \(error.localizedDescription)")
                    throw BlazeDBError.transactionFailed("VACUUM rollback failed", underlyingError: error)
                }
                do {
                    try FileManager.default.moveItem(at: metaBackupURL, to: originalMetaURL)
                } catch {
                    keepIntentLog = true
                    BlazeLogger.error("VACUUM rollback: could not restore meta from backup: \(error.localizedDescription)")
                    throw BlazeDBError.transactionFailed("VACUUM rollback failed", underlyingError: error)
                }
                
                // Clean up temp files
                BlazeAuthoritativeFileOps.removeItemIfExists(at: tempURL, context: "VACUUM(rollback temp)")
                BlazeAuthoritativeFileOps.removeItemIfExists(at: tempMetaURL, context: "VACUUM(rollback temp meta)")

                // store.close() ran above; reopen restored files so callers can keep using the DB.
                try reopen()
                
                throw BlazeDBError.transactionFailed(
                    "VACUUM rollback: \(error.localizedDescription)",
                    underlyingError: error
                )
            }
            
            let duration = Date().timeIntervalSince(startTime)
            
            BlazeLogger.info("""
                ✅ VACUUM Complete:
                   Old size:     \(oldSize / 1_000_000) MB
                   New size:     \(newSize / 1_000_000) MB
                   Reclaimed:    \(reclaimed / 1_000_000) MB (\(String(format: "%.1f", Double(reclaimed) / Double(oldSize) * 100))%)
                   Records:      \(activeRecords.count)
                   Duration:     \(String(format: "%.2f", duration))s
                """)
            
            return reclaimed
        }

        return reclaimed
    }
    
    /// Auto-vacuum if storage health is poor
    ///
    /// Checks storage health and runs VACUUM if >50% wasted space
    public func autoVacuumIfNeeded() throws {
        let health = try getStorageHealth()
        
        if health.needsVacuum {
            BlazeLogger.warn("⚠️ Storage is \(String(format: "%.1f", health.wastedPercentage * 100))% wasted, running VACUUM...")
            try vacuum()
        } else {
            BlazeLogger.info("✅ Storage is healthy (\(String(format: "%.1f", health.wastedPercentage * 100))% wasted)")
        }
    }
}
