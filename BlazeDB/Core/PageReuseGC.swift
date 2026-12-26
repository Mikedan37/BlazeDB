//
//  PageReuseGC.swift
//  BlazeDB
//
//  OPTIMIZED page reuse garbage collection (PRIMARY GC mechanism)
//  Prevents disk space waste with ZERO performance overhead
//  Based on design from GARBAGE_COLLECTION_NEEDED.md
//  Created by Michael Danylchuk on 11/12/25.
//

import Foundation

// MARK: - DynamicCollection Page Reuse Extension

extension DynamicCollection {
    private func loadPageReuseLayout() throws -> StorageLayout {
        mutationLayoutFromMemory()
    }

    #if DEBUG
    private static let allocatePageFaultLock = NSLock()
    /// One-shot fault: after skipping `skips` normal allocations, return `page` once.
    nonisolated(unsafe) private static var forceAllocateAfterSkips: Int? = nil
    nonisolated(unsafe) private static var forceAllocatePage: Int? = nil

    /// Test-only: force `allocatePage` to return `page` after `skips` normal allocations.
    /// Used to prove committed-page conflicts fail closed instead of deleting indexMap entries.
    internal static func _forceAllocatedPageAfterSkippingForTests(skips: Int, page: Int) {
        allocatePageFaultLock.lock()
        forceAllocateAfterSkips = skips
        forceAllocatePage = page
        allocatePageFaultLock.unlock()
    }

    internal static func _clearForcedAllocatedPageForTests() {
        allocatePageFaultLock.lock()
        forceAllocateAfterSkips = nil
        forceAllocatePage = nil
        allocatePageFaultLock.unlock()
    }
    #endif
    
    // MARK: - Page Allocation with Reuse
    
    /// Allocate a page index (reuses deleted pages first for efficiency)
    ///
    /// **Performance:**
    /// - Reuse: O(1) - pop from array
    /// - New allocation: O(1) - increment counter
    /// - Zero overhead!
    ///
    /// **Benefits:**
    /// - Prevents file growth
    /// - Automatic (no maintenance)
    /// - Handles 95% of cases
    internal func allocatePage(layout: inout StorageLayout) -> Int {
        #if DEBUG
        Self.allocatePageFaultLock.lock()
        if let skips = Self.forceAllocateAfterSkips, let forced = Self.forceAllocatePage {
            if skips > 0 {
                Self.forceAllocateAfterSkips = skips - 1
                Self.allocatePageFaultLock.unlock()
            } else {
                Self.forceAllocateAfterSkips = nil
                Self.forceAllocatePage = nil
                Self.allocatePageFaultLock.unlock()
                BlazeLogger.error("🧪 [TEST] Forced allocatePage → \(forced)")
                return forced
            }
        } else {
            Self.allocatePageFaultLock.unlock()
        }
        #endif

        if mvccEnabled, let reusablePage = versionManager.pageGC.getFreePage() {
            BlazeLogger.trace("♻️  Reusing MVCC free page \(reusablePage)")
            return reusablePage
        }

        // Try to reuse deleted page first (FIFO for better locality)
        while let reusablePage = layout.deletedPages.first {
            let isFree = isReallyFree(reusablePage)
            layout.deletedPages.removeFirst()
            if isFree == nil { layout.deletedPages.append(reusablePage) }
            cachedDeletedPages = layout.deletedPages
            guard let isFree else { break }
            guard isFree else { continue }
            BlazeLogger.trace("♻️  Reusing deleted page \(reusablePage)")
            return reusablePage
        }
        
        // No deleted pages available - allocate new
        let newPage = layout.nextPageIndex
        layout.nextPageIndex += 1
        BlazeLogger.trace("📄 Allocated new page \(newPage)")
        return newPage
    }
    
    /// A page is emptied before it gets on the free list. In the list of 2.8.2, pages can still belong to a large record
    /// that was stored with MVCC on. The catalog names only the first page of it, so only the content tells.
    /// `nil` when the page cannot be read right now. It stays on the list then.
    internal func isReallyFree(_ page: Int) -> Bool? {
        do {
            if try store.isEmptyPage(page) { return true }
            BlazeLogger.warn("Page \(page) is listed as free but is not empty. It is left alone.")
            return false
        } catch {
            BlazeLogger.warn("Page \(page) is listed as free but cannot be read, so it is not used now: \(error.localizedDescription)")
            return nil
        }
    }

    /// Track deleted page for reuse
    ///
    /// **Performance:** O(1) - append to array
    internal func markPageForReuse(pageIndex: Int, layout: inout StorageLayout) {
        // Add to end of array (FIFO reuse)
        layout.deletedPages.append(pageIndex)
        cachedDeletedPages = layout.deletedPages
        BlazeLogger.trace("🗑️  Marked page \(pageIndex) for reuse")
    }
    
    /// Get garbage collection statistics
    public func getGCStats() throws -> GCStats {
        return try queue.sync {
            let layout = try loadPageReuseLayout()
            
            let totalPages = layout.nextPageIndex
            let usedPages = layout.indexMap.count
            let deletedPages = layout.deletedPages.count
            let actuallyWasted = totalPages - usedPages - deletedPages
            
            return GCStats(
                totalPages: totalPages,
                usedPages: usedPages,
                reuseablePages: deletedPages,
                wastedPages: actuallyWasted,
                reuseEfficiency: deletedPages > 0 ? 100.0 : (actuallyWasted == 0 ? 100.0 : 0.0)
            )
        }
    }
}

// MARK: - GC Statistics

public struct GCStats {
    public let totalPages: Int
    public let usedPages: Int
    public let reuseablePages: Int
    public let wastedPages: Int
    public let reuseEfficiency: Double  // % of deleted pages tracked for reuse
    
    public var description: String {
        """
        Garbage Collection Stats:
          Total pages: \(totalPages)
          Used pages: \(usedPages)
          Reuseable (deleted): \(reuseablePages)
          Actually wasted: \(wastedPages)
          Reuse efficiency: \(String(format: "%.1f", reuseEfficiency))%
          
        \(wastedPages == 0 ? "✅ No wasted space!" : "⚠️  Consider running vacuum()")
        """
    }
}

// MARK: - Page allocation errors

extension BlazeDBError {
    /// Allocator returned a page still referenced by a committed `indexMap` entry.
    /// Callers must abort rather than deleting the existing record to "make room."
    public static func pageAllocationConflict(page: Int) -> BlazeDBError {
        .corruptedData(
            location: "page \(page)",
            reason: "allocatePage returned a page already referenced by a committed indexMap entry; refusing to delete the existing record"
        )
    }
}

// MARK: - StorageLayout Helper Methods

extension StorageLayout {
    
    /// Convert runtime indexes to storage format
    static func fromRuntimeIndexes(_ runtime: [String: [CompoundIndexKey: Set<UUID>]]) -> [String: [CompoundIndexKey: [UUID]]] {
        return runtime.mapValues { inner in
            inner.mapValues { Array($0) }
        }
    }
}


