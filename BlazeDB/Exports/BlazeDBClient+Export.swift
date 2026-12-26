//
//  BlazeDBClient+Export.swift
//  BlazeDB
//
//  Database export API
//  Deterministic, verifiable, complete
//

import Foundation

extension BlazeDBClient {
    
    /// Export database to dump file
    ///
    /// Creates a deterministic, verifiable dump of the entire database.
    /// The dump includes schema version, metadata, and all records.
    /// `Data` fields are written with an explicit type tag so import restores the bytes;
    /// a bare JSON string would come back as text and `dataValue` would be nil.
    ///
    /// - Parameter url: File URL to write dump to
    /// - Throws: Error if export fails
    ///
    /// ## Example
    /// ```swift
    /// let dumpURL = FileManager.default.temporaryDirectory.appendingPathComponent("backup.blazedump")
    /// try db.export(to: dumpURL)
    /// ```
    public func export(to url: URL) throws {
        try refuseOwnFile(url)

        // Get schema version (or default to 0.0 for legacy)
        let schemaVersion = try getSchemaVersion() ?? SchemaVersion(major: 0, minor: 0)
        
        // Get all records in canonical order (sorted by ID)
        let allRecords = try recordsForExport()
        let sortedRecords = allRecords.sorted { record1, record2 in
            let id1 = record1.storage["id"]?.uuidValue?.uuidString ?? ""
            let id2 = record2.storage["id"]?.uuidValue?.uuidString ?? ""
            return id1 < id2
        }
        
        // Create header
        let header = DumpHeader(
            formatVersion: .v1,
            schemaVersion: schemaVersion,
            databaseId: UUID(),  // Generate new ID for export
            exportedAt: Date(),
            databaseName: name,
            toolVersion: "BlazeDB-1.0"
        )
        
        // Encode dump (manifest computed during encoding)
        let data = try DatabaseDump.encode(header: header, records: sortedRecords)
        // A failed write must not destroy an earlier dump. Atomic writing would replace a link, not its target.
        try data.write(to: url.resolvingSymlinksInPath(), options: .atomic)
    }
    
    /// Every record that `fetchAll()` returns. Throws when one cannot be read: an export that silently lacks a
    /// record would pass every later check.
    internal func recordsForExport() throws -> [BlazeDataRecord] {
        let report = try readAll()
        let collection = self.collection
        return try report.requireComplete(exceptLeftovers: { id in
            collection.queue.sync { collection.isLeftoverOfDelete(id) }
        })
    }

    /// Export database to dump file (async)
    ///
    /// - Parameter url: File URL to write dump to
    /// - Throws: Error if export fails
    public func export(to url: URL) async throws {
        // Call the synchronous version - it's already thread-safe
        // Use a type-erased closure to force resolution to the sync version
        let syncExport: (BlazeDBClient, URL) throws -> Void = { db, url in
            try db.export(to: url)
        }
        try syncExport(self, url)
    }
}
