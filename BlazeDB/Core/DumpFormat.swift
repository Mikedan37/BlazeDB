//
//  DumpFormat.swift
//  BlazeDB
//
//  Deterministic dump format for database export/import
//  Self-describing, verifiable, complete
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Dump format version
public enum DumpFormatVersion: Int, Codable {
    case v1 = 1
}

/// Dump header metadata
public struct DumpHeader: Codable {
    /// Format version
    public let formatVersion: DumpFormatVersion
    
    /// Database schema version at export time
    public let schemaVersion: SchemaVersion
    
    /// Database identifier (UUID)
    public let databaseId: UUID
    
    /// Export timestamp
    public let exportedAt: Date
    
    /// Database name
    public let databaseName: String
    
    /// Export tool version (optional)
    public let toolVersion: String?
    
    public init(
        formatVersion: DumpFormatVersion = .v1,
        schemaVersion: SchemaVersion,
        databaseId: UUID,
        exportedAt: Date = Date(),
        databaseName: String,
        toolVersion: String? = nil
    ) {
        self.formatVersion = formatVersion
        self.schemaVersion = schemaVersion
        self.databaseId = databaseId
        self.exportedAt = exportedAt
        self.databaseName = databaseName
        self.toolVersion = toolVersion
    }
}

/// Dump manifest (footer)
/// Contains hashes for verification
public struct DumpManifest: Codable {
    /// SHA256 hash of header JSON
    public let headerHash: String
    
    /// SHA256 hash of payload data
    public let payloadHash: String
    
    /// Record count
    public let recordCount: Int
    
    /// Total size of payload (bytes)
    public let payloadSize: Int
    
    /// Combined hash (hash of headerHash + payloadHash)
    public let combinedHash: String
    
    public init(
        headerHash: String,
        payloadHash: String,
        recordCount: Int,
        payloadSize: Int
    ) {
        self.headerHash = headerHash
        self.payloadHash = payloadHash
        self.recordCount = recordCount
        self.payloadSize = payloadSize
        
        // Combined hash for tamper detection
        let combined = (headerHash + payloadHash).data(using: .utf8)!
        self.combinedHash = combined.sha256()
    }
}

/// Complete dump structure
public struct DatabaseDump: Codable {
    /// Header metadata
    public let header: DumpHeader
    
    /// Payload: records in canonical order
    public let records: [BlazeDataRecord]
    
    /// Footer manifest
    public let manifest: DumpManifest
    
    /// Encode to deterministic JSON
    /// - Returns: JSON data (deterministic encoding)
    public static func encode(header: DumpHeader, records: [BlazeDataRecord]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.userInfo[.blazeDump] = true
        // CRITICAL: Use sortedKeys to ensure deterministic dictionary ordering
        // Without this, dictionary keys can be in any order, causing hash mismatches
        encoder.outputFormatting = [.sortedKeys]
        
        // Sort records by ID for deterministic ordering
        let sortedRecords = records.sorted { r1, r2 in
            let id1 = r1.storage["id"]?.uuidValue ?? UUID()
            let id2 = r2.storage["id"]?.uuidValue ?? UUID()
            return id1.uuidString < id2.uuidString
        }
        
        // Encode header and records separately for hashing
        let headerData = try encoder.encode(header)
        let recordsData = try encoder.encode(sortedRecords)
        
        // Compute hashes
        let headerHash = headerData.sha256()
        let payloadHash = recordsData.sha256()
        
        // Create manifest
        let manifest = DumpManifest(
            headerHash: headerHash,
            payloadHash: payloadHash,
            recordCount: sortedRecords.count,
            payloadSize: recordsData.count
        )
        
        // Encode complete dump (use sorted records for consistency)
        let dump = DatabaseDump(header: header, records: sortedRecords, manifest: manifest)
        return try encoder.encode(dump)
    }
    
    /// Decode from JSON and verify integrity
    /// - Parameters:
    ///   - data: JSON data
    ///   - allowLegacyHashMismatch: Needed for dumps of 2.7.0 and older, whose hashes do not match their
    ///     own content. Changes to such a dump go unnoticed, so use it only for a file you trust.
    /// - Returns: Verified dump
    /// - Throws: Error if verification fails
    public static func decodeAndVerify(
        _ data: Data,
        allowLegacyHashMismatch: Bool = false
    ) throws -> DatabaseDump {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.userInfo[.blazeDump] = true
        
        let dump: DatabaseDump
        do {
            dump = try decoder.decode(DatabaseDump.self, from: data)
        } catch {
            if let version = try? decoder.decode(VersionOnly.self, from: data).header.formatVersion,
               DumpFormatVersion(rawValue: version) == nil {
                throw BlazeDBError.invalidInput(reason: "This dump has format version \(version), which this version of BlazeDB does not know. Restore it with the version that wrote it, or a newer one.")
            }
            throw error
        }

        // The hashes were taken from the bytes in the file. Encoding the values again can give other bytes,
        // for example 1e+16 and 10000000000000000, so that check alone would refuse intact dumps.
        if dump.manifest.matches(encodedDump: data, recordCount: dump.records.count) { return dump.withTypedRowsAsStored }
        
        do {
            // Verify integrity.
            try dump.verify()
        } catch let error as BlazeDBError {
            // Legacy compatibility path for historical exporters whose canonical
            // hash preimage differed from current verifier behavior.
            if allowLegacyHashMismatch, case .corruptedData = error {
                guard dump.manifest.recordCount == dump.records.count else {
                    throw error
                }
                return dump.withTypedRowsAsStored
            }
            throw error
        }
        
        return dump.withTypedRowsAsStored
    }

    /// Typed models store UUIDs and dates as text, which decoding cannot tell. With another type, queries for
    /// text would miss restored rows, and sorting would separate them from new ones. BlazeDB itself sets the
    /// three other fields, not as text.
    private var withTypedRowsAsStored: DatabaseDump {
        DatabaseDump(header: header, records: records.map { record in
            guard record.storage[BlazeRecordKind.storageKey] != nil else { return record }
            return BlazeDataRecord(Dictionary(uniqueKeysWithValues: record.storage.map { name, value in
                (name, ["id", "createdAt", "updatedAt"].contains(name) ? value : value.withUUIDsAndDatesAsText)
            }))
        }, manifest: manifest)
    }
    
    private struct VersionOnly: Decodable {
        struct Header: Decodable { let formatVersion: Int }
        let header: Header
    }

    /// Verify dump integrity
    /// - Throws: Error if tampering detected
    public func verify() throws {
        // Strict v1 canonical verification.
        if try verifyVariant(useSortedKeys: true, useSortedRecords: true) {
            return
        }

        // Backward-compatibility verification path for older exporters that may
        // have used different key ordering and/or payload ordering.
        let legacyVariants: [(useSortedKeys: Bool, useSortedRecords: Bool)] = [
            (false, true),
            (true, false),
            (false, false)
        ]
        for variant in legacyVariants {
            if try verifyVariant(
                useSortedKeys: variant.useSortedKeys,
                useSortedRecords: variant.useSortedRecords
            ) {
                return
            }
        }

        throw BlazeDBError.corruptedData(
            location: "dump header",
            reason: "Header hash mismatch - dump may be tampered"
        )
    }

    private func verifyVariant(useSortedKeys: Bool, useSortedRecords: Bool) throws -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if useSortedKeys {
            encoder.outputFormatting = [.sortedKeys]
        }

        let payloadRecords: [BlazeDataRecord]
        if useSortedRecords {
            payloadRecords = records.sorted { r1, r2 in
                let id1 = r1.storage["id"]?.uuidValue ?? UUID()
                let id2 = r2.storage["id"]?.uuidValue ?? UUID()
                return id1.uuidString < id2.uuidString
            }
        } else {
            payloadRecords = records
        }

        let headerData = try encoder.encode(header)
        let recordsData = try encoder.encode(payloadRecords)

        let expectedHeaderHash = headerData.sha256()
        let expectedPayloadHash = recordsData.sha256()
        let expectedCombined = (expectedHeaderHash + expectedPayloadHash).data(using: .utf8)!
        let expectedCombinedHash = expectedCombined.sha256()

        return manifest.headerHash == expectedHeaderHash
            && manifest.payloadHash == expectedPayloadHash
            && manifest.combinedHash == expectedCombinedHash
            && manifest.recordCount == payloadRecords.count
    }
}

extension DumpManifest {
    /// Whether `data` is a dump exactly as `encode` writes it: header, this manifest, records. Every byte is
    /// then either hashed or fixed. Quotes inside JSON text are escaped, so no value can hold a separator.
    func matches(encodedDump data: Data, recordCount count: Int) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let start = Data(#"{"header":"#.utf8)
        guard let encoded = try? encoder.encode(self), data.starts(with: start), data.last == UInt8(ascii: "}"),
              let middle = data.range(of: Data(#","manifest":"#.utf8) + encoded + Data(#","records":["#.utf8)) else { return false }
        let headerSum = Data(data[(data.startIndex + start.count)..<middle.lowerBound]).sha256()
        let payloadSum = Data(data[(middle.upperBound - 1)..<(data.endIndex - 1)]).sha256()
        return headerHash == headerSum && payloadHash == payloadSum && recordCount == count
            && combinedHash == Data((headerSum + payloadSum).utf8).sha256()
    }
}

// MARK: - SHA256 Helper

extension Data {
    func sha256() -> String {
        let hash = SHA256.hash(data: self)
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }
}
