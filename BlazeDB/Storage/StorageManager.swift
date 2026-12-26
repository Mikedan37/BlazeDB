//  StorageManager.swift
//  BlazeDB
//  Created by Michael Danylchuk on 6/21/25.
import Foundation

public final class StorageManager {
    private let collection: DynamicCollection
    private let fileURL: URL

    public init(collection: DynamicCollection, fileURL: URL) {
        self.collection = collection
        self.fileURL = fileURL
    }

    /// Removes entries of the catalog that a delete left behind when the process was killed: records whose pages are
    /// all empty. Every other record stays, also one that cannot be read.
    public func performCleanup() throws {
        // Only what a delete left behind. A record that cannot be read may still be recovered.
        let unreadable = try collection.readAll().unreadable.map(\.id)
        let garbage = collection.queue.sync { unreadable.filter(collection.isLeftoverOfDelete) }

        for id in garbage {
            try collection.delete(id: id)
            BlazeLogger.debug("Removed what was left of deleted record \(id)")
        }

        BlazeLogger.info("Cleanup complete. Removed \(garbage.count) leftovers of deleted records.")
    }

    /// Returns disk usage of the database file in bytes.
    public func databaseDiskUsage() -> UInt64 {
        (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? UInt64) ?? 0
    }

    /// Logs current layout metadata.
    public func logLayoutStatus() {
        do {
            let count = try collection.fetchAll().count
            BlazeLogger.debug("Record count: \(count)")
            BlazeLogger.info("Disk size: \(databaseDiskUsage()) bytes")
        } catch {
            BlazeLogger.warn("Failed to fetch layout: \(error)")
        }
    }

    /// Returns dashboard metrics for the current store layout.
    public func generateDashboardStats() -> StorageDashboardStats {
        let pageSize = 4096
        return StorageDashboardStats(
            totalPages: collection.pageCount,
            orphanedPages: collection.orphanedPageCount,
            estimatedDBSizeKB: (collection.pageCount * pageSize) / 1024,
            recordCount: collection.recordCount,
            maxRecordSizeBytes: collection.largestRecordSize,
            lastCleanup: nil, // Update when cleanup date tracking is added
            pageWarnings: collection.pageWarningCount
        )
    }

    /// Warn if any record is close to exceeding page size.
    public func checkForLargeRecords(threshold: Int = 3900) {
        do {
            let records = try collection.fetchAll()
            for record in records {
                let encoded = try BlazeEncoder.encode(record)
                if encoded.count > threshold {
                    if case let .string(idStr) = record.storage["id"], let id = UUID(uuidString: idStr) {
                        BlazeLogger.warn("Large record (\(encoded.count) bytes): \(id)")
                    } else {
                        BlazeLogger.warn("Large record (\(encoded.count) bytes): Unknown ID")
                    }
                }
            }
        } catch {
            BlazeLogger.error("Failed to check record sizes: \(error)")
        }
    }
}
