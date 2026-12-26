//
//  BlazeDBClient+MVCC.swift
//  BlazeDB
//
//  Public API for MVCC features and configuration
//
//  Created: 2025-11-13
//

import Foundation

extension BlazeDBClient {
    
    // MARK: - MVCC Control
    
    /// Enable MVCC for concurrent access (EXPERIMENTAL)
    ///
    /// When enabled, BlazeDB uses Multi-Version Concurrency Control for:
    /// - Snapshot isolation (consistent views while a writer commits)
    /// - Optimistic locking (conflict detection)
    /// - Several readers next to one writer (see concurrent benchmark #12). A read waits for the write that is
    ///   running at that moment, so it never shows half of a batch.
    ///
    /// **Performance:** MVCC is not a single-threaded throughput boost. The honest harness
    /// (`BlazeDBBenchmarks` #12: N concurrent readers + 1 writer) is the workload that
    /// validates MVCC vs legacy serial mode. Single-threaded sequential reads are typically
    /// **faster with MVCC off** (production default).
    ///
    /// Run: `BLAZEDB_BENCH_ONLY=concurrent ./Scripts/run_concurrent_mvcc_comparison.sh --release`
    ///
    /// - Parameter enabled: true to enable MVCC, false for legacy mode (default)
    public func setMVCCEnabled(_ enabled: Bool) {
        // Not while a write runs. It decides how it stores a record before it gets on the queue, and a record stored
        // the old way after the switch is one that no read finds while MVCC is on.
        writeLock.lock()
        defer { writeLock.unlock() }
        // Reading with MVCC would show the state that the next open replaces.
        guard !transactionRecoveryRequired else { return }
        let collection = self.collection
        collection.queue.sync(flags: .barrier) {
            let previous = collection.mvccEnabled
            collection.mvccEnabled = enabled

            if enabled, previous == false {
                // Enabling MVCC on an existing database: rebuild version state from authoritative indexMap.
                // This ensures records persisted before MVCC was enabled remain visible under MVCC.
                BlazeLogger.info("🚀 MVCC ENABLED: Concurrent access active — rebuilding MVCC state from indexMap")
                collection.versionManager.reset()
                collection.rebuildMVCCFromIndexMapIfNeeded()
            } else if !enabled, previous == true {
                BlazeLogger.info("⚠️  MVCC DISABLED: Using legacy serial mode")
            }
        }
    }
    
    /// Check if MVCC is currently enabled
    public func isMVCCEnabled() -> Bool {
        let collection = self.collection
        return collection.queue.sync {
            collection.mvccEnabled
        }
    }
    
    // MARK: - GC Configuration
    
    /// Configure automatic garbage collection
    ///
    /// - Parameter config: MVCC GC configuration
    public func configureGC(_ config: MVCCGCConfiguration) {
        let collection = self.collection
        collection.queue.sync(flags: .barrier) {
            collection.gcManager.updateConfig(config)
        }
    }
    
    /// Manually trigger garbage collection
    ///
    /// - Returns: Number of versions removed
    @discardableResult
    public func runGarbageCollection() -> Int {
        let collection = self.collection
        return collection.queue.sync(flags: .barrier) {
            let removed = collection.gcManager.forceGC()
            BlazeLogger.info("🗑️ Manual GC: Removed \(removed) old versions")
            return removed
        }
    }
    
    // MARK: - Statistics
    
    /// Get MVCC version statistics
    public func getMVCCStats() -> VersionStats {
        let collection = self.collection
        return collection.queue.sync {
            collection.versionManager.getStats()
        }
    }
    
    /// Get garbage collection statistics
    public func getGCStats() -> MVCCGCStats {
        let collection = self.collection
        return collection.queue.sync {
            collection.gcManager.getStats()
        }
    }
    
    /// Returns a formatted MVCC status string for diagnostics
    public func mvccStatusDescription() -> String {
        let mvccEnabled = isMVCCEnabled()
        let versionStats = getMVCCStats()
        let gcStats = getGCStats()

        return """
        MVCC Status
        ───────────────────────────────────────
        MVCC Enabled: \(mvccEnabled ? "YES" : "NO")

        \(versionStats.description)

        \(gcStats.description)
        ───────────────────────────────────────
        """
    }

    /// Print comprehensive MVCC status
    @available(*, deprecated, message: "Use mvccStatusDescription() instead — printMVCCStatus() writes directly to stdout")
    public func printMVCCStatus() {
        print(mvccStatusDescription())
    }
}

