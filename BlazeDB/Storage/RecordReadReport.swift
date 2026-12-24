//
//  RecordReadReport.swift
//  BlazeDB
//
//  Which records of a database could not be read, and why.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A record the catalog lists that could not be read. Reading never changes or removes it.
public struct UnreadableRecord: Sendable {
    public enum Reason: String, Sendable, CaseIterable {
        /// The stored bytes are not a complete record: the file is truncated, a page was
        /// overwritten, part of a large record is gone, or the page holds another record.
        case damaged
        /// The page does not match its authentication tag. Its bytes changed after it was written,
        /// or it was written with another key.
        case authenticationFailed
        /// The page is intact, but the record in it cannot be decoded.
        case undecodable
        /// The record uses a format this version of BlazeDB does not know. A newer one may read it.
        case unsupportedVersion
        /// The page is empty. A crash in 2.8 or earlier could leave a deleted record in the catalog,
        /// so this is either such a deletion or a lost record.
        case empty
        /// The page could not be read: the file is protected, for example on a
        /// locked iPhone, or the read failed. Try again later.
        case inaccessible
    }

    public let id: UUID
    public let reason: Reason
    /// What the read threw.
    public let error: any Error

    init(id: UUID, error: any Error) {
        self.id = id
        self.error = error
        switch error {
        case BlazeDBError.permissionDenied, is PageStore.IOError:
            reason = .inaccessible
        case BlazeBinaryError.unsupportedVersion, PageStore.PageError.unsupportedVersion:
            reason = .unsupportedVersion
        case is BlazeBinaryError, is DecodingError:
            reason = .undecodable
        case is CryptoKitError:
            reason = .authenticationFailed
        case PageStore.PageError.empty:
            reason = .empty
        default:
            reason = .damaged
        }
    }
}

/// The readable records of a database, and what is missing from them.
public struct RecordReadReport: Sendable {
    public internal(set) var records: [BlazeDataRecord] = []
    /// Records the catalog lists that are not in `records`.
    public internal(set) var unreadable: [UnreadableRecord] = []

    public var isComplete: Bool { unreadable.isEmpty }

    /// The records, if none is missing.
    /// - Throws: `BlazeDBError.permissionDenied` or another I/O error when the file cannot be read
    ///   right now, otherwise `BlazeDBError.corruptedData`.
    public func requireComplete() throws -> [BlazeDataRecord] {
        guard !isComplete else { return records }
        try throwIfInaccessible()
        throw BlazeDBError.corruptedData(location: "records", reason: summary)
    }

    /// The records, if no data would be lost by keeping only them.
    ///
    /// A crash in 2.8 or earlier could leave a deleted record in the catalog. Its page is empty, so there is
    /// nothing to keep. Everything else that cannot be read throws, as in `requireComplete()`.
    func requireNothingToLose() throws -> [BlazeDataRecord] {
        var report = self
        report.unreadable.removeAll { $0.reason == .empty }
        if report.unreadable.count < unreadable.count {
            let ids = unreadable.filter { $0.reason == .empty }.map(\.id.uuidString).joined(separator: ", ")
            BlazeLogger.warn("Leaving out catalog entries whose page is empty: \(ids)")
        }
        return try report.requireComplete()
    }

    /// A file that cannot be read right now says nothing about the records in it.
    func throwIfInaccessible() throws {
        if let blocked = unreadable.first(where: { $0.reason == .inaccessible }) { throw blocked.error }
    }

    var summary: String {
        let reasons = UnreadableRecord.Reason.allCases.compactMap { reason -> String? in
            let count = unreadable.filter { $0.reason == reason }.count
            return count == 0 ? nil : "\(count) \(reason.rawValue)"
        }
        let ids = unreadable.prefix(5).map(\.id.uuidString).joined(separator: ", ")
        return "\(unreadable.count) of \(records.count + unreadable.count) records cannot be read"
            + " (\(reasons.joined(separator: ", "))): \(ids)\(unreadable.count > 5 ? ", ..." : "")"
    }

    /// Reads `ids` one by one, so one unreadable record does not hide the others.
    init<IDs: Sequence>(reading ids: IDs, with read: (UUID) throws -> BlazeDataRecord?) where IDs.Element == UUID {
        records.reserveCapacity(ids.underestimatedCount)
        for id in ids {
            do {
                guard let record = try read(id) else { throw PageStore.PageError.empty }
                records.append(record)
            } catch {
                unreadable.append(UnreadableRecord(id: id, error: error))
            }
        }
    }

    /// For reads that return what is readable: never leave a record out without saying so.
    func readableRecords() throws -> [BlazeDataRecord] {
        guard !isComplete else { return records }
        // One failing disk sector must not hide the other records, so an I/O error alone is no reason to throw.
        if records.isEmpty || unreadable.contains(where: { $0.error.isPermissionDenied }) { try throwIfInaccessible() }
        BlazeLogger.error("\(summary). They are not in the result and were not changed. readAll() returns the details.")
        return records
    }
}

extension PageStore {
    enum PageError: Error, LocalizedError {
        case empty
        case unsupportedVersion(UInt8)

        var errorDescription: String? {
            switch self {
            case .empty: return "The page is empty"
            case .unsupportedVersion(let version): return "Unsupported page format version: 0x\(String(version, radix: 16))"
            }
        }
    }

    /// Why the page of a record the catalog lists gave no data. Returns for an empty page, which
    /// is what a deleted record leaves.
    func requireEmptyPage(_ index: Int) throws {
        let page = try readRawPage(index)
        if page.count == pageSize, page.allSatisfy({ $0 == 0 }) { return }
        if page.count > 4, page.prefix(4) == Data("BZDB".utf8), ![0x01, 0x02, 0x03].contains(page[4]) {
            throw PageError.unsupportedVersion(page[4])
        }
        throw BlazeDBError.corruptedData(
            location: "page \(index)",
            reason: page.count < pageSize ? "the data file ends before this page does" : "this is not the first page of a record"
        )
    }

    func requireOpen() throws {
        try queue.sync { try ensureOpenLocked() }
    }

    func isEmptyPage(_ index: Int) throws -> Bool {
        let page = try readRawPage(index)
        return page.count == pageSize && page.allSatisfy { $0 == 0 }
    }

    private func readRawPage(_ index: Int) throws -> Data {
        try queue.sync { try atomicRead(offset: off_t(index) * off_t(pageSize), count: pageSize) }
    }
}

extension Error {
    var isPermissionDenied: Bool {
        if case .permissionDenied? = self as? BlazeDBError { return true }
        return false
    }
}
