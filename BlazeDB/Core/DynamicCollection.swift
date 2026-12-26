//  DynamicCollection.swift
//  BlazeDB
//  Created by Michael Danylchuk on 6/15/25.

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// MARK: - Constants

private extension DynamicCollection {
    /// Default salt for key derivation (ASCII string, UTF-8 encoding guaranteed)
    static var defaultSalt: Data {
        KeyManager.legacyPasswordSalt
    }

    static var writeForensicsEnabled: Bool {
        environmentVariable("BLAZEDB_FORENSICS") == "1"
            || CommandLine.arguments.contains("--forensics-insert-profile")
    }

    static func monotonicNowMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
    }

    struct InsertTimingRecord: Codable {
        let schema: Int
        let encodeMs: Double
        let lockWaitMs: Double
        let fileAppendMs: Double
        let fsyncMs: Double
        let indexUpdateMs: Double
        let totalMs: Double

        private enum CodingKeys: String, CodingKey {
            case schema
            case encodeMs = "encode_ms"
            case lockWaitMs = "lock_wait_ms"
            case fileAppendMs = "file_append_ms"
            case fsyncMs = "fsync_ms"
            case indexUpdateMs = "index_update_ms"
            case totalMs = "total_ms"
        }
    }

    static func emitInsertTiming(_ record: InsertTimingRecord) {
        guard writeForensicsEnabled else { return }
        let outDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(".blaze/forensics", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let outFile = outDir.appendingPathComponent("insert_timing.jsonl")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let lineData = try? encoder.encode(record),
              let line = String(data: lineData, encoding: .utf8) else {
            return
        }

        let payload = (line + "\n").data(using: .utf8) ?? Data()
        if FileManager.default.fileExists(atPath: outFile.path),
           let fh = try? FileHandle(forWritingTo: outFile) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: payload)
        } else {
            try? payload.write(to: outFile)
        }
    }
}

/// DynamicCollection: A fully dynamic, schema-less collection type backed by CBOR pages.
///
/// Supports:
///  - Arbitrary field storage
///  - Single-field and compound secondary indexes (multi-field indexes)
///  - Efficient fetch by indexed fields (including compound index lookups)
///  - Thread-safe concurrency via GCD barrier queues
public final class DynamicCollection {
    
    // OPTIMIZED: Cached ISO8601DateFormatter (created once, reused forever)
    nonisolated(unsafe) internal static let cachedISO8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    nonisolated(unsafe) internal static let wholeSecondISO8601Formatter = ISO8601DateFormatter()
    
    /// Stable identity for cache keying. ObjectIdentifier (memory address) is unsafe because
    /// a deallocated collection's address can be reused by a new instance, returning stale cache.
    internal let instanceID = UUID()

    internal var indexMap: [UUID: [Int]] = [:]  // Changed to support overflow chains
    internal let store: PageStore
    internal let metaURL: URL
    internal var nextPageIndex: Int = 0
    internal var cachedDeletedPages: [Int] = []
    internal var secondaryIndexes: [String: [CompoundIndexKey: Set<UUID>]] = [:]
    internal let project: String
    /// In-process serialization for indexMap / secondaryIndexes / layout mutations (barrier writers).
    /// Cross-process ownership remains PageStore's flock, not this queue.
    internal let queue = DispatchQueue(label: "com.yourorg.blazedb.dynamiccollection", attributes: .concurrent)
    internal let encryptionKey: SymmetricKey
    internal var password: String?  // Cleared on close to reduce plaintext lifetime
    internal let kdfSalt: Data
    
    /// Per-database record cache (isolates rollback effects between databases)
    public let recordCache: RecordCache
    private let cacheOwnerToken: RecordCache.OwnerToken  // registry ownership for recordCache
    
    /// B-tree indexes for range queries (greaterThan, lessThan, between)
    public let btreeIndexManager: BTreeIndexManager
    
    // MVCC: Version management for concurrent access (optional / experimental).
    internal let versionManager: VersionManager
    // MVCC is OFF by default. Enable only via BlazeDBClient.setMVCCEnabled(_:) (experimental API).
    // When mvccEnabled is false, insert/fetch use the legacy single-version paths below.
    internal var mvccEnabled: Bool = false  // Opt-in; see BlazeDBClient+MVCC.swift
    /// Created on first use, because it starts a timer. The lock is needed: `lazy var` is not safe
    /// when two threads use it for the first time at once.
    internal var gcManager: AutomaticGCManager {
        gcManagerLock.lock()
        defer { gcManagerLock.unlock() }
        if let existing = createdGCManager { return existing }
        let manager = AutomaticGCManager(versionManager: versionManager)
        createdGCManager = manager
        return manager
    }
    private var createdGCManager: AutomaticGCManager?
    private let gcManagerLock = NSLock()
    
    // Performance optimization: Batch metadata writes
    internal var unsavedChanges = 0
    /// Counts on when a batch saves the catalog, because the changes are still in the log then.
    private var changesInLog = 0
    private let metadataFlushThreshold = 100  // Save every 100 operations (balance between performance and safety)
    
    // Cached search index to avoid reloading from disk on every save
    internal var cachedSearchIndex: InvertedIndex?
    internal var cachedSearchIndexedFields: [String] = []
    
    // Cached vector index (pure Swift, no Objective-C runtime)
    // Stored directly on DynamicCollection instance - thread-safe via queue synchronization
    internal var _vectorIndex: VectorIndex?
    internal var cachedVectorIndexedField: String?
    
    // Cached spatial index (pure Swift, no Objective-C runtime)
    // Stored directly on DynamicCollection instance - thread-safe via queue synchronization
    internal var cachedSpatialIndex: SpatialIndex?
    internal var cachedSpatialIndexedFields: (latField: String, lonField: String)?
    
    // Store encodingFormat in memory to avoid loading from disk during saveLayout()
    // This prevents signature verification failures during concurrent operations
    internal var encodingFormat: String = "blazeBinary"
    
    // Store secondaryIndexDefinitions in memory so saveLayout() can preserve them
    // This prevents signature verification failures when createIndex saves, then persist() saves again
    internal var secondaryIndexDefinitions: [String: [String]] = [:]

    /// Settings stored in the catalog next to the records: schema version, triggers, ordering, search.
    /// Every catalog save writes them from here. Use `fetchMeta` and `updateMeta` off the queue.
    internal var metaData: [String: BlazeDocumentField] = [:] {
        didSet { addFormatVersion() }
    }

    /// Compatibility contract: every saved catalog names its format version.
    private func addFormatVersion() {
        if metaData["formatVersion"] == nil {
            metaData["formatVersion"] = .string(BlazeDBClient.FormatVersion.current.description)
        }
    }
    internal var fieldTypes: [String: String] = [:]

    /// What a transaction can change besides the records, their pages and the entries of their indexes.
    internal struct CatalogSettings {
        let metaData: [String: BlazeDocumentField]
        let fieldTypes: [String: String]
        let secondaryIndexDefinitions: [String: [String]]
        let searchIndexedFields: [String]
        let spatialIndexedFields: (latField: String, lonField: String)?
        let vectorIndexedField: String?
    }

    /// After setting it, call `refillSearchSpatialAndVectorIndexes`.
    internal var catalogSettings: CatalogSettings {
        get {
            CatalogSettings(metaData: metaData, fieldTypes: fieldTypes, secondaryIndexDefinitions: secondaryIndexDefinitions,
                            searchIndexedFields: cachedSearchIndexedFields, spatialIndexedFields: cachedSpatialIndexedFields,
                            vectorIndexedField: cachedVectorIndexedField)
        }
        set {
            metaData = newValue.metaData
            fieldTypes = newValue.fieldTypes
            secondaryIndexDefinitions = newValue.secondaryIndexDefinitions
            cachedSearchIndexedFields = newValue.searchIndexedFields
            cachedSpatialIndexedFields = newValue.spatialIndexedFields
            cachedVectorIndexedField = newValue.vectorIndexedField
        }
    }

    /// Builds the ones that are switched on from `records`, and drops the others. Call it as a writer.
    internal func refillSearchSpatialAndVectorIndexes(from records: [BlazeDataRecord]) {
        if cachedSearchIndexedFields.isEmpty {
            cachedSearchIndex = nil
        } else {
            let search = InvertedIndex()
            search.indexRecords(records, fields: cachedSearchIndexedFields)
            cachedSearchIndex = search
        }
        #if !BLAZEDB_LINUX_CORE
        if let (latField, lonField) = cachedSpatialIndexedFields {
            let spatial = SpatialIndex()
            spatial.enable(on: latField, lonField: lonField)
            // One by one, each would count the whole tree again.
            spatial.indexRecords(records)
            cachedSpatialIndex = spatial
        } else {
            cachedSpatialIndex = nil
        }
        if let field = cachedVectorIndexedField {
            let vectors = VectorIndex()
            for record in records {
                guard let id = record.storage["id"]?.uuidValue, let vector = extractVector(from: record, fieldName: field) else { continue }
                vectors.insert(vector, id: id)
            }
            _vectorIndex = vectors
        } else {
            _vectorIndex = nil
        }
        #endif
    }

    /// Range, spatial and vector indexes live only in memory. A collection that replaces another one, because its files
    /// were replaced, has to build them again. Without the spatial index, location queries look for other field names
    /// and find nothing.
    internal func takeOverMemoryOnlyIndexes(of old: DynamicCollection) throws {
        let (rangeFields, spatialFields, vectorField) = old.exclusively {
            (old.btreeIndexManager.indexNames, old.cachedSpatialIndexedFields, old.cachedVectorIndexedField)
        }
        guard !rangeFields.isEmpty || spatialFields != nil || vectorField != nil else { return }
        try exclusively {
            let records = try _readAllNoSync().records
            for field in rangeFields { _ = btreeIndexManager.getOrCreateIndex(for: field) }
            for record in records {
                guard let id = record.storage["id"]?.uuidValue else { continue }
                btreeIndexManager.indexRecord(id: id, fields: record.storage)
            }
            cachedSpatialIndexedFields = spatialFields
            cachedVectorIndexedField = vectorField
            refillSearchSpatialAndVectorIndexes(from: records)
        }
    }

    private let queueKey = DispatchSpecificKey<Void>()

    /// Runs `body` as a writer. Safe to call from code that is already on `queue`.
    internal func exclusively<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return try body() }
        return try queue.sync(flags: .barrier, execute: body)
    }

    /// Runs `body` as a reader. Writes change the catalog and the indexes on `queue`, and reading them anywhere else
    /// at that moment can crash. Safe to call from code that is already on `queue`, but only on the same thread: inside
    /// `concurrentPerform` or on another thread it waits for a writer, which can wait for the caller.
    internal func reading<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return try body() }
        return try queue.sync(execute: body)
    }
    
    // Track whether layout signature verification succeeded (`internal` for init recovery helper in extension file)
    internal var layoutSignatureVerified: Bool = true
    private var closed: Bool = false
    /// The next open can put the backup of a transaction back, so nothing may be read as current or saved any more.
    private var needsReopen = false

    internal func requireReopen() {
        exclusively {
            needsReopen = true
            // Nothing to save on close, and reads take the path that checks `needsReopen`.
            unsavedChanges = 0
            mvccEnabled = false
            recordCache.clear()
        }
        #if !BLAZEDB_LINUX_CORE
        clearFetchAllCache()
        #endif
    }
    
    /// Runs one write operation. When it throws, the pages it logged so far are taken back, or the
    /// next commit would include them and recovery would find records the caller was told failed.
    internal func write<T>(_ body: () throws -> T) rethrows -> T {
        try queue.sync(flags: .barrier) {
            do {
                return try body()
            } catch {
                store.abortUncommittedWALGroup()
                throw error
            }
        }
    }

    /// Undoes what it can of a write of several records that threw half way. Call it as a writer.
    ///
    /// Every single step was durable when it returned, so the catalog in memory is right as it is. Records the
    /// write added are deleted again. Updates and deletes it made stay: the old contents are gone, and
    /// listing a deleted record again would hand its pages to the next insert while the catalog names them.
    ///
    /// Returns whether it deleted a record.
    internal func undoFailedWrite(backTo backup: [UUID: [Int]]) -> Bool {
        var deletedAny = false
        for id in indexMap.keys where backup[id] == nil {
            do {
                try _deleteNoSync(id: id)
                deletedAny = true
            } catch {
                BlazeLogger.error("Could not remove \(id) after the write that added it failed: \(error)")
            }
        }
        return deletedAny
    }

    /// Set on the new collection that `vacuum()` fills. Its records come from another one, so `insert` leaves
    /// `project` and `createdAt` as they are.
    internal var copiesRecords = false

    /// Whether every page the catalog names for this record is empty. That is what 2.8.2 left when it was
    /// killed between emptying the pages of a deleted record and saving the catalog.
    internal func isLeftoverOfDelete(_ id: UUID) -> Bool {
        guard let pages = indexMap[id], !pages.isEmpty else { return false }
        return (try? pages.allSatisfy { try store.isEmptyPage($0) }) ?? false
    }

    /// Takes such records out of the catalog, all in one step. Reads one page of each record from the file.
    internal func removeLeftoversOfDeletes() throws {
        let found = try queue.sync { try requireOpen(); return indexMap.keys.filter(isLeftoverOfDelete) }
        guard !found.isEmpty else { return }
        try write {
            // Again as a writer: another thread may have written one of them meanwhile.
            let leftovers = Set(found.filter(isLeftoverOfDelete))
            BlazeLogger.warn("The catalog lists records whose pages are all empty, as a delete leaves them when the process is killed. Removing them: \(leftovers.map(\.uuidString).joined(separator: ", "))")
            // As every delete does. Their pages are used again from here on, and if the process dies before the catalog is
            // saved, the next open has to know that the records are gone.
            try store.deletePages(leftovers.flatMap { indexMap[$0] ?? [] })
            for id in leftovers {
                cachedDeletedPages += indexMap.removeValue(forKey: id) ?? []
                if mvccEnabled { _ = versionManager.removeRecord(id) }
                recordCache.remove(id: id)
            }
            // Their content is gone, so nothing tells under which keys they are.
            for name in Array(secondaryIndexes.keys) {
                for (key, ids) in secondaryIndexes[name] ?? [:] where !ids.isDisjoint(with: leftovers) {
                    let others = ids.subtracting(leftovers)
                    secondaryIndexes[name]?[key] = others.isEmpty ? nil : others
                }
            }
            countChange()
        }
    }

    /// Call it when something other than an MVCC write changed the catalog. Stale versions would make reads
    /// miss records, and hand out pages that records use.
    internal func resyncMVCCWithCatalog() {
        guard mvccEnabled else { return }
        // The free pages first, because replaceVersions then takes the ones that records use out of them.
        drainCachedDeletedPagesIntoMVCC()
        versionManager.replaceVersions(with: indexMap)
    }

    /// A catalog of 2.8.2 can list pages of records as free after a rollback, and with MVCC name a next page that is
    /// in use. An insert would be given such a page, and refused. A page that is listed twice would be given to two.
    ///
    /// With MVCC, 2.8.2 listed only the first page of a large record. The others can be behind the highest page that
    /// the catalog names, so new pages also start behind everything that is stored. They can also be in the list of
    /// free pages, which `isReallyFree` finds out when one is used.
    private func keepRecordPagesOutOfReuse() throws {
        var used = Set<Int>()
        for pages in indexMap.values { used.formUnion(pages) }
        let free = cachedDeletedPages.filter { used.insert($0).inserted }
        let next = max(nextPageIndex, (used.max() ?? -1) + 1, try store.nextAvailablePageIndex())
        guard free.count != cachedDeletedPages.count || next != nextPageIndex else { return }
        BlazeLogger.warn("The catalog offered pages for new records that are in use or listed twice: \(cachedDeletedPages.count - free.count) free pages, next page \(nextPageIndex) instead of \(next). Corrected.")
        cachedDeletedPages = free
        nextPageIndex = next
    }

    internal func applyLayoutFromStorage(_ layout: StorageLayout) throws {
        // StorageLayout.indexMap is already [UUID: [Int]], no conversion needed
        self.indexMap = layout.indexMap
        self.nextPageIndex = layout.nextPageIndex
        self.cachedDeletedPages = layout.deletedPages
        try keepRecordPagesOutOfReuse()
        self.secondaryIndexes = layout.toRuntimeIndexes()
        self.cachedSearchIndex = layout.searchIndex
        self.cachedSearchIndexedFields = layout.searchIndexedFields
        self.encodingFormat = layout.encodingFormat.isEmpty ? "blazeBinary" : layout.encodingFormat
        self.secondaryIndexDefinitions = layout.secondaryIndexDefinitions
        self.metaData = layout.metaData
        addFormatVersion()
        self.fieldTypes = layout.fieldTypes
        BlazeLogger.debug("applyLayoutFromStorage: Loaded indexMap with \(self.indexMap.count) entries")
        rebuildMVCCFromIndexMapIfNeeded()
    }

    /// 2.8.2 saved the catalog without the index definitions after every insert, and with them only on `close()`.
    /// `vacuum()` builds only the indexes that have one.
    private func addMissingIndexDefinitions() {
        for (name, entries) in secondaryIndexes where secondaryIndexDefinitions[name] == nil {
            secondaryIndexDefinitions[name] = store.fields(ofIndex: name, entries: entries, indexMap: indexMap)
        }
    }

    internal func loadLayoutForMutation() throws -> StorageLayout {
        var layout = try StorageLayout.loadSecure(
            from: metaURL,
            signingKey: encryptionKey,
            password: password,
            salt: kdfSalt,
            allowUnsignedLayoutFallback: true
        )
        layout.deletedPages = cachedDeletedPages
        return layout
    }

    /// The complete catalog from memory. The one on disk holds every record's index entry, so
    /// reading it back for each write would cost O(records).
    internal func mutationLayoutFromMemory() -> StorageLayout {
        var layout = StorageLayout(
            indexMap: indexMap,
            nextPageIndex: nextPageIndex,
            secondaryIndexes: StorageLayout.fromRuntimeIndexes(secondaryIndexes),
            searchIndex: cachedSearchIndex,
            searchIndexedFields: cachedSearchIndexedFields
        )
        layout.encodingFormat = encodingFormat
        layout.secondaryIndexDefinitions = secondaryIndexDefinitions
        layout.fieldTypes = fieldTypes
        layout.metaData = metaData
        layout.deletedPages = cachedDeletedPages
        return layout
    }

    /// Only what `allocatePage` and `markPageForReuse` use. Must not be saved.
    internal func pageAllocationLayout() -> StorageLayout {
        var layout = StorageLayout(
            indexMap: [:], nextPageIndex: nextPageIndex, secondaryIndexes: [:], searchIndex: nil, searchIndexedFields: []
        )
        layout.deletedPages = cachedDeletedPages
        return layout
    }

    /// Hand the in-memory free list to the MVCC page GC. Open already loaded
    /// this list from the catalog; reading the catalog again is O(records).
    internal func drainCachedDeletedPagesIntoMVCC() {
        guard mvccEnabled, !cachedDeletedPages.isEmpty else { return }
        let drained = cachedDeletedPages.count
        cachedDeletedPages = cachedDeletedPages.filter { page in
            let isFree = isReallyFree(page)
            if isFree == true { versionManager.pageGC.markPageObsolete(page) }
            return isFree == nil
        }
        BlazeLogger.debug("♻️ [MVCC] Moved \(drained) cached deleted pages to pageGC")
    }
    
    internal func rebuildMVCCFromIndexMapIfNeeded() {
        guard mvccEnabled, !self.indexMap.isEmpty else { return }
        
        BlazeLogger.debug("🔄 [MVCC] Rebuilding version manager from \(self.indexMap.count) records in indexMap...")
        let baseVersion = max(versionManager.getCurrentVersion(), 1)
        
        for (recordID, pageIndices) in self.indexMap {
            guard let firstPageIndex = pageIndices.first else { continue }
            let version = RecordVersion(
                recordID: recordID,
                version: baseVersion,
                pageNumber: firstPageIndex,
                pageIndices: pageIndices,
                createdAt: Date(),
                deletedAt: nil,
                createdByTransaction: baseVersion,
                deletedByTransaction: 0
            )
            versionManager.addVersion(version)
        }
        
        let currentAfterRebuild = versionManager.getCurrentVersion()
        if currentAfterRebuild < baseVersion {
            for _ in currentAfterRebuild..<baseVersion {
                _ = versionManager.nextVersion()
            }
        }
        
        let finalVersion = versionManager.getCurrentVersion()
        BlazeLogger.debug("🔄 [MVCC] ✅ Rebuilt version manager with \(versionManager.getAllVisibleRecordIDs(snapshot: finalVersion).count) visible records (baseVersion=\(baseVersion), finalVersion=\(finalVersion))")
    }
    
    /// Publicly expose the metaURL
    public var metaURLPath: URL {
        return metaURL
    }
    
    /// Publicly expose the store's fileURL
    public var fileURL: URL {
        return store.fileURL
    }
    
    public init(
        store: PageStore,
        metaURL: URL,
        project: String,
        encryptionKey: SymmetricKey,
        password: String? = nil,
        kdfSalt: Data? = nil
    ) throws {
        // CRITICAL: Validate project name to prevent path traversal attacks
        // Project names should not contain path traversal characters or null bytes
        guard !project.contains("../") && !project.contains("..\\") && !project.contains("\0") else {
            throw NSError(domain: "DynamicCollection", code: 4001, userInfo: [
                NSLocalizedDescriptionKey: "Invalid project name: contains path traversal characters or null bytes"
            ])
        }
        guard !project.isEmpty && project.count <= 255 else {
            throw NSError(domain: "DynamicCollection", code: 4002, userInfo: [
                NSLocalizedDescriptionKey: "Invalid project name: must be non-empty and <= 255 characters"
            ])
        }
        
        self.store = store
        self.metaURL = metaURL
        self.project = project
        self.encryptionKey = encryptionKey
        self.password = password  // Store password for KDF auto-detection
        self.kdfSalt = kdfSalt ?? Self.defaultSalt
        self.versionManager = VersionManager()  // Initialize MVCC
        queue.setSpecific(key: queueKey, value: ())
        
        // Per-database record cache (isolated from other databases)
        let acquiredCache = RecordCache.acquire(forDatabase: store.fileURL.path)
        self.recordCache = acquiredCache.cache
        self.cacheOwnerToken = acquiredCache.token
        
        // B-tree index manager for range queries
        self.btreeIndexManager = BTreeIndexManager()
        
        // Double-check file doesn't exist and remove if it does (defensive)
        _ = FileManager.default.fileExists(atPath: metaURL.path)  // Check existence (result not needed)
        
        // Note: We don't remove existing meta files here - they should be loaded if valid
        // Test cleanup helpers handle aggressive cleanup in test scenarios
        
        let layoutExists = FileManager.default.fileExists(atPath: metaURL.path)
        
        BlazeLogger.debug("🔷 [INIT] DynamicCollection init for project: \(project)")
        BlazeLogger.debug("🔷 [INIT] Meta URL: \(metaURL.path)")
        BlazeLogger.debug("🔷 [INIT] Layout file exists: \(layoutExists)")
        
        if layoutExists {
            BlazeLogger.info("📋 [INIT] Found existing layout file - loading from previous session...")
            do {
                // SECURITY: Load layout with HMAC signature verification
                // If password is provided, try alternative KDF methods if signature verification fails
                BlazeLogger.debug("Attempting to load secure layout with signature verification...")
                var layout = try OpenProfileCollector.measure("collection.layout_load_secure") {
                    do {
                        return try StorageLayout.loadSecure(
                            from: metaURL,
                            signingKey: encryptionKey,
                            password: password,
                            salt: self.kdfSalt
                        )
                    } catch {
                        guard let unsigned = StorageLayout.unsignedLayout(at: metaURL) else { throw error }
                        let layout = try store.bringUpToDate(unsigned).checked(against: store, metaURL: metaURL)
                        try layout.saveSecure(to: metaURL, signingKey: encryptionKey)
                        return layout
                    }
                }
                BlazeLogger.debug("Layout loaded and verified successfully")
                try attachToLog(afterRollback: false)
                layoutSignatureVerified = true
                let recovered = !store.recoveredCommits.isEmpty
                if recovered {
                    layout = try store.bringUpToDate(layout)
                    // The format migration below reads the catalog from disk. The WAL stays until the end.
                    try layout.saveSecure(to: metaURL, signingKey: encryptionKey)
                }
                try applyLayoutFromStorage(layout)
                
                // Debug: Log loaded indexes
                BlazeLogger.info("🔍 [INIT] Loaded \(self.secondaryIndexes.count) indexes from layout")
                for (indexName, inner) in self.secondaryIndexes {
                    BlazeLogger.info("🔍 [INIT]   Index '\(indexName)': \(inner.count) keys, \(inner.values.reduce(0) { $0 + $1.count }) total UUIDs")
                }
                
                BlazeLogger.info("Loaded encodingFormat from layout: '\(layout.encodingFormat)' -> stored as '\(self.encodingFormat)'")
                
                BlazeLogger.info("🔍 [INIT] Loaded \(self.secondaryIndexDefinitions.count) index definitions: \(self.secondaryIndexDefinitions.keys.joined(separator: ", "))")
                
                BlazeLogger.debug("DynamicCollection init: Loaded layout with \(self.indexMap.count) records, nextPageIndex=\(self.nextPageIndex)")
                
                // ✅ FIXED: Auto-migration now stores format in JSON field, not as binary prefix
                do {
                    BlazeLogger.debug("🔄 [INIT] Running auto-migration check...")
                    try OpenProfileCollector.measure("collection.auto_migration") {
                        try self.performAutoMigrationIfNeeded()
                    }
                    BlazeLogger.debug("🔄 [INIT] ✅ Auto-migration completed")
                } catch {
                    BlazeLogger.error("🔄 [INIT] ❌ AutoMigration error: \(error)")
                    BlazeLogger.error("🔄 [INIT] Wrapping as migrationFailed error")
                    throw BlazeDBError.migrationFailed("❌ Migration failed: \(error.localizedDescription)", underlyingError: error)
                }
                
                // --- Begin: Ensure persisted secondary index data is restored correctly ---
                OpenProfileCollector.measure("collection.secondary_indexes_restore") {
                // Load full secondary index data from .indexes file if present
                let indexFile = metaURL.appendingPathExtension("indexes")
                if let data = try? Data(contentsOf: indexFile),
                   let decoded = try? JSONDecoder().decode([String: [CompoundIndexKey: [UUID]]].self, from: data) {
                    // Merge loaded indexes into self.secondaryIndexes
                    self.secondaryIndexes = decoded.mapValues { $0.mapValues(Set.init) }
                    BlazeLogger.info("Restored persisted secondary indexes from .indexes file (\(self.secondaryIndexes.count) indexes).")
                } else if !layout.secondaryIndexes.isEmpty {
                    var merged = self.secondaryIndexes
                    var restoredEntryCount = 0
                    for (compoundKey, persisted) in layout.secondaryIndexes {
                        var restored: [CompoundIndexKey: Set<UUID>] = [:]
                        for (key, uuids) in persisted {
                            if var existing = restored[key] {
                                existing.formUnion(uuids)
                                restored[key] = existing
                            } else {
                                restored[key] = Set(uuids)
                            }
                            restoredEntryCount += uuids.count
                        }
                        if var current = merged[compoundKey] {
                            for (k, set) in restored {
                                if var existing = current[k] {
                                    existing.formUnion(set)
                                    current[k] = existing
                                } else {
                                    current[k] = set
                                }
                            }
                            merged[compoundKey] = current
                        } else {
                            merged[compoundKey] = restored
                        }
                    }
                    self.secondaryIndexes = merged
                    BlazeLogger.info("Restored persisted secondary indexes from layout (\(merged.count) indexes, ~\(restoredEntryCount) uuids).")
                } else {
                    // Only warn if we HAVE index definitions but they're not persisted
                    // If there are no definitions at all, this is expected for new/simple databases
                    if !layout.secondaryIndexDefinitions.isEmpty {
                        BlazeLogger.warn("No persisted secondary indexes found in layout or .indexes; using definitions only.")
                    } else {
                        BlazeLogger.trace("No secondary indexes defined (this is normal for new databases).")
                    }
                }
                }
                addMissingIndexDefinitions()
                // --- End: Ensure persisted secondary index data is restored correctly ---
                // --- Begin: Conditionally rebuild missing/empty secondary indexes ---
                try OpenProfileCollector.measure("collection.index_rebuild_if_needed") {
                var didRebuildAny = false
                
                // Only rebuild if we have records and definitions
                if !self.indexMap.isEmpty && !layout.secondaryIndexDefinitions.isEmpty {
                    BlazeLogger.info("🔍 [INIT] Checking if indexes need rebuild: \(self.indexMap.count) records, \(layout.secondaryIndexDefinitions.count) definitions")
                    for (compoundKey, fields) in layout.secondaryIndexDefinitions {
                        let needsRebuild: Bool = {
                            guard let inner = self.secondaryIndexes[compoundKey] else {
                                BlazeLogger.info("🔍 [INIT] Index '\(compoundKey)' is missing, needs rebuild")
                                return true
                            }
                            let isEmpty = inner.isEmpty
                            if isEmpty {
                                BlazeLogger.info("🔍 [INIT] Index '\(compoundKey)' is empty, needs rebuild")
                            } else {
                                BlazeLogger.info("🔍 [INIT] Index '\(compoundKey)' has \(inner.count) keys, no rebuild needed")
                            }
                            return isEmpty
                        }()
                        if needsRebuild {
                            BlazeLogger.info("Rebuilding index '\(compoundKey)' on fields: \(fields.joined(separator: ", "))")
                            var indexEntries: [CompoundIndexKey: Set<UUID>] = [:]
                            var unreadableRecords = 0
                            var abortedRebuild = false
                            for id in self.indexMap.keys {
                                if let record = try? self._fetchNoSync(id: id) {
                                    let doc = record.storage
                                    let rawKey = CompoundIndexKey.fromFields(doc, fields: fields)
                                    let normalizedComponents = rawKey.components.map { component -> AnyBlazeCodable in
                                        switch component {
                                        case .string(let s): return AnyBlazeCodable(s)
                                        case .int(let i): return AnyBlazeCodable(i)
                                        case .double(let d): return AnyBlazeCodable(d)
                                        case .bool(let b): return AnyBlazeCodable(b)
                                        case .date(let d): return AnyBlazeCodable(d)
                                        case .uuid(let u): return AnyBlazeCodable(u)
                                        case .data(let data): return AnyBlazeCodable(data)
                                        case .vector(let v): return AnyBlazeCodable(v)
                                        case .null: return AnyBlazeCodable("")
                                            case .array, .dictionary: return AnyBlazeCodable("")  // Arrays/dicts not supported in compound indexes
                                        }
                                    }
                                    let indexKey = CompoundIndexKey(normalizedComponents)
                                    var set = indexEntries[indexKey] ?? Set<UUID>()
                                    set.insert(id)
                                    indexEntries[indexKey] = set
                                } else {
                                    unreadableRecords += 1
                                    // Fail fast: a poisoned store can make init spend seconds rebuilding indexes
                                    // from unreadable records. Abort rebuild and keep runtime responsive.
                                    // After a recovery the saved entries are gone, so a partial index is the best one.
                                    if !recovered {
                                        abortedRebuild = true
                                        BlazeLogger.warn("⚠️ [INIT] Aborting rebuild for index '\(compoundKey)' after \(unreadableRecords) unreadable records (total records: \(self.indexMap.count))")
                                        break
                                    }
                                }
                            }
                            if abortedRebuild {
                                // Keep existing index state (often empty) and skip persistence churn.
                                continue
                            }
                            self.secondaryIndexes[compoundKey] = indexEntries
                            didRebuildAny = true
                            BlazeLogger.info("✅ Rebuilt index '\(compoundKey)' with \(indexEntries.count) keys")
                        }
                    }
                    if didRebuildAny {
                        BlazeLogger.warn("⚠️ Rebuilding indexes during init - THIS CALLS saveLayout()!")
                        try saveLayout()
                        BlazeLogger.warn("⚠️ saveLayout() completed in init")
                    }
                }
                }
                // --- End: Conditional rebuild ---
                if recovered {
                    if !cachedSearchIndexedFields.isEmpty {
                        let search = InvertedIndex()
                        search.indexRecords(try _fetchAllNoSync(), fields: cachedSearchIndexedFields)
                        cachedSearchIndex = search
                    }
                    try saveLayout()
                    try store.checkpoint()
                }
                // After a kill, nothing is only in the log any more. Until the first write the files are as complete as after
                // a close, and that write begins a log with an id of its own.
                store.finishWAL(catalog: metaURL)
            } catch {
                BlazeLogger.error("Failed to load layout from disk: \(error.localizedDescription) (type: \(type(of: error)), domain: \((error as NSError).domain), code: \((error as NSError).code))")
                BlazeLogger.error("Meta file path: \(metaURL.path), exists: \(FileManager.default.fileExists(atPath: metaURL.path))")
                
                // Never repair here. A rebuild from pages can bring back deleted records, and the
                // catalog may only be unreadable for now (a locked iPhone). Every file stays as it is.
                layoutSignatureVerified = false
                throw StorageLayout.openFailure(for: error, metaURL: metaURL)
            }
        } else {
                guard try store.fileSize() == 0 else {
                    layoutSignatureVerified = false
                    throw StorageLayout.missingCatalogError(metaURL: metaURL)
                }
                BlazeLogger.info("No layout found. Starting fresh.")
                addFormatVersion()
                self.indexMap = [:]
                self.nextPageIndex = 0
                self.secondaryIndexes = [:]
                self.cachedSearchIndex = nil
                self.cachedSearchIndexedFields = []
                try saveLayout()
                try attachToLog(afterRollback: false)
            }
        }
        
        /// Initializes a DynamicCollection using a preloaded StorageLayout, after a rollback to a savepoint.
        internal init(
            store: PageStore,
            layout: StorageLayout,
            metaURL: URL,
            project: String,
            encryptionKey: SymmetricKey,
            password: String? = nil,
            kdfSalt: Data? = nil
        ) throws {
            // Initialize all stored properties first
            self.store = store
            self.metaURL = metaURL
            self.project = project
            self.encryptionKey = encryptionKey
            self.password = password
            self.kdfSalt = kdfSalt ?? Self.defaultSalt
            self.versionManager = VersionManager()  // Initialize MVCC
            queue.setSpecific(key: queueKey, value: ())
            
            // Per-database record cache (isolated from other databases)
            let acquiredCache = RecordCache.acquire(forDatabase: store.fileURL.path)
            self.recordCache = acquiredCache.cache
            self.cacheOwnerToken = acquiredCache.token
            
            // B-tree index manager for range queries
            self.btreeIndexManager = BTreeIndexManager()
            
            // Convert [UUID: Int] to [UUID: [Int]] for backward compatibility
            // StorageLayout.indexMap is already [UUID: [Int]], no conversion needed
        self.indexMap = layout.indexMap
            self.nextPageIndex = layout.nextPageIndex
            // Start with persisted runtime indexes
            self.secondaryIndexes = layout.toRuntimeIndexes()
            
            // CRITICAL: Store secondaryIndexDefinitions and encodingFormat in memory
            // so saveLayout() can preserve them (prevents signature verification failures)
            self.secondaryIndexDefinitions = layout.secondaryIndexDefinitions
            addMissingIndexDefinitions()
            self.encodingFormat = layout.encodingFormat.isEmpty ? "blazeBinary" : layout.encodingFormat
            self.metaData = layout.metaData
            addFormatVersion()
            self.fieldTypes = layout.fieldTypes
            self.cachedDeletedPages = layout.deletedPages
            
            // Cache search index (stored property)
            self.cachedSearchIndex = layout.searchIndex
            self.cachedSearchIndexedFields = layout.searchIndexedFields
            do { try attachToLog(afterRollback: true) } catch { layoutSignatureVerified = false; throw error }
            
            // Now we can access computed properties (spatial and vector indexes)
            // Cache spatial index (computed property via extension)
            #if !BLAZEDB_LINUX_CORE
            // Vector and spatial indexes are handled by extensions in gated files
            // They will be rebuilt on first use via enableVectorIndex/enableSpatialIndex
            #endif
            // --- Begin: Rebuild missing or empty secondary indexes after reload ---
            var didRebuildAny = false
            for (compoundKey, fields) in layout.secondaryIndexDefinitions {
                let needsRebuild: Bool = {
                    guard let inner = self.secondaryIndexes[compoundKey] else { return true }
                    return inner.isEmpty
                }()
                if needsRebuild {
                    BlazeLogger.info("Rebuilding missing compound index '\(compoundKey)' ...")
                    var rebuilt: [CompoundIndexKey: Set<UUID>] = [:]
                    for id in self.indexMap.keys {
                        if let record = try? self._fetchNoSync(id: id) {
                            let doc = record.storage
                            let key = CompoundIndexKey.fromFields(doc, fields: fields)
                            rebuilt[key, default: []].insert(id)
                        }
                    }
                    self.secondaryIndexes[compoundKey] = rebuilt
                    didRebuildAny = true
                }
            }
            if didRebuildAny {
                do {
                    try self.saveLayout()
                } catch {
                    BlazeLogger.warn("Failed to save layout after index rebuild: \(error)")
                }
            }
            // --- End: Rebuild missing or empty secondary indexes ---
            
            // MVCC: Rebuild version manager from indexMap if MVCC is enabled
            // This ensures that count() and other MVCC operations work correctly after reload
            if mvccEnabled && !self.indexMap.isEmpty {
                BlazeLogger.debug("🔄 [MVCC] Rebuilding version manager from \(self.indexMap.count) records in indexMap...")
                // Ensure we have a valid version number (at least 1) for the records
                // If currentVersion is 0, we'll use version 1 for all records
                let baseVersion = max(versionManager.getCurrentVersion(), 1)
                // Set currentVersion to baseVersion to ensure future transactions see these records
                // Note: We can't directly set currentVersion, but we can ensure records use a valid version
                for (recordID, pageIndices) in self.indexMap {
                    guard let firstPageIndex = pageIndices.first else { continue }
                    // Create a version for each record in indexMap
                    // Use baseVersion (at least 1) so records are visible at any snapshot >= baseVersion
                    let version = RecordVersion(
                        recordID: recordID,
                        version: baseVersion,
                        pageNumber: firstPageIndex,
                        pageIndices: pageIndices,
                        createdAt: Date(), // We don't have the original creation time, use current time
                        deletedAt: nil,
                        createdByTransaction: baseVersion,
                        deletedByTransaction: 0
                    )
                    versionManager.addVersion(version)
                }
                // After adding all versions, ensure currentVersion is at least baseVersion
                // This ensures future transactions will see these records
                // Note: We increment currentVersion by calling nextVersion() enough times
                // to get it past baseVersion
                let currentAfterRebuild = versionManager.getCurrentVersion()
                if currentAfterRebuild < baseVersion {
                    // Increment currentVersion to baseVersion by calling nextVersion()
                    for _ in currentAfterRebuild..<baseVersion {
                        _ = versionManager.nextVersion()
                    }
                }
                let finalVersion = versionManager.getCurrentVersion()
                BlazeLogger.debug("🔄 [MVCC] ✅ Rebuilt version manager with \(versionManager.getAllVisibleRecordIDs(snapshot: finalVersion).count) visible records (baseVersion=\(baseVersion), finalVersion=\(finalVersion))")
            }
        }
        
        /// Creates a secondary index for a set of fields. Supports compound indexes (multi-field).
        /// Example: createIndex(on: ["status", "priority"])
        /// - Parameter fields: The fields to index together. Order matters for compound indexes.
        /// - Note: If called multiple times with same fields/order, is idempotent.
        /// - Assertion: Compound index keys are `<field1>+<field2>+...` and are used for both insertion and query.
        public func createIndex(on fields: [String]) throws {
            let key = fields.joined(separator: "+")
            try queue.sync(flags: .barrier) {
                if secondaryIndexes[key] == nil {
                    secondaryIndexes[key] = [:]
                }
                
                // Rebuild index for all existing records
                BlazeLogger.debug("Rebuilding index '\(key)' for \(indexMap.count) existing records")
                for (id, pageIndices) in indexMap {
                    guard let firstPageIndex = pageIndices.first else { continue }
                    do {
                        // Read and decode record (use overflow-aware read)
                        let data = try store.readPageWithOverflow(index: firstPageIndex)
                        guard let data = data, !data.isEmpty else {
                            BlazeLogger.debug("No data found for record \(id) at page \(firstPageIndex)")
                            continue
                        }
                        
                        // Check if page is completely empty (all zeros)
                        guard !data.allSatisfy({ $0 == 0 }) else {
                            BlazeLogger.debug("Empty data for record \(id) at page \(firstPageIndex)")
                            continue
                        }
                        
                        // ✅ FIX: Don't trim BlazeBinary data! It contains legitimate 0x00 bytes!
                        // Use BlazeBinaryDecoder (matches encoding!)
                        let record = try BlazeBinaryDecoder.decode(data)
                        let document = record.storage
                        
                        // Check if all required fields exist
                        guard fields.allSatisfy({ document[$0] != nil }) else {
                            BlazeLogger.debug("Skipping record \(id) for index '\(key)' — missing one or more fields")
                            continue
                        }
                        
                        // Build index key (same logic as insert())
                        let rawKey = CompoundIndexKey.fromFields(document, fields: fields)
                        let normalizedComponents = rawKey.components.map { component -> AnyBlazeCodable in
                            switch component {
                            case .string(let s): return AnyBlazeCodable(s)
                            case .int(let i): return AnyBlazeCodable(i)
                            case .double(let d): return AnyBlazeCodable(d)
                            case .bool(let b): return AnyBlazeCodable(b)
                            case .date(let d): return AnyBlazeCodable(d)
                            case .uuid(let u): return AnyBlazeCodable(u)
                            case .data(let data): return AnyBlazeCodable(data)
                            case .vector(let v): return AnyBlazeCodable(v)
                            case .null: return AnyBlazeCodable("")
                                            case .array, .dictionary: return AnyBlazeCodable("")  // Arrays/dicts not supported in compound indexes
                            }
                        }
                        let indexKey = CompoundIndexKey(normalizedComponents)
                        
                        // Add to index (Set, not Array)
                        if secondaryIndexes[key]?[indexKey] == nil {
                            secondaryIndexes[key]?[indexKey] = Set()
                        }
                        secondaryIndexes[key]?[indexKey]?.insert(id)
                        
                    } catch {
                        BlazeLogger.warn("Failed to rebuild index '\(key)' for record \(id): \(error)")
                    }
                }
                
                BlazeLogger.info("Rebuilt index '\(key)' with \(secondaryIndexes[key]?.count ?? 0) unique keys")
                
                // Update in-memory secondaryIndexDefinitions (will be saved by saveLayout() or persist())
                // This ensures signature verification passes when persist() is called after createIndex
                secondaryIndexDefinitions[key] = fields
                
                // Force save the layout to persist the index definition immediately
                // This uses saveLayout() which preserves all in-memory state including secondaryIndexDefinitions
                do {
                    BlazeLogger.info("Saving index definition for '\(key)'")
                    try saveLayout()
                    
                    // CRITICAL: Force file system sync to ensure layout is fully written before any subsequent reads
                    // This prevents signature verification failures when fetchMeta() is called immediately after
                    // CRITICAL: Use defer to ensure file handle is always closed, even if synchronizeFile() throws
                    if let fileHandle = FileHandle(forWritingAtPath: metaURL.path) {
                        defer {
                            fileHandle.closeFile()
                        }
                        fileHandle.synchronizeFile()
                    }
                    
                    BlazeLogger.info("Successfully saved index definition for '\(key)'")
                } catch {
                    BlazeLogger.error("Failed to persist index definition for '\(key)': \(error)")
                    throw BlazeDBError.invalidData(
                        reason: "Failed to create index on field(s) '\(key)': could not persist index definition to disk. Ensure the database file is writable and the disk is not full, then retry createIndex(on:)."
                    )
                }
            }
        }
        
        public func createIndex(on field: String) throws {
            try createIndex(on: [field])
        }
        
        /// Creates a B-tree index for range queries on a field
        /// B-tree indexes support: greaterThan, lessThan, greaterThanOrEqual, lessThanOrEqual, between
        /// - Parameter field: The field to create a range index on
        /// - Note: This also creates a regular hash index for equality queries
        public func createRangeIndex(on field: String) throws {
            // First create regular hash index for equality
            try createIndex(on: field)
            
            // Then create B-tree index for range queries
            let btreeIndex = btreeIndexManager.getOrCreateIndex(for: field)
            
            // Populate from existing records
            queue.sync(flags: .barrier) {
                BlazeLogger.debug("Building B-tree range index for field '\(field)' on \(indexMap.count) records")
                
                for (id, pageIndices) in indexMap {
                    guard let firstPageIndex = pageIndices.first,
                          let data = try? store.readPageWithOverflow(index: firstPageIndex),
                          !data.isEmpty,
                          !data.allSatisfy({ $0 == 0 }),
                          let record = try? BlazeBinaryDecoder.decode(data) else {
                        continue
                    }
                    
                    if let value = record.storage[field] {
                        btreeIndex.insert(key: ComparableField(value), value: id)
                    }
                }
                
                BlazeLogger.info("✅ B-tree range index created for '\(field)' with \(btreeIndex.count) entries")
            }
        }
        
        /// Check if a B-tree range index exists for a field
        public func hasRangeIndex(for field: String) -> Bool {
            return btreeIndexManager.hasIndex(for: field)
        }
        
        // Insertion logic supports all configured compound indexes (multi-field).
        // For every index in `secondaryIndexes`, the key is split into fields, and the correct compound index key is generated.
        public func insert(_ data: BlazeDataRecord) throws -> UUID {
            // MVCC Path: Use versioned insert with snapshot isolation
            if mvccEnabled {
                return try write {
                    var document = data.storage
                    let id: UUID
                    if let providedID = document["id"]?.uuidValue {
                        id = providedID
                    } else if let stringID = document["id"]?.stringValue, let parsed = UUID(uuidString: stringID) {
                        id = parsed
                    } else {
                        id = UUID()
                        document["id"] = .uuid(id)
                    }
                    if document["createdAt"] == nil {
                        document["createdAt"] = .date(Date())
                    }
                    document["project"] = .string(project)

                    // INSERT contract: explicit duplicate IDs must fail (use update/upsert for mutation).
                    if indexMap[id] != nil {
                        throw BlazeDBError.recordExists(
                            id: id,
                            suggestion: "Use upsert() to insert-or-update or update() for existing records."
                        )
                    }
                    
                    BlazeLogger.trace("📝 [INSERT] Single record insert: id=\(id.uuidString.prefix(8))")
                    // Free list is already in memory. Do not loadSecure the catalog:
                    // that JSON document contains indexMap for every record.
                    drainCachedDeletedPagesIntoMVCC()
                    
                    // Create MVCC transaction. write() returns the pages it allocated;
                    // indexMap does not contain this id until we publish them after commit.
                    let tx = MVCCTransaction(versionManager: versionManager, pageStore: store)
                    let record = BlazeDataRecord(document)
                    let pageIndices = try tx.write(recordID: id, record: record)
                    try tx.commit()
                    
                    // Trigger automatic GC (Phase 4)
                    gcManager.onTransactionCommit()
                    
                    indexMap[id] = pageIndices
                    // MVCC writes take fresh pages from the page store, not from nextPageIndex.
                    // Keep nextPageIndex past them so insertMany cannot allocate a live page.
                    nextPageIndex = max(nextPageIndex, (pageIndices.max() ?? -1) + 1)
                    BlazeLogger.trace("📝 [INSERT] Single record: id=\(id.uuidString.prefix(8)), pages=\(pageIndices), indexMap now has \(indexMap.count) entries")
                    
                    // Update all configured secondary indexes in memory immediately
                    for (compound, _) in secondaryIndexes {
                        let fields = compound.components(separatedBy: "+")
                        guard fields.allSatisfy({ document[$0] != nil }) else {
                            BlazeLogger.warn("Skipping index \(compound) for id \(id) — missing one or more fields.")
                            continue
                        }
                        let rawKey = CompoundIndexKey.fromFields(document, fields: fields)
                        let normalizedComponents = rawKey.components.map { component -> AnyBlazeCodable in
                            switch component {
                            case .string(let s): return AnyBlazeCodable(s)
                            case .int(let i): return AnyBlazeCodable(i)
                            case .double(let d): return AnyBlazeCodable(d)
                            case .bool(let b): return AnyBlazeCodable(b)
                            case .date(let d): return AnyBlazeCodable(d)
                            case .uuid(let u): return AnyBlazeCodable(u)
                            case .data(let data): return AnyBlazeCodable(data)
                            case .vector(let v): return AnyBlazeCodable(v)
                            case .null: return AnyBlazeCodable("")
                                            case .array, .dictionary: return AnyBlazeCodable("")  // Arrays/dicts not supported in compound indexes
                            }
                        }
                        let indexKey = CompoundIndexKey(normalizedComponents)
                        var inner = secondaryIndexes[compound] ?? [:]
                        var set = inner[indexKey] ?? Set<UUID>()
                        set.insert(id)
                        inner[indexKey] = set
                        secondaryIndexes[compound] = inner
                    }
                    
                    // Update B-tree indexes for range query support
                    btreeIndexManager.indexRecord(id: id, fields: document)
                    
                    // Update search index if enabled
                    #if !BLAZEDB_LINUX_CORE
                    try? updateSearchIndexOnInsert(record)
                    
                    // Update spatial index if enabled
                    updateSpatialIndexOnInsert(record)
                    
                    // Update vector index if enabled
                    updateVectorIndexOnInsert(record)
                    #endif
                    
                    countChange()
                    BlazeLogger.trace("💾 [FLUSH] MVCC: unsavedChanges=\(unsavedChanges) (threshold: \(metadataFlushThreshold))")
                    flushCatalogIfDue()
                    
                    return id
                }
            }
            
            // Legacy Path: Original single-version implementation
            let lockRequestMs = Self.writeForensicsEnabled ? Self.monotonicNowMs() : 0.0
            let writeProfile = WriteProfileCollector.isEnabled
            return try write {
                let forensicsEnabled = Self.writeForensicsEnabled
                let totalStartMs = Self.monotonicNowMs()
                let lockWaitMs = forensicsEnabled ? (Self.monotonicNowMs() - lockRequestMs) : 0.0
                var encodeMs = 0.0
                var fileAppendMs = 0.0
                var indexUpdateMs = 0.0
                var fsyncMs = 0.0

                var document = data.storage
                let id: UUID
                if let providedID = document["id"]?.uuidValue {
                    id = providedID
                } else if let stringID = document["id"]?.stringValue, let parsed = UUID(uuidString: stringID) {
                    id = parsed
                } else {
                    id = UUID()
                    document["id"] = .uuid(id)
                }
                if !copiesRecords {
                    // Only set createdAt if not already provided
                    if document["createdAt"] == nil {
                        document["createdAt"] = .date(Date())
                    }
                    document["project"] = .string(project)
                }
                // INSERT contract: explicit duplicate IDs must fail (use update/upsert for mutation).
                if indexMap[id] != nil {
                    throw BlazeDBError.recordExists(
                        id: id,
                        suggestion: "Use upsert() to insert-or-update or update() for existing records."
                    )
                }

                let writeProfileOwnsOp: Bool = {
                    guard writeProfile else { return false }
                    let alreadyOpen = WriteProfileCollector.hasOpenOperation
                    if !alreadyOpen {
                        WriteProfileCollector.beginOperation(
                            WriteProfileOperation(
                                path: .singleInsert,
                                batchSize: 1,
                                durabilityMode: "legacy_wal_publish_last",
                                recordBytes: 0,
                                steadyState: unsavedChanges > 0
                            )
                        )
                    }
                    return !alreadyOpen
                }()

                // Use BlazeBinaryEncoder for encoding (matches decoder!)
                // If lazy decoding is enabled, use v3 format with field table
                #if !BLAZEDB_LINUX_CORE
                // Lazy decoding handled by extensions when enabled
                // Currently disabled - use standard encoder
                #else
                // Lazy decoding not available on Linux
                #endif
                let tEncode = forensicsEnabled ? Self.monotonicNowMs() : 0
                let encoded: Data = try WriteProfileCollector.measure("encode") {
                    #if !BLAZEDB_LINUX_CORE
                    return try BlazeBinaryEncoder.encodeOptimized(BlazeDataRecord(document))
                    #else
                    return try BlazeBinaryEncoder.encode(BlazeDataRecord(document))
                    #endif
                }
                if forensicsEnabled {
                    encodeMs += Self.monotonicNowMs() - tEncode
                }

                var layout = pageAllocationLayout()
                let mainPageIndex: Int = WriteProfileCollector.measure("transaction.setup") {
                    allocatePage(layout: &layout)
                }
                
                // CRITICAL: Check if this page is already in use BEFORE writing
                // Writing it would destroy the record that lives there.
                guard !indexMap.values.contains(where: { $0.contains(mainPageIndex) }) else {
                    BlazeLogger.error("allocatePage returned page \(mainPageIndex), which a record already uses")
                    throw BlazeDBError.pageAllocationConflict(page: mainPageIndex)
                }
                // Publish-last commit: buffer pages, one sync, then catalog + metadata.
                let tPageWrite = forensicsEnabled ? Self.monotonicNowMs() : 0
                let pageIndices = try store.writePageWithOverflowUnsynchronized(
                    index: mainPageIndex,
                    plaintext: encoded,
                    allocatePage: {
                        // insert() owns `self` for this synchronous barrier call.
                        let overflowPage = self.allocatePage(layout: &layout)
                        // Never delete committed indexMap entries to "clear" an allocator collision.
                        let committedConflict = self.indexMap.values.contains { $0.contains(overflowPage) }
                        guard !committedConflict else {
                            BlazeLogger.error(
                                "❌ [INSERT] Overflow page \(overflowPage) already referenced by a committed indexMap entry — failing closed"
                            )
                            throw BlazeDBError.pageAllocationConflict(page: overflowPage)
                        }
                        return overflowPage
                    }
                )
                if forensicsEnabled {
                    fileAppendMs += Self.monotonicNowMs() - tPageWrite
                }

                let tFsync = forensicsEnabled ? Self.monotonicNowMs() : 0
                try store.synchronize()
                if forensicsEnabled {
                    fsyncMs += Self.monotonicNowMs() - tFsync
                }

                // Update nextPageIndex from layout (in case it was incremented by allocatePage)
                nextPageIndex = layout.nextPageIndex

                let tMetadata = forensicsEnabled ? Self.monotonicNowMs() : 0
                try WriteProfileCollector.measure("metadata.publish") {
                    // Catalog publish only after durable page writes.
                    indexMap[id] = pageIndices
                    let value = document["value"]?.intValue ?? -1
                    BlazeLogger.trace("📝 [INSERT] Legacy: Set indexMap[\(id.uuidString.prefix(8))] = \(pageIndices) (value: \(value))")
                    BlazeLogger.debug("📝 [INSERT] Legacy: Set indexMap[\(id.uuidString.prefix(8))] = \(pageIndices) (mainPage: \(mainPageIndex), value: \(value))")
                    
                    // Update all configured secondary indexes in memory immediately
                    for (compound, _) in secondaryIndexes {
                        let fields = compound.components(separatedBy: "+")
                        guard fields.allSatisfy({ document[$0] != nil }) else {
                            BlazeLogger.warn("Skipping index \(compound) for id \(id) — missing one or more fields.")
                            continue
                        }
                        let rawKey = CompoundIndexKey.fromFields(document, fields: fields)
                        let normalizedComponents = rawKey.components.map { component -> AnyBlazeCodable in
                            switch component {
                            case .string(let s): return AnyBlazeCodable(s)
                            case .int(let i): return AnyBlazeCodable(i)
                            case .double(let d): return AnyBlazeCodable(d)
                            case .bool(let b): return AnyBlazeCodable(b)
                            case .date(let d): return AnyBlazeCodable(d)
                            case .uuid(let u): return AnyBlazeCodable(u)
                            case .data(let data): return AnyBlazeCodable(data)
                                            case .vector(let v): return AnyBlazeCodable(v)
                                            case .null: return AnyBlazeCodable("")
                                            case .array, .dictionary: return AnyBlazeCodable("")  // Arrays/dicts not supported in compound indexes
                                        }
                        }
                        let indexKey = CompoundIndexKey(normalizedComponents)
                        var inner = secondaryIndexes[compound] ?? [:]
                        var set = inner[indexKey] ?? Set<UUID>()
                        set.insert(id)
                        inner[indexKey] = set
                        secondaryIndexes[compound] = inner
                    }
                    
                    // Update B-tree indexes for range query support
                    btreeIndexManager.indexRecord(id: id, fields: document)
                    
                    // The insert is durable in the WAL. The catalog follows with the next flush, since
                    // writing it here would cost O(records) per insert.
                    cachedDeletedPages = layout.deletedPages
                }
                if forensicsEnabled {
                    indexUpdateMs += Self.monotonicNowMs() - tMetadata
                }

                countChange()
                
                // NEW: Update search index if enabled
                #if !BLAZEDB_LINUX_CORE
                let record = BlazeDataRecord(document)
                try? updateSearchIndexOnInsert(record)
                
                // NEW: Update spatial index if enabled
                updateSpatialIndexOnInsert(record)
                
                // NEW: Update vector index if enabled
                updateVectorIndexOnInsert(record)
                #endif

                // Last, so that the saved search index includes this record.
                let tBatchSave = forensicsEnabled ? Self.monotonicNowMs() : 0
                flushCatalogIfDue()
                if forensicsEnabled {
                    fsyncMs += Self.monotonicNowMs() - tBatchSave
                }
                
                if forensicsEnabled {
                    Self.emitInsertTiming(
                        InsertTimingRecord(
                            schema: 1,
                            encodeMs: encodeMs,
                            lockWaitMs: lockWaitMs,
                            fileAppendMs: fileAppendMs,
                            fsyncMs: fsyncMs,
                            indexUpdateMs: indexUpdateMs,
                            totalMs: Self.monotonicNowMs() - totalStartMs
                        )
                    )
                }
                if writeProfileOwnsOp {
                    WriteProfileCollector.record("insert.total", milliseconds: Self.monotonicNowMs() - totalStartMs)
                    WriteProfileCollector.endOperation()
                }
                
                return id
            }
        }
        
        /// The collection of the database now. `vacuum()`, `restore(from:)` and a rollback put another one in the place of this
        /// one, and asking waits until they are done. Nil when no client uses this collection.
        internal var current: (() -> DynamicCollection?)?

        /// Runs a read, again in the current collection if this one was replaced after the caller had picked it up.
        internal func following<T>(_ read: (DynamicCollection) throws -> T) throws -> T {
            do {
                return try read(self)
            } catch {
                guard let now = current?(), now !== self else { throw error }
                return try now.following(read)
            }
        }

        /// Fetch a record by ID. Public version, synchronizes access via queue.
        public func fetch(id: UUID) throws -> BlazeDataRecord? {
            try following { try $0.fetchHere(id: id) }
        }

        private func fetchHere(id: UUID) throws -> BlazeDataRecord? {
            return try queue.sync {
                // Asked and read on the queue, so that every write before this one is visible, and
                // MVCC is not switched in between.
                if mvccEnabled {
                    return try MVCCTransaction(versionManager: versionManager, pageStore: store).read(recordID: id)
                }
                try requireOpen()
                return try _fetchNoSync(id: id)
            }
        }
        
        /// Internal, non-synchronized version of fetch(id:). Must only be called from within queue.sync/barrier blocks.
        /// Used internally to avoid nested sync calls and potential deadlocks.
        internal func _fetchNoSync(id: UUID) throws -> BlazeDataRecord? {
            // Capture a snapshot of indexMap to avoid concurrent modification issues
            // This prevents crashes when indexMap is being modified by other threads
            // Swift dictionaries are value types, so assignment creates a copy
            // Note: This is called from within queue.sync, so we should be safe, but
            // taking a snapshot prevents issues if indexMap is replaced during access
            let indexMapSnapshot = indexMap  // Creates a copy (dictionaries are value types)
            
            // Check indexMap first to ensure record exists in this database instance
            // This prevents cache hits from other database instances
            guard let pageIndices = indexMapSnapshot[id], let firstPageIndex = pageIndices.first else {
                // Record not in indexMap - remove from cache if present (might be stale)
                recordCache.remove(id: id)
                return nil
            }
            
            // Check cache after verifying record exists in indexMap (fast path)
            // But verify the record still exists in indexMap before returning cached value
            // This prevents returning cached records that were deleted concurrently
            if let cached = recordCache.get(id: id) {
                // Double-check record still exists (might have been deleted after cache lookup)
                // Use snapshot to avoid concurrent access
                if indexMapSnapshot[id] != nil {
                    return cached
                } else {
                    // Record was deleted - remove from cache and return nil
                    recordCache.remove(id: id)
                    return nil
                }
            }

            let maxDecodeAttempts = 3
            var attempt = 0
            var lastError: Error?
            
            while attempt < maxDecodeAttempts {
                attempt += 1
                do {
                    // Double-check record still exists before reading from disk
                    guard indexMapSnapshot[id] != nil else {
                        return nil
                    }
                    
                    let data: Data?
                    do {
                        data = try store.readPageWithOverflow(index: firstPageIndex)
                    } catch let error where error is CryptoKitError || error is BlazeDBError || error is PageStore.IOError {
                        throw error
                    } catch {
                        let errorDesc = error.localizedDescription.lowercased()
                        if errorDesc.contains("authentication") || errorDesc.contains("corrupt") || errorDesc.contains("invalid") || errorDesc.contains("cryptokit") {
                            throw error
                        }
                        // CRITICAL: Don't silently return nil - throw error so developers know read failed
                        // Returning nil makes it impossible to distinguish between "page doesn't exist" and "read failed"
                        BlazeLogger.error("Failed to read page \(firstPageIndex) for record \(id): \(error)")
                        throw BlazeDBError.corruptedData(location: "fetch(id: \(id))", reason: "Unable to read record data: \(error.localizedDescription). Try running db.compact() or restoring from backup.")
                    }
                    
                    guard let data = data, !data.allSatisfy({ $0 == 0 }) else {
                        // Not found is only true for a page that was emptied.
                        if data == nil { try store.requireEmptyPage(firstPageIndex) }
                        return nil
                    }
                    
                    do {
                        let record = try BlazeBinaryDecoder.decode(data)
                        
                        if let actualID = record.storage["id"]?.uuidValue {
                            if actualID != id {
                                let value = record.storage["value"]?.intValue ?? -1
                                BlazeLogger.error("CRITICAL ID MISMATCH: Requested \(id.uuidString.prefix(8)) from page \(firstPageIndex) but got record with ID \(actualID.uuidString.prefix(8)) (value: \(value)). This indicates indexMap corruption.")
                                for (mapID, mapPages) in indexMapSnapshot where mapPages.contains(firstPageIndex) {
                                    BlazeLogger.error("  indexMap[\(mapID.uuidString.prefix(8))] = \(mapPages)")
                                }
                                // Never return or cache another record's data under this id.
                                throw BlazeDBError.corruptedData(
                                    location: "fetch(id: \(id.uuidString))",
                                    reason: "The catalog points at a page that holds record \(actualID.uuidString)."
                                )
                            } else {
                                BlazeLogger.debug("✅ [FETCH] Record \(id.uuidString.prefix(8)) from page \(firstPageIndex) matches (value: \(record.storage["value"]?.intValue ?? -1))")
                            }
                        } else {
                            BlazeLogger.warn("⚠️ [FETCH] Record from page \(firstPageIndex) has no ID field!")
                        }
                        
                        recordCache.set(id: id, record: record)
                        return record
                    } catch let error as BlazeBinaryError {
                        lastError = error
                        let message = error.localizedDescription

                        // Backward-compatibility fallback: some legacy pages were stored as raw JSON
                        // documents instead of BlazeBinary. Decode them on read so migration/tests
                        // can still hydrate records before conversion.
                        if message.localizedCaseInsensitiveContains("invalid magic bytes")
                            || message.localizedCaseInsensitiveContains("not blazebinary")
                            || message.localizedCaseInsensitiveContains("invalid blazebinary") {
                            if let legacyStorage = try? JSONDecoder().decode([String: BlazeDocumentField].self, from: data) {
                                let legacyRecord = BlazeDataRecord(legacyStorage)
                                recordCache.set(id: id, record: legacyRecord)
                                return legacyRecord
                            }
                            if let wrappedRecord = try? JSONDecoder().decode(BlazeDataRecord.self, from: data) {
                                recordCache.set(id: id, record: wrappedRecord)
                                return wrappedRecord
                            }
                        }

                        if message.localizedCaseInsensitiveContains("data too short") ||
                            message.localizedCaseInsensitiveContains("crc") ||
                            message.localizedCaseInsensitiveContains("overflow") {
                            if attempt < maxDecodeAttempts {
                                let delay = Double(attempt) * 0.002
                                BlazeLogger.warn("⚠️ [FETCH] Decode attempt \(attempt) failed for record \(id.uuidString.prefix(8)) (page \(firstPageIndex)): \(message). Retrying in \(String(format: "%.3f", delay))s")
                                // NOTE: Thread.sleep is intentional. This synchronous retry loop
                                // requires blocking waits. Converting to async would require API changes.
                                Thread.sleep(forTimeInterval: delay)
                                continue
                            }
                        }
                        throw error
                    }
                } catch let error where error is CryptoKitError || error is BlazeDBError || error is PageStore.IOError || error is PageStore.PageError {
                    throw error
                } catch {
                    lastError = error
                    let errorDesc = error.localizedDescription.lowercased()
                    if errorDesc.contains("authentication") || errorDesc.contains("corrupt") || errorDesc.contains("invalid") || errorDesc.contains("cryptokit") {
                        throw error
                    }
                    // CRITICAL: Don't silently return nil - throw error so developers know fetch failed
                    // Returning nil makes it impossible to distinguish between "record doesn't exist" and "fetch failed"
                    BlazeLogger.error("Failed to decode record for id \(id): \(error)")
                    throw BlazeDBError.corruptedData(location: "fetch(id: \(id.uuidString))", reason: error.localizedDescription)
                }
            }
            
            if let lastError = lastError {
                throw lastError
            }
            return nil
        }
        
        public func fetchAll() throws -> [BlazeDataRecord] {
            try following { try $0.fetchAllHere() }
        }

        private func fetchAllHere() throws -> [BlazeDataRecord] {
            #if !BLAZEDB_LINUX_CORE
            // Off the queue, so that a repeated read does not wait for a write that runs. Every write clears the cache.
            if let cached = getCachedFetchAll() { return cached }
            #endif
            // MVCC Path: Fetch all visible records at current snapshot
            if let report = try mvccReport() { return try report.readableRecords() }
            
            // OPTIMIZED: Use parallel fetch for massive speedup!
            #if !BLAZEDB_LINUX_CORE
            return try _fetchAllOptimized()
            #else
            // On Linux, use basic fetchAll
            return try fetchAllBasic()
            #endif
        }
        
        // Basic fetchAll implementation for Linux (no optimizations)
        #if BLAZEDB_LINUX_CORE
        private func fetchAllBasic() throws -> [BlazeDataRecord] {
            return try queue.sync { try _fetchAllNoSync() }
        }
        #endif
        
        /// Every record the catalog lists: the readable ones, and which ones could not be read.
        internal func readAll() throws -> RecordReadReport {
            try following { try $0.mvccReport() ?? $0.queue.sync(execute: $0._readAllNoSync) }
        }

        /// The records visible to a new MVCC snapshot. Nil when MVCC is off or has no versions.
        internal func mvccReport() throws -> RecordReadReport? {
            // Switching MVCC on lists the records one by one, as a writer. Off the queue, a read at that moment
            // would find only the ones listed so far.
            let snapshot = reading { () -> (tx: MVCCTransaction, ids: [UUID])? in
                guard mvccEnabled else { return nil }
                let tx = MVCCTransaction(versionManager: versionManager, pageStore: store)
                let ids = versionManager.getAllVisibleRecordIDs(snapshot: tx.snapshotVersion)
                guard ids.isEmpty, !indexMap.isEmpty else { return (tx, ids) }
                BlazeLogger.warn("⚠️ [FETCHALL] MVCC lists no records while indexMap has \(indexMap.count) entries. Reading the ones in indexMap.")
                return nil
            }
            guard let (tx, ids) = snapshot else { return nil }
            var report = RecordReadReport(reading: ids, with: tx.read)
            if !report.isComplete {
                // A store that vacuum() closed meanwhile says nothing about the records.
                try store.requireOpen()
                // A delete may have freed the page after the record was listed. Look again without writers.
                let again = try exclusively {
                    let ids = report.unreadable.map(\.id).filter { indexMap[$0] != nil }
                    // This can have waited for vacuum().
                    if !ids.isEmpty { try store.requireOpen() }
                    // From the catalog. MVCC can be off by now, and then nobody keeps its versions up to date.
                    return RecordReadReport(reading: ids, with: _fetchNoSync)
                }
                report.records += again.records
                report.unreadable = again.unreadable
            }
            return report
        }

        internal func _readAllNoSync() throws -> RecordReadReport {
            try requireOpen()
            return RecordReadReport(reading: Array(indexMap.keys), with: _fetchNoSync)
        }
        
        public func fetchAll(byProject project: String) throws -> [BlazeDataRecord] {
            return try following { here in try here.queue.sync { try here._fetchAllNoSync() } }.filter { $0.storage["project"]?.stringValue == project }
        }
        
        public func update(id: UUID, with data: BlazeDataRecord) throws {
            // MVCC Path: Create new version for update
            if mvccEnabled {
                try write {
                    // Read current version
                    let tx = MVCCTransaction(versionManager: versionManager, pageStore: store)
                    guard let current = try tx.read(recordID: id) else {
                        throw BlazeDBError.recordNotFound(id: id)
                    }
                    
                    // Replace, exactly as the legacy path does (fields not in `data` are dropped).
                    let document = Self.replacementDocument(id: id, data: data)

                    // Write new version. Publish the pages write() allocated, not a
                    // lookup of indexMap from before this version existed.
                    let updatedRecord = BlazeDataRecord(document)
                    let pageIndices = try tx.write(recordID: id, record: updatedRecord)
                    try tx.commit()
                    
                    // Trigger automatic GC (Phase 4)
                    gcManager.onTransactionCommit()
                    
                    indexMap[id] = pageIndices
                    nextPageIndex = max(nextPageIndex, (pageIndices.max() ?? -1) + 1)
                    
                    // Update secondary indexes: remove old entry, add new entry
                    // Remove old keys from indexes
                    let oldDoc = current.storage
                    
                    // Deindex from B-tree indexes (Phase 4: range query support)
                    btreeIndexManager.deindexRecord(id: id, fields: oldDoc)
                    
                    for (compound, _) in secondaryIndexes {
                        let fields = compound.components(separatedBy: "+")
                        let oldKey = CompoundIndexKey.fromFields(oldDoc, fields: fields)
                        // Normalize the old key to match how it was stored
                        let normalizedOldComponents = oldKey.components.map { component -> AnyBlazeCodable in
                            switch component {
                            case .string(let s): return AnyBlazeCodable(s)
                            case .int(let i): return AnyBlazeCodable(i)
                            case .double(let d): return AnyBlazeCodable(d)
                            case .bool(let b): return AnyBlazeCodable(b)
                            case .date(let d): return AnyBlazeCodable(d)
                            case .uuid(let u): return AnyBlazeCodable(u)
                            case .data(let data): return AnyBlazeCodable(data)
                            case .vector(let v): return AnyBlazeCodable(v)
                            case .null: return AnyBlazeCodable("")
                                            case .array, .dictionary: return AnyBlazeCodable("")  // Arrays/dicts not supported in compound indexes
                            }
                        }
                        let normalizedOldKey = CompoundIndexKey(normalizedOldComponents)
                        if var inner = secondaryIndexes[compound] {
                            if var set = inner[normalizedOldKey] {
                                set.remove(id)
                                if set.isEmpty {
                                    inner.removeValue(forKey: normalizedOldKey)
                                } else {
                                    inner[normalizedOldKey] = set
                                }
                                secondaryIndexes[compound] = inner
                            }
                        }
                    }
                    
                    // Add new keys to indexes
                    for (compound, _) in secondaryIndexes {
                        let fields = compound.components(separatedBy: "+")
                        guard fields.allSatisfy({ document[$0] != nil }) else {
                            BlazeLogger.warn("Skipping index \(compound) for id \(id) — missing one or more fields.")
                            continue
                        }
                        let rawKey = CompoundIndexKey.fromFields(document, fields: fields)
                        let normalizedComponents = rawKey.components.map { component -> AnyBlazeCodable in
                            switch component {
                            case .string(let s): return AnyBlazeCodable(s)
                            case .int(let i): return AnyBlazeCodable(i)
                            case .double(let d): return AnyBlazeCodable(d)
                            case .bool(let b): return AnyBlazeCodable(b)
                            case .date(let d): return AnyBlazeCodable(d)
                            case .uuid(let u): return AnyBlazeCodable(u)
                            case .data(let data): return AnyBlazeCodable(data)
                            case .vector(let v): return AnyBlazeCodable(v)
                            case .null: return AnyBlazeCodable("")
                                            case .array, .dictionary: return AnyBlazeCodable("")  // Arrays/dicts not supported in compound indexes
                            }
                        }
                        let indexKey = CompoundIndexKey(normalizedComponents)
                        var inner = secondaryIndexes[compound] ?? [:]
                        var set = inner[indexKey] ?? Set<UUID>()
                        set.insert(id)
                        inner[indexKey] = set
                        secondaryIndexes[compound] = inner
                    }
                    
                    // Index in B-tree indexes (Phase 4: range query support)
                    btreeIndexManager.indexRecord(id: id, fields: document)
                    
                    // Invalidate cache (record was updated)
                    recordCache.remove(id: id)
                    
                    // Update search index if enabled
                    #if !BLAZEDB_LINUX_CORE
                    try? updateSearchIndexOnUpdate(updatedRecord)
                    
                    // Update spatial index if enabled
                    updateSpatialIndexOnUpdate(updatedRecord)
                    
                    // Update vector index if enabled
                    updateVectorIndexOnUpdate(updatedRecord)
                    #endif
                    
                    countChange()
                    flushCatalogIfDue()
                }
                return
            }
            
            // Legacy Path: Original implementation — barrier on all platforms (insert/delete already do).
            try write {
                try _updateNoSync(id: id, with: data)
            }
        }
        
        public func contains(_ id: UUID) -> Bool {
            queue.sync {
                guard mvccEnabled else { return indexMap[id] != nil }
                return versionManager.getVersion(recordID: id, snapshot: versionManager.getCurrentVersion()) != nil
            }
        }
        
        public func filter(_ isMatch: @escaping (BlazeDataRecord) -> Bool) throws -> [BlazeDataRecord] {
            // OPTIMIZED: Use parallel filter for large datasets
            #if !BLAZEDB_LINUX_CORE
            return try filterOptimized(isMatch)
            #else
            // On Linux, use basic filter — must not call fetchAllBasic() here
            // (it takes queue.sync again and deadlocks; #279).
            return try queue.sync {
                let all = try _fetchAllNoSync()
                return all.filter(isMatch)
            }
            #endif
        }
        
        /// Runs a BlazeQueryLegacy over all records, returning those for which the query applies.
        public func runQuery(_ query: BlazeQueryLegacy<[String: BlazeDocumentField]>) throws -> [BlazeDataRecord] {
            return try queue.sync {
                // Already on `queue` — use unsync fetch (#279 nested sync deadlock).
                let records = try _fetchAllNoSync()
                return query.apply(to: records.map { $0.storage }).compactMap { dict in
                    BlazeDataRecord(dict)
                }
            }
        }
        
        public func runQueryChained(_ query: BlazeQueryLegacy<[String: BlazeDocumentField]>) throws -> [BlazeDataRecord] {
            return try queue.sync {
                let records = try _fetchAllNoSync()
                return query.apply(to: records.map { $0.storage }).compactMap { dict in
                    BlazeDataRecord(dict)
                }
            }
        }
        
        public func runQuerySorted(_ query: BlazeQueryLegacy<[String: BlazeDocumentField]>) throws -> [BlazeDataRecord] {
            return try queue.sync {
                let records = try _fetchAllNoSync()
                return query.apply(to: records.map { $0.storage }).compactMap { dict in
                    BlazeDataRecord(dict)
                }
            }
        }
        
        public func runQueryRanged(_ query: BlazeQueryLegacy<[String: BlazeDocumentField]>) throws -> [BlazeDataRecord] {
            return try queue.sync {
                let records = try _fetchAllNoSync()
                return query.apply(to: records.map { $0.storage }).compactMap { dict in
                    BlazeDataRecord(dict)
                }
            }
        }
        
        public func fetchAllSorted(by key: String, ascending: Bool = true) throws -> [BlazeDataRecord] {
            return try queue.sync {
                let records = try _fetchAllNoSync()
                return records.sorted {
                    guard let lhs = $0.storage[key], let rhs = $1.storage[key] else { return false }
                    if ascending {
                        return String(describing: lhs) < String(describing: rhs)
                    } else {
                        return String(describing: lhs) > String(describing: rhs)
                    }
                }
            }
        }
        
        /// Removes the id from the entry that `record` has in each secondary index. Call it as a writer.
        private func removeFromSecondaryIndexes(id: UUID, record: BlazeDataRecord) {
            // Changed in place, over a copy of the names: a second reference to an index would make
            // the change copy all of it.
            for compound in Array(secondaryIndexes.keys) {
                let key = CompoundIndexKey.fromFields(record.storage, fields: compound.components(separatedBy: "+"))
                secondaryIndexes[compound]?[key]?.remove(id)
                if secondaryIndexes[compound]?[key]?.isEmpty == true {
                    secondaryIndexes[compound]?.removeValue(forKey: key)
                }
            }
        }

        /// Removes the id from the secondary and B-tree indexes. Call it as a writer, before the record
        /// leaves indexMap and its pages, which the fetch needs.
        private func removeFromIndexes(id: UUID, record: BlazeDataRecord?) {
            // `record` was read before this write, so the secondary indexes can have the id
            // under newer values. With such indexes it is only the fallback for the stored record.
            let known = secondaryIndexes.isEmpty ? record : nil
            if let recordToDeindex = known ?? (try? _fetchNoSync(id: id)) ?? record {
                removeFromSecondaryIndexes(id: id, record: recordToDeindex)
                btreeIndexManager.deindexRecord(id: id, fields: recordToDeindex.storage)
            }
        }

        internal func _deleteNoSync(id: UUID, record: BlazeDataRecord? = nil) throws {
            // Capture a snapshot of indexMap to avoid concurrent modification issues
            // This prevents crashes when indexMap is being modified by other threads
            let indexMapSnapshot = indexMap
            
            // Check if record exists - if not, delete is idempotent
            guard var pageIndices = indexMapSnapshot[id] else { return }
            // Older versions of the record go with it.
            if mvccEnabled { pageIndices = Array(Set(pageIndices).union(versionManager.pages(of: id))) }
            
            // 🔒 Atomic delete: backup state before modifications
            // Use snapshot for backup to avoid accessing indexMap again
            let indexBackup = secondaryIndexes
            let indexMapBackup = indexMapSnapshot  // Use snapshot instead of direct access
            
            do {
                // Remove from all indexes (persisting mutations)
                removeFromIndexes(id: id, record: record)
                
                // OPTIMIZATION: Batch delete all pages in a single sync block to reduce overhead
                // Delete all pages in overflow chain
                // Note: We already checked indexMapSnapshot[id] at the start, so we proceed with deletion
                
                // Load layout to track deleted pages for reuse
                var layout = pageAllocationLayout()
                
                // OPTIMIZATION: Batch delete all pages in a single sync block (not barrier)
                // Since we're already in DynamicCollection's queue.sync, we use regular sync
                // to allow concurrent reads. Barrier would block everything unnecessarily.
                // Use public deletePage API (works on both Apple and Linux)
                try store.deletePages(pageIndices)
                if mvccEnabled { _ = versionManager.removeRecord(id) }
                for pageIndex in pageIndices {
                    markPageForReuse(pageIndex: pageIndex, layout: &layout)
                }
                
                // Remove from indexMap (use removeValue for consistency with MVCC path)
                // We already verified the record exists at the start using indexMapSnapshot
                // Since we're in a sync block, we can safely modify indexMap here
                // Use a safe modification pattern to avoid crashes from concurrent indexMap replacement
                // Create a mutable copy, modify it, then assign back atomically
                // This pattern prevents crashes if indexMap is being replaced concurrently
                var mutableIndexMap = indexMap
                let removedPages = mutableIndexMap.removeValue(forKey: id)
                // Atomic assignment - safe within sync block
                indexMap = mutableIndexMap
                if let pages = removedPages {
                    BlazeLogger.debug("🗑️ [DELETE] Legacy: Removed indexMap[\(id.uuidString.prefix(8))] = \(pages), marking pages for reuse")
                } else {
                    BlazeLogger.warn("⚠️ [DELETE] Legacy: Tried to remove indexMap[\(id.uuidString.prefix(8))] but it wasn't in indexMap!")
                }
                
                // Update layout with deleted pages and indexMap
                // Never publish a mark below a live page, or the next insert takes that page.
                let maxReferencedPage = indexMap.values.lazy.flatMap { $0 }.max() ?? -1
                layout.nextPageIndex = max(layout.nextPageIndex, nextPageIndex, maxReferencedPage + 1)
                nextPageIndex = layout.nextPageIndex
                
                // Invalidate cache (record was deleted)
                recordCache.remove(id: id)
                
                countChange()
                // Only save the catalog periodically: the delete itself is durable in the WAL.
                cachedDeletedPages = layout.deletedPages
                flushCatalogIfDue()
                
                // OPTIMIZATION: Defer expensive index updates - they can be batched
                // These are optional and can be done lazily or in batch
                // NEW: Update search index if enabled
                // try? updateSearchIndexOnDelete(id)  // Deferred for performance
                
                // NEW: Update spatial index if enabled
                // updateSpatialIndexOnDelete(id)  // Deferred for performance
                
                // NEW: Update vector index if enabled
                // updateVectorIndexOnDelete(id)  // Deferred for performance
                
                // Success - changes persisted
            } catch {
                // 🔒 Restore state on failure, but only if record still exists in indexMap
                // (If another thread already deleted it, don't restore)
                if indexMap[id] != nil {
                    BlazeLogger.warn("Delete failed, restoring index state: \(error)")
                    secondaryIndexes = indexBackup
                    indexMap = indexMapBackup
                    throw error
                } else {
                    // Record was already deleted by another thread - this is fine, just return
                    BlazeLogger.debug("Delete failed but record was already deleted by another thread: \(error)")
                    return
                }
            }
        }
        
        public func delete(id: UUID, record: BlazeDataRecord? = nil) throws {
            // MVCC Path: Mark version as deleted
            if mvccEnabled {
                try write {
                    // Get page indices BEFORE removing from indexMap
                    let pageIndices = indexMap[id]
                    
                    let tx = MVCCTransaction(versionManager: versionManager, pageStore: store)
                    try tx.delete(recordID: id)
                    // Without this, recovery finds the record in the WAL and brings it back.
                    try store.emptyPagesOnRecovery(Array(Set(pageIndices ?? []).union(versionManager.pages(of: id))))
                    try tx.commit()
                    // From here the delete owns every page of every version of this record
                    // (freed below). Dropping the versions keeps version GC from freeing them
                    // again after another record reuses them.
                    let versionPages = versionManager.removeRecord(id)
                    
                    // Trigger automatic GC (Phase 4)
                    gcManager.onTransactionCommit()
                    
                    removeFromIndexes(id: id, record: record)
                    
                    // Update indexMap (remove from index)
                    let removedPages = indexMap.removeValue(forKey: id)
                    if let pages = removedPages {
                        BlazeLogger.debug("🗑️ [DELETE] MVCC: Removed indexMap[\(id.uuidString.prefix(8))] = \(pages)")
                    } else {
                        BlazeLogger.warn("⚠️ [DELETE] MVCC: Tried to remove indexMap[\(id.uuidString.prefix(8))] but it wasn't in indexMap!")
                    }
                    
                    // Track deleted pages for reuse
                    if let pageIndices = pageIndices, !pageIndices.isEmpty {
                        // MVCC: Add pages to pageGC.freePages directly (not layout.deletedPages).
                        // The record's versions are already gone (removeRecord above), so version
                        // GC can no longer free these pages a second time.
                        for pageIdx in Set(pageIndices).union(versionPages) {
                            versionManager.pageGC.markPageObsolete(pageIdx)
                        }
                        BlazeLogger.debug("🗑️ [DELETE] MVCC: Added \(pageIndices.count) pages to pageGC.freePages for reuse")
                        
                        // They belong to pageGC now, not to the free list in the catalog.
                        cachedDeletedPages.removeAll { pageIndices.contains($0) }
                    }

                    // The WAL already makes the delete durable, so the catalog can wait.
                    countChange()
                    
                    // Invalidate cache (record was deleted)
                    recordCache.remove(id: id)
                    
                    flushCatalogIfDue()
                }
                return
            }
            
            // Legacy Path: Original implementation
            // OPTIMIZATION: Pass record to avoid double-fetch
            // Legacy delete mutates shared indexes/layout state and must be serialized as a writer.
            try write {
                try _deleteNoSync(id: id, record: record)
            }
        }
        
        /// Destroys the entire collection, including data and layout files.
        public func destroy() throws {
            queue.sync(flags: .barrier) {
                // CRITICAL: Log file deletion errors instead of silently suppressing them
                // File deletion failures could indicate permission issues or file locks
                do {
                    try FileManager.default.removeItem(at: store.fileURL)
                } catch {
                    BlazeLogger.warn("⚠️ Failed to delete database file during destroy(): \(error)")
                }
                do {
                    try FileManager.default.removeItem(at: metaURL)
                } catch {
                    BlazeLogger.warn("⚠️ Failed to delete metadata file during destroy(): \(error)")
                }
                indexMap = [:]
                nextPageIndex = 0
                secondaryIndexes = [:]
            }
        }
        
        /// Fetch records using a compound index defined on multiple fields.
        /// - Parameters:
        ///   - fields: List of fields that were indexed together (order matters).
        ///   - values: List of values to match (order and count must match fields).
        /// - Returns: Records matching all indexed fields and values.
        /// - Example: fetch(byIndexedFields: ["status", "priority"], values: ["inProgress", 5])
        public func fetch(byIndexedFields fields: [String], values: [AnyHashable]) throws -> [BlazeDataRecord] {
            try following { try $0.fetchHere(byIndexedFields: fields, values: values) }
        }

        private func fetchHere(byIndexedFields fields: [String], values: [AnyHashable]) throws -> [BlazeDataRecord] {
            guard fields.count == values.count else {
                BlazeLogger.error("Fields and values count mismatch: \(fields.count) fields, \(values.count) values")
                throw BlazeDBError.invalidData(reason: "Fields and values count mismatch: \(fields.count) fields, \(values.count) values")
            }
            let compoundKey = fields.joined(separator: "+")
            
            // IMPORTANT: Use the same normalization logic as insert() to ensure keys match
            // Convert values to BlazeDocumentField, then use fromFields and normalize
            var tempDoc: [String: BlazeDocumentField] = [:]
            for (index, field) in fields.enumerated() {
                let value = values[index]
                let docField: BlazeDocumentField
                switch value {
                case let s as String: docField = .string(s)
                case let i as Int: docField = .int(i)
                case let d as Double: docField = .double(d)
                case let b as Bool: docField = .bool(b)
                case let date as Date: docField = .date(date)
                case let uuid as UUID: docField = .uuid(uuid)
                case let data as Data: docField = .data(data)
                default: docField = .string(String(describing: value))
                }
                tempDoc[field] = docField
            }
            
            // Use fromFields to create the raw key (same as insert)
            let rawKey = CompoundIndexKey.fromFields(tempDoc, fields: fields)
            // Normalize the components the same way as insert()
            let normalizedComponents = rawKey.components.map { component -> AnyBlazeCodable in
                switch component {
                case .string(let s): return AnyBlazeCodable(s)
                case .int(let i): return AnyBlazeCodable(i)
                case .double(let d): return AnyBlazeCodable(d)
                case .bool(let b): return AnyBlazeCodable(b)
                case .date(let d): return AnyBlazeCodable(d)
                case .uuid(let u): return AnyBlazeCodable(u)
                case .data(let data): return AnyBlazeCodable(data)
                                            case .vector(let v): return AnyBlazeCodable(v)
                                            case .null: return AnyBlazeCodable("")
                                            case .array, .dictionary: return AnyBlazeCodable("")  // Arrays/dicts not supported in compound indexes
                                        }
            }
            let indexKey = CompoundIndexKey(normalizedComponents)
            
            return try queue.sync {
                guard let uuids = secondaryIndexes[compoundKey]?[indexKey], !uuids.isEmpty else {
                    return []
                }
                return try uuids.compactMap { try _fetchNoSync(id: $0) }
            }
        }
        
        /// Saves everything. After it, a copy of the data file, the catalog and the salt is complete, until the next write.
        public func persist() throws {
            try persist(keepingLog: false)
        }

        /// - Parameter keepingLog: True when more follows at once, as in a transaction. The log then keeps its start, which
        ///   saves writing it again, and the other files still need it.
        internal func persist(keepingLog: Bool) throws {
            try queue.sync(flags: .barrier) {
                guard layoutSignatureVerified else {
                    let reason = "Cannot persist metadata: layout signature verification failed (read-only mode). Open the database with the correct password to persist changes."
                    BlazeLogger.error("💾 [PERSIST] \(reason)")
                    throw BlazeDBError.permissionDenied(operation: "persist", path: nil)
                }
                try store.synchronize()

                // Clear fetchAll cache to ensure fresh reads after persist
                #if !BLAZEDB_LINUX_CORE
                clearFetchAllCache()
                #endif
                
                // Save the catalog before the checkpoint clears the WAL. Until then the WAL is
                // what recovery uses to find changes the catalog does not list yet.
                try saveLayout()
                unsavedChanges = 0
                try store.checkpoint()
                changesInLog = 0
                if !keepingLog { store.finishWAL(catalog: metaURL) }
            }
        }

        internal func close() throws {
            try queue.sync(flags: .barrier) {
                guard !closed else { return }

                var flushError: Error?
                if unsavedChanges > 0, layoutSignatureVerified {
                    do {
                        try store.synchronize()
                        try saveLayout()
                        unsavedChanges = 0
                    } catch { flushError = error }  // release first, surface after
                }

                store.close(keepingWAL: flushError != nil, catalog: layoutSignatureVerified && !needsReopen ? metaURL : nil)
                releaseCaches()
                password = nil
                closed = true
                if let flushError { throw flushError }
            }
        }

        internal var isClosed: Bool { queue.sync { closed } }

        /// A closed store is not an unreadable record.
        internal func requireOpen() throws {
            guard !closed else {
                throw BlazeDBError.transactionFailed("The database was closed or replaced by vacuum() during this read")
            }
            guard !needsReopen else {
                throw BlazeDBError.transactionFailed("The last transaction could not be finished; close and reopen the database before continuing")
            }
        }

        // Synchronous vacuum closes the store while it already owns this queue. Release the
        // entry we own and mark closed, so no later deinit can evict a replacement's entry.
        internal func releaseAfterDirectStoreClose() {
            releaseCaches()
            closed = true
        }

        /// The caches live outside this object, and would keep its records in memory after it is gone.
        private func releaseCaches() {
            RecordCache.release(forDatabase: store.fileURL.path, token: cacheOwnerToken)
            #if !BLAZEDB_LINUX_CORE
            clearFetchAllCache()
            #endif
        }
        
        private func countChange() {
            unsavedChanges += 1
            changesInLog += 1
            // Here, so that no kind of write can forget it.
            #if !BLAZEDB_LINUX_CORE
            clearFetchAllCache()
            #endif
        }

        /// Saves the catalog and empties the WAL after every `metadataFlushThreshold` changes. That
        /// bounds the memory its pages take, the work of the next recovery, and what 2.8.2 can lose.
        private func flushCatalogIfDue() {
            // Without this WAL there is nothing to bring an older catalog up to date from.
            guard max(unsavedChanges, changesInLog) >= metadataFlushThreshold || store.wal == nil else { return }
            saveCatalogAfterDurableWrite()
        }

        /// For writes that are already committed to the WAL. They took effect whether or not the
        /// catalog can be saved now, so a failure here must not be reported as theirs.
        /// - Parameter batch: changes of a batch that did not count them one by one.
        internal func saveCatalogAfterDurableWrite(batch: Int = 0) {
            changesInLog += batch
            do {
                try saveLayout()
                unsavedChanges = 0
            } catch {
                // On iOS the catalog cannot be written while the device is locked. The next change tries again.
                // It also tells close() to keep the WAL, which is the only place that lists these changes.
                unsavedChanges = max(unsavedChanges, metadataFlushThreshold)
                BlazeLogger.warn("Could not save the catalog, will retry: \(error)")
                return
            }
            // The catalog can now list records whose pages are only in the WAL. 2.8.2 applies just the
            // first commit of such a WAL and then empties it, so what it can lose has to stay small.
            guard changesInLog >= metadataFlushThreshold || (store.walStats()?.logFileSize ?? 0) > metadataFlushThreshold * store.pageSize else { return }
            // Every checkpoint writes the whole WAL to the data file. While that fails, trying again at each change
            // would take longer and longer. The WAL keeps everything until it works.
            changesInLog = 0
            do {
                try store.checkpoint()
            } catch {
                BlazeLogger.warn("Could not empty the WAL, will retry: \(error)")
            }
        }

        /// Has the first record of the log noted in the catalog. That happens in the middle of a write, whose changes are
        /// in memory and not confirmed yet, so a catalog that has to be saved for it is the one from the disk.
        private func attachToLog(afterRollback: Bool) throws {
            try store.attachCatalog(at: metaURL, afterRollback: afterRollback) { [metaURL, encryptionKey, password, kdfSalt] in
                let layout = try StorageLayout.loadSecure(from: metaURL, signingKey: encryptionKey, password: password, salt: kdfSalt)
                try layout.saveSecure(to: metaURL, signingKey: encryptionKey)
                do {
                    try BlazeAuthoritativeFileOps.syncFolder(of: metaURL)
                } catch {
                    // The catalog is in place. Only a power loss could bring the one before it back.
                    BlazeLogger.warn("Could not sync the folder of the catalog: \(error)")
                }
            }
        }

        internal func saveLayout() throws {
            try requireOpen()
            guard layoutSignatureVerified else {
                let reason = "Cannot save layout because signature verification failed. Open database with correct password."
                BlazeLogger.error("💾 [SAVELAYOUT] \(reason)")
                throw BlazeDBError.permissionDenied(operation: "saveLayout", path: nil)
            }
            var layout = mutationLayoutFromMemory()
            
            // CRITICAL: Ensure nextPageIndex is at least as large as the highest deleted page
            // This ensures nextPageIndex reflects the highest page ever allocated
            if let maxDeletedPage = layout.deletedPages.max() {
                layout.nextPageIndex = max(layout.nextPageIndex, nextPageIndex, maxDeletedPage + 1)
                // Update in-memory nextPageIndex to reflect the saved value
                self.nextPageIndex = layout.nextPageIndex
            } else {
                // No deleted pages, but still ensure nextPageIndex is correct
                layout.nextPageIndex = max(layout.nextPageIndex, nextPageIndex)
                self.nextPageIndex = layout.nextPageIndex
            }
            
            // Log state before saving for debugging
            BlazeLogger.debug("💾 [SAVELAYOUT] Saving layout: indexMap.count=\(indexMap.count), nextPageIndex=\(nextPageIndex), secondaryIndexes.count=\(secondaryIndexes.count), deletedPages.count=\(layout.deletedPages.count)")
            
            do {
                // SECURITY: Save with HMAC signature for tamper detection
                // The catalog must never list pages that are not durable yet.
                try store.synchronize()
                try layout.saveSecure(to: metaURL, signingKey: encryptionKey)
                cachedDeletedPages = layout.deletedPages
                
                BlazeLogger.debug("💾 [SAVELAYOUT] ✅ Layout saved successfully")
            } catch {
                BlazeLogger.error("💾 [SAVELAYOUT] ❌ Failed to save layout: \(error)")
                throw error
            }
        }
        
        // Ensure unsaved changes are flushed on cleanup
        deinit {
            try? close()
            
            // CRITICAL: Clean up static dictionary references to prevent memory leaks
            // When DynamicCollection is deallocated, remove its cache and pool from static dictionaries
            // This allows the actors (AsyncQueryCache and OperationPool) to be deallocated
            #if !BLAZEDB_LINUX_CORE
            let id = ObjectIdentifier(self)
            DynamicCollection.cleanupAsyncResources(for: id)
            #endif
        }
        
        /// Dumps the raw CBOR data for each page index in the collection.
        public func rawDump() throws -> [Int: Data] {
            try queue.sync {
                try requireOpen()
                var result: [Int: Data] = [:]
                for (_, pageIndices) in indexMap {
                    guard let firstPageIndex = pageIndices.first else { continue }
                    result[firstPageIndex] = try store.readPageWithOverflow(index: firstPageIndex)
                }
                return result
            }
        }
        
        /// Soft-deletes a record by marking it as deleted.
        public func softDelete(id: UUID) throws {
            try write {
                guard let record = try _fetchNoSync(id: id) else { return }
                var storage = record.storage
                storage["isDeleted"] = .bool(true)
                try _updateNoSync(id: id, with: BlazeDataRecord(storage))
            }
        }

        /// Returns a consistent snapshot of records eligible for purge.
        internal func softDeletedRecords() throws -> [(id: UUID, record: BlazeDataRecord)] {
            try queue.sync {
                try indexMap.keys.compactMap { id in
                    guard let record = try _fetchNoSync(id: id),
                          record.storage["isDeleted"]?.boolValue == true else {
                        return nil
                    }
                    return (id, record)
                }
            }
        }
        
        /// Permanently removes all soft-deleted records from disk.
        public func purge() throws {
            try purge(ids: nil)
        }

        /// Permanently removes the specified soft-deleted records. Passing nil
        /// preserves the public API's "purge all" behavior.
        ///
        /// `onDelete` is called after each delete, because the deletes stay when this throws at the end.
        internal func purge(ids: Set<UUID>?, onDelete: (UUID) -> Void = { _ in }) throws {
            try queue.sync(flags: .barrier) {
                // Use snapshot to avoid concurrent modification issues
                // Note: We're in a barrier block, but still use snapshot for safety
                let indexMapSnapshot = indexMap
                let allIDs = ids.map(Array.init) ?? Array(indexMapSnapshot.keys)
                var purgeErrors: [Error] = []
                
                for id in allIDs {
                    do {
                        if let record = try _fetchNoSync(id: id),
                           let isDeleted = record.storage["isDeleted"]?.boolValue, isDeleted {
                            try _deleteNoSync(id: id)
                            onDelete(id)
                        }
                    } catch {
                        // CRITICAL: Collect errors instead of silently suppressing them
                        // Developers need to know if purge failed for some records
                        BlazeLogger.error("Failed to purge record \(id.uuidString): \(error)")
                        purgeErrors.append(error)
                    }
                }
                
                // CRITICAL: Throw error if any purge operations failed
                // This ensures developers know when purge didn't complete successfully
                if !purgeErrors.isEmpty {
                    let firstError = purgeErrors.first?.localizedDescription ?? "Unknown error"
                    let errorMsg = "Purge failed for \(purgeErrors.count) record(s). First error: \(firstError)"
                    throw BlazeDBError.transactionFailed(errorMsg)
                }
            }
        }
        
        /// The record update(id:with:) stores, on the legacy and MVCC paths alike: `data`
        /// plus the record's own id and a fresh updatedAt. Fields not in `data` (including
        /// createdAt and project) are dropped; updateFields is the partial update.
        private static func replacementDocument(id: UUID, data: BlazeDataRecord) -> [String: BlazeDocumentField] {
            var document = data.storage
            document["id"] = .uuid(id)
            document["updatedAt"] = .date(Date())
            return document
        }

        internal func _updateNoSync(id: UUID, with data: BlazeDataRecord) throws {
            // Use snapshot to avoid concurrent modification issues
            let indexMapSnapshot = indexMap
            guard let pageIndices = indexMapSnapshot[id], let firstPageIndex = pageIndices.first else {
                throw NSError(domain: "DynamicCollection", code: 404, userInfo: [NSLocalizedDescriptionKey: "Record not found"])
            }
            
            // 🔒 Atomic update: backup state before modifications
            let indexBackup = secondaryIndexes
            let indexMapBackup = indexMapSnapshot  // Backup indexMap for rollback
            
            // Note: Page allocation tracking is done in the inner scope for this code path
            // The outer scope doesn't allocate pages directly
            _ = nextPageIndex  // Reference to suppress unused warning
            
            do {
                // Remove old keys (normalize to match how they were stored)
                // CRITICAL: Log errors instead of silently suppressing them
                // Silent failures could hide corruption or I/O issues
                let record: BlazeDataRecord?
                do {
                    record = try _fetchNoSync(id: id)
                } catch {
                    // Log error but continue - record might not exist or might be corrupted
                    // This is non-critical for update (we'll just skip old key removal)
                    BlazeLogger.warn("⚠️ Failed to fetch record \(id.uuidString.prefix(8)) for index update during update: \(error)")
                    record = nil
                }
                if let record = record {
                    let oldDoc = record.storage
                    
                    // Deindex from B-tree indexes (Phase 4: range query support)
                    btreeIndexManager.deindexRecord(id: id, fields: oldDoc)
                    
                    for (compound, _) in secondaryIndexes {
                        let fields = compound.components(separatedBy: "+")
                        let oldKey = CompoundIndexKey.fromFields(oldDoc, fields: fields)
                        // Normalize the old key to match how it was stored during insert
                        let normalizedOldComponents = oldKey.components.map { component -> AnyBlazeCodable in
                            switch component {
                            case .string(let s): return AnyBlazeCodable(s)
                            case .int(let i): return AnyBlazeCodable(i)
                            case .double(let d): return AnyBlazeCodable(d)
                            case .bool(let b): return AnyBlazeCodable(b)
                            case .date(let d): return AnyBlazeCodable(d)
                            case .uuid(let u): return AnyBlazeCodable(u)
                            case .data(let data): return AnyBlazeCodable(data)
                            case .vector(let v): return AnyBlazeCodable(v)
                            case .null: return AnyBlazeCodable("")
                                            case .array, .dictionary: return AnyBlazeCodable("")  // Arrays/dicts not supported in compound indexes
                            }
                        }
                        let normalizedOldKey = CompoundIndexKey(normalizedOldComponents)
                        if var inner = secondaryIndexes[compound] {
                            if var set = inner[normalizedOldKey] {
                                set.remove(id)
                                if set.isEmpty {
                                    inner.removeValue(forKey: normalizedOldKey)
                                } else {
                                    inner[normalizedOldKey] = set
                                }
                                secondaryIndexes[compound] = inner
                            }
                        }
                    }
                }
                
                let document = Self.replacementDocument(id: id, data: data)

                // Add to indexes (use same normalization as insert for consistency)
                for (compound, _) in secondaryIndexes {
                    let fields = compound.components(separatedBy: "+")
                    let rawKey = CompoundIndexKey.fromFields(document, fields: fields)
                    // Normalize the components the same way as insert()
                    let normalizedComponents = rawKey.components.map { component -> AnyBlazeCodable in
                        switch component {
                        case .string(let s): return AnyBlazeCodable(s)
                        case .int(let i): return AnyBlazeCodable(i)
                        case .double(let d): return AnyBlazeCodable(d)
                        case .bool(let b): return AnyBlazeCodable(b)
                        case .date(let d): return AnyBlazeCodable(d)
                        case .uuid(let u): return AnyBlazeCodable(u)
                        case .data(let data): return AnyBlazeCodable(data)
                                            case .vector(let v): return AnyBlazeCodable(v)
                                            case .null: return AnyBlazeCodable("")
                                            case .array, .dictionary: return AnyBlazeCodable("")  // Arrays/dicts not supported in compound indexes
                                        }
                    }
                    let indexKey = CompoundIndexKey(normalizedComponents)
                    var inner = secondaryIndexes[compound] ?? [:]
                    var set = inner[indexKey] ?? Set<UUID>()
                    set.insert(id)
                    inner[indexKey] = set
                    secondaryIndexes[compound] = inner
                }
                
                // Index in B-tree indexes (Phase 4: range query support)
                btreeIndexManager.indexRecord(id: id, fields: document)
                
                // 🔒 Write to disk BEFORE committing index changes
                // Use BlazeBinaryEncoder for encoding (matches decoder!)
                let encoded = try BlazeBinaryEncoder.encode(BlazeDataRecord(document))
                
                // Preserve old page indices so we can clean them up AFTER the new data is written.
                // This ensures that if a crash happens mid-write (before the main page pointer is updated),
                // the old overflow chain is still intact and readable.
                let oldPageIndices = pageIndices
                
                // Write the new record (main page overwritten last, after overflow chain is written)
                // Track allocation outside do-catch so catch block can access them
                var allocatedPageCount = 0  // Track how many pages we allocate
                let nextPageIndexBefore = nextPageIndex  // Save starting value for rollback
                let newPageIndices: [Int]
                
                do {
                    newPageIndices = try store.writePageWithOverflowUnsynchronized(
                        index: firstPageIndex,
                        plaintext: encoded,
                        allocatePage: { [weak self] in
                            guard let self = self else { throw NSError(domain: "DynamicCollection", code: 1, userInfo: [NSLocalizedDescriptionKey: "Collection deallocated"]) }
                            let pageIndex = self.nextPageIndex
                            self.nextPageIndex += 1
                            allocatedPageCount += 1  // Track allocation
                            return pageIndex
                        }
                    )
                    // Commits the main page and its overflow pages together.
                    try store.synchronize()
                } catch {
                    // CRITICAL: Rollback nextPageIndex if write failed
                    // This prevents nextPageIndex from being ahead of actual disk state
                    if allocatedPageCount > 0 {
                        nextPageIndex = nextPageIndexBefore
                        BlazeLogger.warn("⚠️ Rolling back nextPageIndex by \(allocatedPageCount) pages due to write failure")
                    }
                    // If writing new data fails, rethrow without touching the old pages (still intact)
                    throw error
                }
                
                // Update indexMap with new page indices (now pointing to the freshly written record)
                indexMap[id] = newPageIndices

                
                recordCache.remove(id: id)
                #if !BLAZEDB_LINUX_CORE
                clearFetchAllCache()
                
                // NEW: Update search index if enabled
                let updatedRecord = BlazeDataRecord(document)
                try? updateSearchIndexOnUpdate(updatedRecord)
                
                // NEW: Update spatial index if enabled
                updateSpatialIndexOnUpdate(updatedRecord)
                
                // NEW: Update vector index if enabled
                updateVectorIndexOnUpdate(updatedRecord)
                #endif
                
                // Clean up old overflow pages ONLY AFTER the new record is safely written.
                // Skip the first page index because it has already been overwritten with the new record data.
                if oldPageIndices.count > 1 {
                    do {
                        try store.deletePages(Array(Set(oldPageIndices.dropFirst())))
                    } catch {
                        // The update itself is durable. These pages stay unused until VACUUM.
                        BlazeLogger.warn("⚠️ Failed to delete old overflow pages during update: \(error)")
                    }
                }
                
                // Last, so that the saved search index includes this change. After a crash, open takes
                // the new pages and the next free page from the WAL.
                countChange()
                flushCatalogIfDue()
            } catch {
                // 🔒 Restore index state on failure
                // CRITICAL: Restore both secondaryIndexes AND indexMap if saveLayout() failed
                // This prevents indexMap from being out of sync with persisted layout
                BlazeLogger.warn("Update failed, restoring index state: \(error)")
                secondaryIndexes = indexBackup
                // Restore indexMap if it was modified (write succeeded but saveLayout failed)
                if indexMap[id] != indexMapBackup[id] {
                    indexMap = indexMapBackup
                    BlazeLogger.warn("⚠️ Restored indexMap due to saveLayout() failure")
                }
                // Note: Page allocation rollback is handled in inner scope where pages are actually allocated
                throw error
            }
        }
        
        internal func query() -> BlazeQueryContext {
            return BlazeQueryContext(collection: self)
        }
    }

    /// Persist the current layout to disk.
    extension DynamicCollection {
        
        /**
         Fetches all records where the value of a specific field (that has a secondary index) equals the provided value.
         
         - Parameters:
         - field: The name of the field to query. This field **must** have a secondary index created via `createIndex(on:)` beforehand, or the lookup will fail.
         - value: The value to search for. Must be `AnyHashable` and match the type of the indexed field.
         
         - Returns: An array of `BlazeDataRecord` objects whose `field` equals `value`. Returns an empty array if no records match or if the index or value is not present.
         
         - Note: This method is efficient as it leverages the secondary index. If the index for the field does not exist, this will always return an empty array.
         */
        public func fetch(byIndexedField field: String, value: AnyHashable) throws -> [BlazeDataRecord] {
            try following { try $0.fetchHere(byIndexedField: field, value: value) }
        }

        private func fetchHere(byIndexedField field: String, value: AnyHashable) throws -> [BlazeDataRecord] {
            // Synchronize access to collection state.
            return try queue.sync {
                // Build list of normalized values to try (handle cross-type storage)
                var valuesToTry: [AnyBlazeCodable] = []
                
                switch value {
                case let s as String:
                    valuesToTry.append(AnyBlazeCodable(s))
                case let i as Int:
                    valuesToTry.append(AnyBlazeCodable(i))
                    // Ints might be stored as Doubles
                    valuesToTry.append(AnyBlazeCodable(Double(i)))
                    // Only try Bool conversion for 0 and 1
                    if i == 0 {
                        valuesToTry.append(AnyBlazeCodable(false))
                    } else if i == 1 {
                        valuesToTry.append(AnyBlazeCodable(true))
                    }
                case let d as Double:
                    valuesToTry.append(AnyBlazeCodable(d))
                    // Doubles might be stored as Ints (if whole number)
                    if d.truncatingRemainder(dividingBy: 1.0) == 0 {
                        valuesToTry.append(AnyBlazeCodable(Int(d)))
                    }
                case let b as Bool:
                    valuesToTry.append(AnyBlazeCodable(b))
                    // Bools might be stored as Ints
                    valuesToTry.append(AnyBlazeCodable(b ? 1 : 0))
                case let date as Date:
                    valuesToTry.append(AnyBlazeCodable(date))
                    // Dates might be stored as Double (timestamp)
                    valuesToTry.append(AnyBlazeCodable(date.timeIntervalSinceReferenceDate))
                    // Dates might be stored as Int (whole-second timestamp)
                    let timestamp = date.timeIntervalSinceReferenceDate
                    if timestamp.truncatingRemainder(dividingBy: 1.0) == 0 {
                        valuesToTry.append(AnyBlazeCodable(Int(timestamp)))
                    }
                case let uuid as UUID:
                    valuesToTry.append(AnyBlazeCodable(uuid))
                    // UUIDs might be stored as Strings
                    valuesToTry.append(AnyBlazeCodable(uuid.uuidString))
                case let data as Data:
                    valuesToTry.append(AnyBlazeCodable(data))
                default:
                    BlazeLogger.warn("Unsupported index value type: \(type(of: value))")
                    return []
                }
                
                // Try all normalized forms and collect all matching UUIDs
                // IMPORTANT: Use the same normalization logic as insert() to ensure keys match
                var matchedUUIDs = Set<UUID>()
                BlazeLogger.debug("🔍 [FETCH] Querying index '\(field)' for value '\(value)'")
                BlazeLogger.debug("🔍 [FETCH] Index '\(field)' exists: \(secondaryIndexes[field] != nil)")
                if let index = secondaryIndexes[field] {
                    BlazeLogger.debug("🔍 [FETCH] Index '\(field)' has \(index.count) keys")
                }
                for normalizedValue in valuesToTry {
                    // Use the same normalization logic as insert() to ensure keys match
                    // Convert AnyBlazeCodable to BlazeDocumentField
                    let docField: BlazeDocumentField
                    switch normalizedValue {
                    case .string(let s): docField = .string(s)
                    case .int(let i): docField = .int(i)
                    case .double(let d): docField = .double(d)
                    case .bool(let b): docField = .bool(b)
                    case .date(let d): docField = .date(d)
                    case .uuid(let u): docField = .uuid(u)
                    case .data(let data): docField = .data(data)
                    }
                    // Create a temporary document with the value to use fromFields
                    let tempDoc: [String: BlazeDocumentField] = [field: docField]
                    let rawKey = CompoundIndexKey.fromFields(tempDoc, fields: [field])
                    // Normalize the components the same way as insert() to ensure exact match
                    // IMPORTANT: Use AnyBlazeCodable(value) constructor (not explicit enum cases)
                    // to match exactly what insert() does
                    let normalizedComponents = rawKey.components.map { component -> AnyBlazeCodable in
                        // Extract the underlying value and recreate AnyBlazeCodable using the same constructor as insert()
                        switch component {
                        case .string(let s): return AnyBlazeCodable(s)
                        case .int(let i): return AnyBlazeCodable(i)
                        case .double(let d): return AnyBlazeCodable(d)
                        case .bool(let b): return AnyBlazeCodable(b)
                        case .date(let d): return AnyBlazeCodable(d)
                        case .uuid(let u): return AnyBlazeCodable(u)
                        case .data(let data): return AnyBlazeCodable(data)
                                            case .vector(let v): return AnyBlazeCodable(v)
                                            case .null: return AnyBlazeCodable("")
                                            case .array, .dictionary: return AnyBlazeCodable("")  // Arrays/dicts not supported in compound indexes
                                        }
                    }
                    let indexKey = CompoundIndexKey(normalizedComponents)
                    
                    // Try both normalized and raw keys to handle any edge cases
                    if let uuids = secondaryIndexes[field]?[indexKey] {
                        matchedUUIDs.formUnion(uuids)
                    } else if let uuids = secondaryIndexes[field]?[rawKey] {
                        // Fallback: try raw key in case normalization creates different instances
                        matchedUUIDs.formUnion(uuids)
                    }
                }
                
                BlazeLogger.debug("🔍 [FETCH] Total matched UUIDs: \(matchedUUIDs.count)")
                guard !matchedUUIDs.isEmpty else {
                    BlazeLogger.warn("🔍 [FETCH] No matches found for index '\(field)' with value '\(value)'")
                    return []
                }
                
                return try matchedUUIDs.compactMap { try _fetchNoSync(id: $0) }
            }
        }
        
        public func fetchAllIDs() throws -> [UUID] {
            return queue.sync {
                // Use snapshot to avoid concurrent modification issues
                let indexMapSnapshot = indexMap
                return Array(indexMapSnapshot.keys)
            }
        }
        
        // MARK: - Pagination Support
        
        /// Fetch a page of records with offset and limit
        /// - Parameters:
        ///   - offset: Number of records to skip
        ///   - limit: Maximum number of records to return
        /// - Returns: Array of records for the requested page
        public func fetchPage(offset: Int, limit: Int) throws -> [BlazeDataRecord] {
            try following { try $0.fetchPageHere(offset: offset, limit: limit) }
        }

        private func fetchPageHere(offset: Int, limit: Int) throws -> [BlazeDataRecord] {
            return try queue.sync {
                // Use snapshot to avoid concurrent modification issues
                let indexMapSnapshot = indexMap
                let allIDs = Array(indexMapSnapshot.keys)
                let sortedIDs = allIDs.sorted(by: { $0.uuidString < $1.uuidString })  // Deterministic ordering
                
                // Validate offset: must be non-negative and within bounds
                guard offset >= 0 else {
                    return []  // Negative offset is invalid
                }
                
                guard offset < sortedIDs.count else {
                    return []  // Offset beyond data
                }
                
                // Validate limit: must be positive
                guard limit > 0 else {
                    return []  // Invalid limit
                }
                
                let endIndex = min(offset + limit, sortedIDs.count)
                // Double-check that endIndex is valid (should always be true after above checks)
                guard endIndex > offset && endIndex <= sortedIDs.count else {
                    return []
                }
                
                let pageIDs = Array(sortedIDs[offset..<endIndex])
                
                return try pageIDs.compactMap { id in
                    try _fetchNoSync(id: id)
                }
            }
        }
        
        /// Fetch records by a batch of IDs (efficient for pagination with known IDs)
        /// - Parameter ids: Array of UUIDs to fetch
        /// - Returns: Dictionary mapping UUID to record (nil for missing records)
        public func fetchBatch(ids: [UUID]) throws -> [UUID: BlazeDataRecord] {
            let records = try following { here in
                try here.reading {
                    try here.requireOpen()
                    return try RecordReadReport(reading: Set(ids).filter { here.indexMap[$0] != nil }, with: here._fetchNoSync).readableRecords()
                }
            }
            return records.reduce(into: [:]) { results, record in
                if let id = record.storage["id"]?.uuidValue { results[id] = record }
            }
        }
        
        /// The name of every index and how many keys it has. Queries use this instead of `secondaryIndexes`.
        internal var indexKeyCounts: [String: Int] {
            reading { secondaryIndexes.mapValues(\.count) }
        }

        /// Get total count of records without loading them all
        /// - Returns: Total number of records in the collection
        public func count() -> Int {
            // With MVCC too: indexMap is updated on every insert and delete.
            queue.sync { indexMap.count }
        }
        
        // MARK: - JOIN Operations
        
        /// Join this collection with another collection
        /// - Parameters:
        ///   - other: The collection to join with
        ///   - foreignKey: Field name in this collection that references the other collection
        ///   - primaryKey: Field name in the other collection to match against (typically "id")
        ///   - type: Type of join (inner, left, right, full)
        /// - Returns: Array of joined records
        /// - Note: Uses batch fetching for optimal performance (O(N+M) not O(N*M)). The two sides are read one after the
        ///   other, so a write that comes in between can show in one of them only.
        public func join(
            with other: DynamicCollection,
            on foreignKey: String,
            equals primaryKey: String = "id",
            type: JoinType = .inner
        ) throws -> [JoinedRecord] {
            BlazeLogger.debug("Performing \(type) join on \(foreignKey) = \(primaryKey)")
            
            // Step 1: Fetch all records from left (this) collection. This leaves its queue before the other one is read:
            // two joins in opposite directions could otherwise wait for each other while something writes to both.
            let leftRecords = try reading { try _fetchAllNoSync() }
            
            // Step 2: Determine what to fetch from right collection
            let rightRecords: [UUID: BlazeDataRecord]
            
            if type == .right || type == .full {
                // For RIGHT/FULL joins, fetch ALL right records
                let allRightRecords = try other.reading { try other._fetchAllNoSync() }
                
                // Build dictionary, handling potential duplicates
                var tempDict: [UUID: BlazeDataRecord] = [:]
                for record in allRightRecords {
                    guard let id = record.storage["id"]?.uuidValue else { continue }
                    // If duplicate, keep the first one (or use uniquingKeysWith to keep last)
                    if tempDict[id] == nil {
                        tempDict[id] = record
                    } else {
                        BlazeLogger.warn("Duplicate ID \(id) found in right collection during join - using first occurrence")
                    }
                }
                rightRecords = tempDict
                BlazeLogger.debug("Fetched ALL \(rightRecords.count) right records for \(type) join")
            } else {
                // For INNER/LEFT joins, only fetch right records with matching foreign keys
                let foreignKeyValues = Set(leftRecords.compactMap { record -> UUID? in
                    guard let field = record.storage[foreignKey] else { return nil }
                    
                    // Support both UUID and String representations
                    switch field {
                    case .uuid(let uuid):
                        return uuid
                    case .string(let str):
                        return UUID(uuidString: str)
                    default:
                        return nil
                    }
                })
                
                BlazeLogger.debug("Collected \(foreignKeyValues.count) unique foreign key values for batch fetch")
                
                // Batch fetch from right collection
                rightRecords = try other.fetchBatch(ids: Array(foreignKeyValues))
            }
            
            // Step 4: Build joined results based on join type
            var results: [JoinedRecord] = []
            var matchedRightIDs = Set<UUID>()
            
            for leftRecord in leftRecords {
                guard let field = leftRecord.storage[foreignKey] else {
                    // No foreign key in left record
                    if type == .left || type == .full {
                        results.append(JoinedRecord(left: leftRecord, right: nil))
                    }
                    continue
                }
                
                // Extract foreign key value
                let foreignKeyValue: UUID?
                switch field {
                case .uuid(let uuid):
                    foreignKeyValue = uuid
                case .string(let str):
                    foreignKeyValue = UUID(uuidString: str)
                default:
                    foreignKeyValue = nil
                }
                
                guard let fkValue = foreignKeyValue else {
                    if type == .left || type == .full {
                        results.append(JoinedRecord(left: leftRecord, right: nil))
                    }
                    continue
                }
                
                // Look up right record
                if let rightRecord = rightRecords[fkValue] {
                    // Match found!
                    results.append(JoinedRecord(left: leftRecord, right: rightRecord))
                    matchedRightIDs.insert(fkValue)
                } else {
                    // No match
                    if type == .left || type == .full {
                        results.append(JoinedRecord(left: leftRecord, right: nil))
                    }
                }
            }
            
            // Step 5: For right/full joins, add unmatched right records
            if type == .right || type == .full {
                BlazeLogger.debug("Adding unmatched right records. Total right: \(rightRecords.count), Matched: \(matchedRightIDs.count)")
                for (rightID, rightRecord) in rightRecords {
                    if !matchedRightIDs.contains(rightID) {
                        // Create empty left record for unmatched right
                        let emptyLeft = BlazeDataRecord([:])
                        results.append(JoinedRecord(left: emptyLeft, right: rightRecord))
                        BlazeLogger.debug("Added unmatched right record: \(rightID)")
                    }
                }
            }
            
            BlazeLogger.info("Join complete: \(results.count) results from \(leftRecords.count) left × \(rightRecords.count) right")
            
            return results
        }
        
        /// Internal helper: Fetch all records without synchronization (already in queue.sync)
        internal func _fetchAllNoSync() throws -> [BlazeDataRecord] {
            try _readAllNoSync().readableRecords()
        }
        
        // MARK: - Query Builder
        
        /// Create a query builder for this collection
        /// - Returns: QueryBuilder instance for chainable query construction
        ///
        /// Example:
        /// ```swift
        /// let results = try collection.query()
        ///     .where("status", equals: .string("open"))
        ///     .where("priority", greaterThan: .int(2))
        ///     .orderBy("created_at", descending: true)
        ///     .limit(10)
        ///     .execute()
        /// ```
        public func query() -> QueryBuilder {
            return QueryBuilder(collection: self)
        }
    }
    
    private extension Sequence where Element: Hashable {
        var unique: [Element] {
            Array(Set(self))
        }
    }
    
    // MARK: - StorageLayout Index Conversion helpers
    extension StorageLayout {
        func toRuntimeIndexes() -> [String: [CompoundIndexKey: Set<UUID>]] {
            return secondaryIndexes.mapValues { innerDict in
                Dictionary(uniqueKeysWithValues: innerDict.map { key, value in
                    (key, Set(value))
                })
            }
        }
    }
    
