//
//  Savepoints.swift
//  BlazeDB
//
//  Transaction savepoints for nested rollbacks
//  Optimized with efficient state management
//
import Foundation

// MARK: - Savepoint

public struct Savepoint {
    public let name: String
    public let timestamp: Date
    internal let state: TransactionState
    
    internal init(name: String, state: TransactionState) {
        self.name = name
        self.timestamp = Date()
        self.state = state
    }
}

// MARK: - Transaction State (for savepoints)

public struct TransactionState {
    let pendingOperations: [String: Any]
    /// The number in the names of the savepoint's checkpoint files.
    let checkpoint: Int
    /// The transaction's changes up to the savepoint. A copy, not a count: with an older savepoint rolled back
    /// first, the changes to bring back are no longer in the client's list.
    let pendingChanges: [DatabaseChange]
    
    init(pendingOperations: [String: Any] = [:], checkpoint: Int = 0, pendingChanges: [DatabaseChange] = []) {
        self.pendingOperations = pendingOperations
        self.checkpoint = checkpoint
        self.pendingChanges = pendingChanges
    }
}

// MARK: - Savepoint Manager

public class SavepointManager {
    private var savepoints: [String: Savepoint] = [:]
    private let lock = NSLock()
    
    public init() {}
    
    /// Create a savepoint
    public func createSavepoint(name: String, state: TransactionState) -> Savepoint {
        lock.lock()
        defer { lock.unlock() }
        let savepoint = Savepoint(name: name, state: state)
        savepoints[name] = savepoint
        BlazeLogger.debug("Created savepoint '\(name)'")
        return savepoint
    }
    
    /// Get savepoint by name
    public func getSavepoint(name: String) -> Savepoint? {
        lock.lock()
        defer { lock.unlock() }
        return savepoints[name]
    }
    
    /// Release savepoint
    public func releaseSavepoint(name: String) {
        lock.lock()
        defer { lock.unlock() }
        savepoints.removeValue(forKey: name)
        BlazeLogger.debug("Released savepoint '\(name)'")
    }
    
    /// Release all savepoints after a given name
    public func releaseSavepointsAfter(name: String) {
        lock.lock()
        defer { lock.unlock() }
        let sortedNames = savepoints.keys.sorted()
        guard let index = sortedNames.firstIndex(of: name) else { return }
        for i in (index + 1)..<sortedNames.count {
            savepoints.removeValue(forKey: sortedNames[i])
        }
        BlazeLogger.debug("Released savepoints after '\(name)'")
    }
    
    /// Release every savepoint
    internal func releaseAllSavepoints() {
        lock.lock()
        defer { lock.unlock() }
        savepoints.removeAll()
        BlazeLogger.debug("Released all savepoints")
    }
    
    /// Get all savepoint names
    public func getAllSavepointNames() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(savepoints.keys).sorted()
    }
}

// MARK: - BlazeDBClient Savepoints Extension

extension BlazeDBClient {
    nonisolated(unsafe) private static var savepointManagerKey: UInt8 = 0
    
    private var savepointManager: SavepointManager {
        #if canImport(ObjectiveC)
        if let manager = objc_getAssociatedObject(self, &Self.savepointManagerKey) as? SavepointManager {
            return manager
        }
        let manager = SavepointManager()
        objc_setAssociatedObject(self, &Self.savepointManagerKey, manager, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return manager
        #else
        if let manager: SavepointManager = AssociatedObjects.get(self, key: &Self.savepointManagerKey) {
            return manager
        }
        let manager = SavepointManager()
        AssociatedObjects.set(self, key: &Self.savepointManagerKey, value: manager)
        return manager
        #endif
    }
    
    /// The checkpoint files of a savepoint: copies of the data file and of the catalog. They are numbered, because the
    /// savepoint's name can hold a slash, be too long for a file name, or lead to the file of another savepoint.
    private func checkpointFiles(_ number: Int) -> (data: URL, catalog: URL) {
        let data = transactionBackupURL.appendingPathExtension(String(number))
        return (data, data.appendingPathExtension("meta"))
    }
    
    private func removeCheckpointFiles(_ number: Int) {
        let files = checkpointFiles(number)
        for url in [files.data, files.catalog] {
            BlazeAuthoritativeFileOps.removeItemIfExists(at: url, context: "removeCheckpointFiles")
        }
    }
    
    /// Create a savepoint in current transaction. It lasts until that transaction is committed or rolled back.
    public func savepoint(_ name: String) throws {
        // The copied files and the copied changes must be from the same moment.
        writeLock.lock()
        defer { writeLock.unlock() }

        // Not the backup file: a transaction that did not begin, or one that ended, can leave it behind.
        guard transactionIndexMapSnapshot != nil else {
            throw BlazeDBError.transactionFailed("Cannot create savepoint: not in a transaction")
        }
        // Before the first copy: a call that fails halfway leaves a file too.
        savepointCount += 1
        let number = savepointCount
        
        // Ensure all changes are persisted before creating savepoint
        try persist()
        
        // Ensure store is fully synced before creating savepoint
        try collection.store.synchronize()
        
        // CRITICAL: Small delay to ensure all file system operations are complete
        // This is especially important for nested savepoints where multiple operations occur
        // NOTE: Thread.sleep is intentional. This synchronous function must block to ensure
        // file system synchronization completes. Converting to async would require API changes.
        Thread.sleep(forTimeInterval: 0.01)
        
        // Ensure files are fully synced before copying
        if let fileHandle = FileHandle(forWritingAtPath: fileURL.path) {
            fileHandle.synchronizeFile()
            fileHandle.closeFile()
        }
        if let metaHandle = FileHandle(forWritingAtPath: metaURL.path) {
            metaHandle.synchronizeFile()
            metaHandle.closeFile()
        }
        
        // Additional small delay after sync to ensure file system has fully written
        // NOTE: Thread.sleep is intentional for file system synchronization in synchronous context.
        Thread.sleep(forTimeInterval: 0.01)
        
        // OPTIMIZATION: Create a checkpoint by copying current state
        let (savepointURL, savepointMetaURL) = checkpointFiles(number)
        BlazeLogger.debug("🔍 [SAVEPOINT] Creating savepoint '\(name)' at: \(savepointURL.path)")
        // A crash can have left files with this number.
        removeCheckpointFiles(number)
        BlazeLogger.debug("🔍 [SAVEPOINT] Copying database file from: \(fileURL.path) to: \(savepointURL.path)")
        try BlazeAuthoritativeFileOps.copyFile(at: fileURL, to: savepointURL)
        BlazeLogger.debug("🔍 [SAVEPOINT] Savepoint file created: \(savepointURL.path)")
        
        // Verify the savepoint file was created correctly
        guard FileManager.default.fileExists(atPath: savepointURL.path) else {
            throw BlazeDBError.transactionFailed("Failed to create savepoint file '\(name)'")
        }
        
        // Also save the meta file if it exists
        if FileManager.default.fileExists(atPath: metaURL.path) {
            try CatalogLog.copyCatalog(at: metaURL, to: savepointMetaURL, undoing: true)
        }
        
        // CRITICAL: Verify savepoint was created correctly by checking indexMap count
        let currentRecordCount = collection.indexMap.count
        BlazeLogger.debug("Created savepoint '\(name)' with \(currentRecordCount) records in indexMap")
        
        let state = TransactionState(
            pendingOperations: [:],
            checkpoint: number,
            pendingChanges: pendingChanges
        )
        
        // The older savepoint of this name stays until the new one is complete.
        let replaced = savepointManager.getSavepoint(name: name)
        _ = savepointManager.createSavepoint(name: name, state: state)
        if let replaced { removeCheckpointFiles(replaced.state.checkpoint) }
        BlazeLogger.info("Created savepoint '\(name)' (indexMap.count=\(currentRecordCount))")
    }
    
    /// Rollback to a savepoint of the current transaction. One of an earlier transaction is not found.
    public func rollbackToSavepoint(_ name: String) throws {
        writeLock.lock()
        defer { writeLock.unlock() }

        guard transactionIndexMapSnapshot != nil else {
            throw BlazeDBError.transactionFailed("Cannot rollback to savepoint: not in a transaction")
        }
        try ensureNotClosed()
        
        guard let savepoint = savepointManager.getSavepoint(name: name) else {
            throw BlazeDBError.transactionFailed("Savepoint '\(name)' not found")
        }
        
        // OPTIMIZATION: Restore from savepoint checkpoint
        let (savepointURL, savepointMetaURL) = checkpointFiles(savepoint.state.checkpoint)
        guard FileManager.default.fileExists(atPath: savepointURL.path) else {
            throw BlazeDBError.transactionFailed("Savepoint '\(name)' checkpoint file not found")
        }
        
        // The restored file is not locked until it is open again.
        let swapLock = try FileSwapLock(for: fileURL, operation: "rollbackToSavepoint")
        defer { swapLock.release() }

        // Store reference to old collection to reset its unsavedChanges
        let oldCollection = self.collection
        
        // Clear caches before restoring to ensure no stale data
        #if !BLAZEDB_LINUX_CORE
        oldCollection.clearFetchAllCache()
        #endif
        oldCollection.recordCache.clear()
        
        // Reset unsavedChanges on old collection BEFORE restoring files to prevent it from saving on deinit
        oldCollection.unsavedChanges = 0
        
        // Restore database state from savepoint
        // Note: We can't set collection to nil (it's non-optional), but reloadFromDisk() will replace it
        // The old collection will be deallocated after reloadFromDisk() assigns a new one
        // If anything below fails, this client writes to a file that is gone. Only the backup of the
        // whole transaction is good then: refuse everything until the next open restores it.
        var reloaded = false
        defer { if !reloaded { requireReopen() } }
        oldCollection.store.detachFromCatalog()
        try FileManager.default.removeItem(at: fileURL)
        try FileManager.default.copyItem(at: savepointURL, to: fileURL)
        // The savepoint was taken with an empty WAL. What is in it now came later, and replaying
        // it over the restored file would redo exactly the changes being rolled back.
        try BlazeAuthoritativeFileOps.removeForGood(fileURL.deletingPathExtension().appendingPathExtension("wal"))
        
        // Restore meta file if it was saved
        // CRITICAL: Always restore the meta file if it exists, as it contains the indexMap
        // which determines which records are visible. Without it, we might use the wrong indexMap.
        if FileManager.default.fileExists(atPath: savepointMetaURL.path) {
            if FileManager.default.fileExists(atPath: metaURL.path) {
                try FileManager.default.removeItem(at: metaURL)
            }
            try FileManager.default.copyItem(at: savepointMetaURL, to: metaURL)
            BlazeLogger.debug("Restored meta file from savepoint '\(name)'")
        } else {
            BlazeLogger.warn("⚠️ [SAVEPOINT] Meta file for savepoint '\(name)' does not exist - layout will be rebuilt from data file")
        }
        
        // Ensure restored files are fully synced before loading
        if let fileHandle = FileHandle(forWritingAtPath: fileURL.path) {
            fileHandle.synchronizeFile()
            fileHandle.closeFile()
        }
        if let metaHandle = FileHandle(forWritingAtPath: metaURL.path) {
            metaHandle.synchronizeFile()
            metaHandle.closeFile()
        }
        
        // Small delay to ensure file system has fully synced
        // NOTE: Thread.sleep is intentional for file system synchronization in synchronous context.
        Thread.sleep(forTimeInterval: 0.05)
        
        // Reload collection state from disk (this replaces self.collection with a new instance)
        // The old collection will be deallocated here, closing its PageStore file handle
        try reloadFromDisk()
        reloaded = true
        pendingChanges = savepoint.state.pendingChanges
        
        // Small additional delay to ensure old collection is fully deallocated
        // NOTE: Thread.sleep is intentional for file system synchronization in synchronous context.
        Thread.sleep(forTimeInterval: 0.01)
        
        // Clear caches after rollback to ensure fresh data is read
        #if !BLAZEDB_LINUX_CORE
        #if !BLAZEDB_LINUX_CORE
        collection.clearFetchAllCache()
        #endif
        #endif
        collection.recordCache.clear()
        // Also clear query cache to ensure queries read fresh data
        QueryCache.shared.clearAll()
        
        // CRITICAL: Force a fresh read by ensuring the collection is fully reloaded
        // Small delay to ensure file system has fully synced and collection is ready
        // NOTE: Thread.sleep is intentional for file system synchronization in synchronous context.
        Thread.sleep(forTimeInterval: 0.01)
        
        // CRITICAL: Verify the reload worked by checking the collection's indexMap count
        // This ensures we're reading from the restored state, not stale data
        // Note: reloadFromDisk() already rebuilds MVCC from indexMap when creating the new collection
        let expectedCount = collection.indexMap.count
        
        BlazeLogger.debug("After rollback to savepoint '\(name)': indexMap.count=\(expectedCount)")
        
        // CRITICAL: Force a fresh fetchAll to verify the restored state
        // This ensures MVCC is seeing the correct state after rollback
        // Also clear all caches one more time before verification to ensure fresh data
        #if !BLAZEDB_LINUX_CORE
        collection.clearFetchAllCache()
        #endif
        collection.recordCache.clear()
        QueryCache.shared.clearAll()
        
        do {
            let freshRecords = try collection.fetchAll()
            BlazeLogger.debug("After rollback to savepoint '\(name)': fetchAll() returned \(freshRecords.count) records")
            if freshRecords.count != expectedCount {
                BlazeLogger.warn("⚠️ [SAVEPOINT] Mismatch: indexMap.count=\(expectedCount) but fetchAll() returned \(freshRecords.count) records")
                // Log the actual record IDs to help debug
                let recordIDs = freshRecords.compactMap { $0.storage["id"]?.uuidValue }
                BlazeLogger.warn("⚠️ [SAVEPOINT] Record IDs in fetchAll(): \(recordIDs.map { $0.uuidString.prefix(8) }.joined(separator: ", "))")
                let indexMapIDs = Array(collection.indexMap.keys)
                BlazeLogger.warn("⚠️ [SAVEPOINT] Record IDs in indexMap: \(indexMapIDs.map { $0.uuidString.prefix(8) }.joined(separator: ", "))")
            }
        } catch {
            BlazeLogger.warn("⚠️ [SAVEPOINT] Failed to verify restored state with fetchAll(): \(error)")
        }
        
        // Release all savepoints after this one
        let savepoints = savepointManager.getAllSavepointNames().compactMap { savepointManager.getSavepoint(name: $0) }
        savepointManager.releaseSavepointsAfter(name: name)
        for released in savepoints where savepointManager.getSavepoint(name: released.name) == nil {
            removeCheckpointFiles(released.state.checkpoint)
        }
        
        // CRITICAL: Force one more cache clear and small delay to ensure all state is fully synced
        // This is especially important for nested savepoints where multiple rollbacks might occur
        #if !BLAZEDB_LINUX_CORE
        collection.clearFetchAllCache()
        #endif
        collection.recordCache.clear()
        QueryCache.shared.clearAll()
        
        // Additional small delay to ensure file system and MVCC state are fully synced
        // NOTE: Thread.sleep is intentional for file system synchronization in synchronous context.
        Thread.sleep(forTimeInterval: 0.02)
        
        ChangeNotificationManager.shared.notifyRollback(of: self, toAll: rollbackRestoresTakenBackRecords)
        BlazeLogger.info("Rolled back to savepoint '\(name)' (indexMap.count=\(expectedCount))")
    }
    
    /// Release savepoint
    public func releaseSavepoint(_ name: String) throws {
        writeLock.lock()
        defer { writeLock.unlock() }

        guard transactionIndexMapSnapshot != nil else {
            throw BlazeDBError.transactionFailed("Cannot release savepoint: not in a transaction")
        }
        
        if let savepoint = savepointManager.getSavepoint(name: name) {
            removeCheckpointFiles(savepoint.state.checkpoint)
        }
        savepointManager.releaseSavepoint(name: name)
        BlazeLogger.info("Released savepoint '\(name)'")
    }
    
    /// Forgets every savepoint and removes their files, at the end of a transaction. Without a `savepoint()` call
    /// since the last time it does nothing, because listing the folder takes longer the more files are in it.
    internal func endAllSavepoints() {
        guard savepointCount > 0 else { return }
        savepointCount = 0
        savepointManager.releaseAllSavepoints()
        
        // By name, because a savepoint that failed halfway, or a crash, leaves files that the manager does not know.
        let backupURL = transactionBackupURL
        let folder = backupURL.deletingLastPathComponent()
        let prefix = backupURL.lastPathComponent + "."
        do {
            for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) where file.hasPrefix(prefix) {
                BlazeAuthoritativeFileOps.removeItemIfExists(at: folder.appendingPathComponent(file), context: "endAllSavepoints")
            }
        } catch {
            BlazeLogger.warn("endAllSavepoints: could not list \(folder.path): \(error.localizedDescription)")
        }
    }
}

