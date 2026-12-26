//
//  DynamicCollection+Search.swift
//  BlazeDB
//
//  Full-text search integration for DynamicCollection.
//  Provides 50-1000x faster search via inverted indexing.
//
//  Created by Michael Danylchuk on 7/1/25.
//

#if !BLAZEDB_LINUX_CORE

import Foundation

// MARK: - Search Index Management

extension DynamicCollection {
    
    /// Enable full-text search indexing on specified fields
    ///
    /// Once enabled, search operations on these fields will be 50-1000x faster.
    /// The index is automatically maintained on insert/update/delete.
    ///
    /// Memory overhead: ~0.5-1% of database size
    ///
    /// Example:
    /// ```swift
    /// try db.collection.enableSearch(on: ["title", "description", "content"])
    ///
    /// // Searches now use inverted index (ultra-fast!)
    /// let result = try await db.query()
    ///     .search("login bug", in: ["title"])
    ///     .execute()
    /// ```
    ///
    /// - Parameter fields: Fields to index for full-text search
    /// - Throws: If indexing fails
    public func enableSearch(on fields: [String]) throws {
        try queue.sync(flags: .barrier) {
            BlazeLogger.info("Enabling search index on fields: \(fields)")
            let startTime = Date()
            
            let searchIndex = cachedSearchIndex ?? InvertedIndex()
            
            // Build index from all existing records
            let allRecords = try _fetchAllNoSync()
            searchIndex.indexRecords(allRecords, fields: fields)
            
            cachedSearchIndex = searchIndex
            cachedSearchIndexedFields = fields
            try saveLayout()
            
            let duration = Date().timeIntervalSince(startTime)
            let stats = searchIndex.getStats()
            BlazeLogger.info("""
                Search index enabled in \(String(format: "%.2f", duration))s
                \(stats.description)
                """)
        }
    }
    
    /// Disable search indexing (frees memory)
    public func disableSearch() throws {
        try queue.sync(flags: .barrier) {
            BlazeLogger.info("Disabling search index")
            
            cachedSearchIndex = nil
            cachedSearchIndexedFields = []
            try saveLayout()
            
            BlazeLogger.info("Search index disabled, memory freed")
        }
    }
    
    /// Check if search is enabled
    public func isSearchEnabled() throws -> Bool {
        return try queue.sync {
            return cachedSearchIndex != nil
        }
    }
    
    /// Get search index statistics
    public func getSearchStats() throws -> IndexStats? {
        return try queue.sync {
            return cachedSearchIndex?.getStats()
        }
    }
    
    /// Rebuild search index (useful after bulk updates)
    public func rebuildSearchIndex() throws {
        try queue.sync(flags: .barrier) {
            BlazeLogger.info("Rebuilding search index")
            let startTime = Date()
            
            guard !cachedSearchIndexedFields.isEmpty else {
                BlazeLogger.warn("No indexed fields configured, skipping rebuild")
                return
            }
            
            // Clear and rebuild
            let newIndex = InvertedIndex()
            let allRecords = try _fetchAllNoSync()
            newIndex.indexRecords(allRecords, fields: cachedSearchIndexedFields)
            
            cachedSearchIndex = newIndex
            try saveLayout()
            
            let duration = Date().timeIntervalSince(startTime)
            BlazeLogger.info("Search index rebuilt in \(String(format: "%.2f", duration))s")
        }
    }
    
    // MARK: - Internal Search Operations
    
    /// Internal: Update search index after insert (optimized - in-memory only)
    ///
    /// The search index is updated in-memory and will be persisted
    /// when the main metadata is flushed (batched writes for performance).
    internal func updateSearchIndexOnInsert(_ record: BlazeDataRecord) throws {
        // Use cached search index instead of loading from disk!
        guard let index = cachedSearchIndex, !cachedSearchIndexedFields.isEmpty else {
            return // Search not enabled
        }
        
        // Update index in-memory (no disk I/O!)
        index.indexRecord(record, fields: cachedSearchIndexedFields)
        // The cached index will be saved when saveLayout() is called
    }
    
    /// Internal: Update search index after update (optimized)
    internal func updateSearchIndexOnUpdate(_ record: BlazeDataRecord) throws {
        // Use cached search index
        guard let index = cachedSearchIndex, !cachedSearchIndexedFields.isEmpty else {
            return // Search not enabled
        }
        
        // Update index in-memory (no disk I/O!)
        index.updateRecord(record, fields: cachedSearchIndexedFields)
        // The cached index will be saved when saveLayout() is called
    }
    
    /// Internal: Update search index after delete (optimized)
    internal func updateSearchIndexOnDelete(_ id: UUID) throws {
        // Use cached search index
        guard let index = cachedSearchIndex else {
            return // Search not enabled
        }
        
        // Remove from index in-memory (no disk I/O!)
        index.removeRecord(id)
        // The cached index will be saved when saveLayout() is called
    }
    
    // MARK: - Optimized Search Execution
    
    /// Perform optimized full-text search using inverted index
    ///
    /// Automatically uses inverted index if available (50-1000x faster!),
    /// falls back to full scan if index not enabled.
    ///
    /// - Parameters:
    ///   - query: Search query string
    ///   - fields: Fields to search in
    ///   - config: Optional search tuning; uses defaults when nil
    /// - Returns: Array of FullTextSearchResult with relevance scores
    /// - Throws: If search fails
    public func searchOptimized(query: String, in fields: [String], config: SearchConfig? = nil) throws -> [FullTextSearchResult] {
        try following { try $0.searchHere(query: query, in: fields, config: config) }
    }

    private func searchHere(query: String, in fields: [String], config: SearchConfig?) throws -> [FullTextSearchResult] {
        return try queue.sync {
            try requireOpen()
            var effectiveFields = fields
            if effectiveFields.isEmpty {
                effectiveFields = cachedSearchIndexedFields
            }
            let searchConfig = config ?? SearchConfig(fields: effectiveFields)
            
            // Check if index is available AND case-insensitive mode
            // InvertedIndex always lowercases, so we can't use it for case-sensitive search
            guard let index = cachedSearchIndex, !searchConfig.caseSensitive else {
                // Fallback to non-indexed search
                if cachedSearchIndex == nil {
                    BlazeLogger.warn("Search index not enabled for this collection, using full scan (slower)")
                    BlazeLogger.info("Tip: Enable index with enableSearch(on: fields) for 50-1000x speedup")
                } else {
                    BlazeLogger.debug("Using full scan for case-sensitive search")
                }
                
                let allRecords = try _fetchAllNoSync()
                if effectiveFields.isEmpty {
                    let discoveredFields = Set(allRecords.flatMap { record in
                        record.storage.compactMap { key, value in
                            value.stringValue == nil ? nil : key
                        }
                    })
                    effectiveFields = Array(discoveredFields)
                }
                let effectiveConfig = SearchConfig(
                    minWordLength: searchConfig.minWordLength,
                    caseSensitive: searchConfig.caseSensitive,
                    language: searchConfig.language,
                    fields: effectiveFields
                )
                return FullTextSearchEngine.search(
                    records: allRecords,
                    query: query,
                    config: effectiveConfig
                )
            }
            
            let startTime = Date()
            BlazeLogger.debug("Using inverted index for search: '\(query)'")
            
            // Use inverted index (fast!)
            let scoredIDs = index.search(query: query, in: effectiveFields)
            
            // Fetch only matching records
            var results: [FullTextSearchResult] = []
            let scores = Dictionary(scoredIDs.map { ($0.0, $0.1) }, uniquingKeysWith: { first, _ in first })
            let listed = scoredIDs.map { $0.0 }.filter { indexMap[$0] != nil }
            for record in try RecordReadReport(reading: listed, with: _fetchNoSync).readableRecords() {
                if let id = record.storage["id"]?.uuidValue, let score = scores[id] {
                    // Extract actual matches for display
                    var matches: [String: [String]] = [:]
                    for field in effectiveFields {
                        if let text = record.storage[field]?.stringValue,
                           text.localizedCaseInsensitiveContains(query) {
                            matches[field] = [query]
                        }
                    }
                    
                    results.append(FullTextSearchResult(
                        record: record,
                        score: score,
                        matches: matches
                    ))
                }
            }
            
            let duration = Date().timeIntervalSince(startTime)
            BlazeLogger.info("Indexed search: \(results.count) results in \(String(format: "%.2f", duration * 1000))ms")
            
            return results
        }
    }
    
    // MARK: - Smart Auto-Indexing
    
    /// Enable smart auto-indexing
    ///
    /// Automatically enables search indexing when record count exceeds threshold.
    /// Perfect for databases that start small but grow over time.
    ///
    /// Example:
    /// ```swift
    /// try db.collection.enableSmartSearch(
    ///     threshold: 5000,
    ///     fields: ["title", "description"]
    /// )
    /// ```
    ///
    /// - Parameters:
    ///   - threshold: Record count threshold to trigger auto-indexing
    ///   - fields: Fields to index
    public func enableSmartSearch(threshold: Int, fields: [String]) throws {
        BlazeLogger.info("Smart search enabled: will auto-index when count > \(threshold)")
        
        let recordCount = queue.sync {
            return indexMap.count
        }
        
        if recordCount >= threshold {
            BlazeLogger.info("Record count (\(recordCount)) >= threshold (\(threshold)), enabling search now")
            try enableSearch(on: fields)
        } else {
            BlazeLogger.info("Record count (\(recordCount)) < threshold (\(threshold)), will enable later")
            // Store threshold in metadata for future checks
            var meta = try fetchMeta()
            meta["_searchAutoThreshold"] = .int(threshold)
            meta["_searchAutoFields"] = .array(fields.map { .string($0) })
            try updateMeta(meta)
        }
    }
    
    /// Internal: Check if auto-indexing threshold has been reached
    internal func checkAutoIndexThreshold() throws {
        let meta = try fetchMeta()
        
        // Check if auto-indexing is configured
        guard let thresholdField = meta["_searchAutoThreshold"],
              case .int(let threshold) = thresholdField,
              let fieldsField = meta["_searchAutoFields"],
              case .array(let fieldValues) = fieldsField else {
            return // Auto-indexing not configured
        }
        
        // Already indexed?
        let (isIndexed, recordCount) = reading { (cachedSearchIndex != nil, indexMap.count) }
        if isIndexed {
            return
        }
        
        // Check if threshold reached
        if recordCount >= threshold {
            let fields = fieldValues.compactMap { field -> String? in
                if case .string(let str) = field { return str }
                return nil
            }
            
            BlazeLogger.info("Auto-index threshold reached (\(recordCount) >= \(threshold)), enabling search index")
            try enableSearch(on: fields)
        }
    }
}

// MARK: - Private Helpers

// NOTE: _fetchAllNoSync() and _fetchNoSync() are now in DynamicCollection.swift (main file)
// to avoid duplication across multiple extensions

#endif // !BLAZEDB_LINUX_CORE
