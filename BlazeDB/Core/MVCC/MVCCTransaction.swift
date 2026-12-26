//
//  MVCCTransaction.swift
//  BlazeDB
//
//  MVCC Transactions: Snapshot isolation for concurrent access
//
//  Each transaction sees a consistent snapshot of the database.
//  Reads never block writes, writes rarely block reads.
//
//  Created: 2025-11-13
//

import Foundation

/// An MVCC transaction with snapshot isolation
///
/// Key properties:
/// - Sees a consistent snapshot from transaction start
/// - Reads don't block (concurrent)
/// - Writes create new versions
/// - Optimistic concurrency control
public class MVCCTransaction {
    /// The snapshot version this transaction sees
    public let snapshotVersion: UInt64
    
    /// When this transaction started
    public let startTime: Date
    
    /// Unique transaction ID
    public let transactionID: UInt64
    
    /// Version manager
    private let versionManager: VersionManager
    
    /// Page store for reading/writing data
    private weak var pageStore: PageStore?
    
    /// Is this transaction still active?
    private var isActive: Bool = true
    
    /// Changes made in this transaction (for rollback)
    private var pendingWrites: [(UUID, RecordVersion)] = []
    /// Records this transaction deleted. The version manager hears of them in `commit()`.
    private var pendingDeletes: Set<UUID> = []
    /// This transaction appended page records that a later commit must not cover if we abort.
    private var appendedWALPages = false
    
    // MARK: - Initialization
    
    public init(
        versionManager: VersionManager,
        pageStore: PageStore
    ) {
        self.versionManager = versionManager
        self.pageStore = pageStore
        self.transactionID = versionManager.nextVersion()
        self.snapshotVersion = versionManager.getCurrentVersion()
        self.startTime = Date()
        
        // Register this snapshot for GC tracking
        versionManager.registerSnapshot(snapshotVersion)
        
        BlazeLogger.debug("📸 MVCCTransaction \(transactionID) started (snapshot: \(snapshotVersion))")
    }
    
    deinit {
        if isActive {
            // Transaction wasn't committed or rolled back - rollback automatically
            try? rollback()
        }
        
        // Unregister snapshot
        versionManager.unregisterSnapshot(snapshotVersion)
        
        BlazeLogger.debug("📸 MVCCTransaction \(transactionID) ended")
    }
    
    // MARK: - Read Operations
    
    /// Read a record (sees snapshot version)
    public func read(recordID: UUID) throws -> BlazeDataRecord? {
        guard isActive else {
            throw BlazeDBError.transactionFailed(
                "Transaction is not active",
                underlyingError: nil
            )
        }
        
        // Get the version visible to this snapshot
        guard !pendingDeletes.contains(recordID), let version = versionManager.getVersion(
            recordID: recordID,
            snapshot: snapshotVersion
        ) else {
            return nil  // Record doesn't exist at this snapshot, or this transaction deleted it
        }
        
        // Read from page store
        guard let pageStore = pageStore else {
            throw BlazeDBError.transactionFailed(
                "Page store not available",
                underlyingError: nil
            )
        }
        
        guard let data = try pageStore.readPageWithOverflow(index: version.pageNumber) else {
            try pageStore.requireEmptyPage(version.pageNumber)
            throw PageStore.PageError.empty
        }
        
        // Deserialize using static method
        let record = try BlazeBinaryDecoder.decode(data)
        if let storedID = record.storage["id"]?.uuidValue, storedID != recordID {
            throw BlazeDBError.corruptedData(
                location: "fetch(id: \(recordID.uuidString))",
                reason: "Page \(version.pageNumber) holds record \(storedID.uuidString)."
            )
        }
        return record
    }
    
    /// Read all visible records
    public func readAll() throws -> [BlazeDataRecord] {
        guard isActive else {
            throw BlazeDBError.transactionFailed(
                "Transaction is not active",
                underlyingError: nil
            )
        }
        
        let recordIDs = versionManager.getAllVisibleRecordIDs(snapshot: snapshotVersion)
        
        var records: [BlazeDataRecord] = []
        for recordID in recordIDs {
            if let record = try read(recordID: recordID) {
                records.append(record)
            }
        }
        
        return records
    }
    
    // MARK: - Write Operations
    
    /// Write a new version of a record.
    ///
    /// Returns every page the record occupies, main page first. The write is
    /// durable only after `commit()`, which flushes once. Flushing here as well
    /// would fsync the same insert twice.
    @discardableResult
    public func write(recordID: UUID, record: BlazeDataRecord) throws -> [Int] {
        guard isActive else {
            throw BlazeDBError.transactionFailed(
                "Transaction is not active",
                underlyingError: nil
            )
        }
        
        guard let pageStore = pageStore else {
            throw BlazeDBError.transactionFailed(
                "Page store not available",
                underlyingError: nil
            )
        }
        
        // Check for write conflicts (optimistic locking)
        let currentVersion = versionManager.getVersion(
            recordID: recordID,
            snapshot: UInt64.max  // Get absolute latest
        )
        
        if let current = currentVersion, current.version > snapshotVersion {
            // Someone else modified this record since we started!
            throw BlazeDBError.transactionFailed(
                """
                Write conflict: Record \(recordID) was modified by another transaction.
                Current version: \(current.version), Your snapshot: \(snapshotVersion)
                """,
                underlyingError: nil
            )
        }
        
        // Serialize record using static method
        let data = try WriteProfileCollector.measure("encode") {
            try BlazeBinaryEncoder.encode(record)
        }
        
        // MVCC versions store the main page number. Large records may spill into
        // overflow pages, so use the overflow-aware writer here just like the
        // legacy insert path does.
        var nextNewPage = try WriteProfileCollector.measure("page.alloc") {
            try pageStore.nextAvailablePageIndex()
        }
        let pageNumber: Int
        if let freePage = versionManager.pageGC.getFreePage() {
            pageNumber = freePage
        } else {
            pageNumber = nextNewPage
            nextNewPage += 1
        }

        appendedWALPages = true
        let pageIndices = try pageStore.writePageWithOverflowUnsynchronized(
            index: pageNumber,
            plaintext: data,
            allocatePage: {
                if let freePage = self.versionManager.pageGC.getFreePage() {
                    return freePage
                }

                let allocatedPage = nextNewPage
                nextNewPage += 1
                return allocatedPage
            }
        )
        
        // Create new version
        let version = RecordVersion(
            recordID: recordID,
            version: transactionID,  // Use transaction ID as version
            pageNumber: pageNumber,
            pageIndices: pageIndices,
            createdAt: Date(),
            deletedAt: nil,
            createdByTransaction: transactionID,
            deletedByTransaction: 0
        )
        
        // Track for commit/rollback
        pendingWrites.append((recordID, version))
        return pageIndices
    }
    
    /// Delete a record. Other transactions see it until `commit()` succeeds.
    public func delete(recordID: UUID) throws {
        guard isActive else {
            throw BlazeDBError.transactionFailed(
                "Transaction is not active",
                underlyingError: nil
            )
        }
        
        // Check if record exists at our snapshot
        guard !pendingDeletes.contains(recordID), versionManager.getVersion(
            recordID: recordID,
            snapshot: snapshotVersion
        ) != nil else {
            throw BlazeDBError.recordNotFound(id: recordID)
        }
        
        // Check for conflicts
        let currentVersion = versionManager.getVersion(
            recordID: recordID,
            snapshot: UInt64.max
        )
        
        if let current = currentVersion, current.version > snapshotVersion {
            throw BlazeDBError.transactionFailed(
                "Write conflict: Record was modified by another transaction",
                underlyingError: nil
            )
        }
        
        // Track for commit/rollback
        pendingDeletes.insert(recordID)
    }
    
    // MARK: - Transaction Control
    
    /// Commit the transaction (make writes visible)
    public func commit() throws {
        guard isActive else {
            throw BlazeDBError.transactionFailed(
                "Transaction already ended",
                underlyingError: nil
            )
        }
        
        guard let pageStore = pageStore else {
            throw BlazeDBError.transactionFailed(
                "Page store not available",
                underlyingError: nil
            )
        }
        
        // Flush all pending writes to disk
        try pageStore.synchronize()
        
        // Before the writes: a record deleted and then written again keeps its new version.
        for recordID in pendingDeletes {
            // It throws only if the record is already gone, and the commit is on disk by now.
            try? versionManager.deleteVersion(
                recordID: recordID,
                atSnapshot: snapshotVersion,
                byTransaction: transactionID
            )
        }
        
        // Add all versions to version manager
        for (_, version) in pendingWrites {
            versionManager.addVersion(version)
        }
        
        pendingWrites.removeAll()
        pendingDeletes.removeAll()
        isActive = false
        
        BlazeLogger.debug("✅ Transaction \(transactionID) committed")
    }
    
    /// Rollback the transaction (discard writes)
    public func rollback() throws {
        guard isActive else {
            return  // Already ended
        }
        
        // Discard pending writes. Page bytes may already be in the WAL;
        // aborting the open group keeps a later commit from covering them.
        pendingWrites.removeAll()
        pendingDeletes.removeAll()
        isActive = false
        if appendedWALPages {
            pageStore?.abortUncommittedWALGroup()
            appendedWALPages = false
        }
        
        BlazeLogger.debug("⏪ Transaction \(transactionID) rolled back")
    }
}

// MARK: - Helper Extensions
// (nextAvailablePageIndex() is now implemented in PageStore.swift)

