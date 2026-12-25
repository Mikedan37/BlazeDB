//
//  SortOrder.swift
//  BlazeDB
//
//  The one place that decides the order of `orderBy`.
//

import Foundation

extension Array where Element == SortOperation {
    /// Whether `left` comes before `right`. nil when they are equal in every sort field, or cannot be compared.
    ///
    /// Records without a value in a field come last, ascending and descending.
    func areInOrder(
        _ left: (String) -> BlazeDocumentField?,
        _ right: (String) -> BlazeDocumentField?
    ) -> Bool? {
        for sort in self {
            let (l, r) = (left(sort.field), right(sort.field))
            if l == r { continue }
            guard let l else { return false }
            guard let r else { return true }
            if compareFields(l, .lessThan, r) { return !sort.descending }
            if compareFields(r, .lessThan, l) { return sort.descending }
        }
        return nil
    }

    /// Records that are equal in every sort field are ordered by id. Without that their order would follow
    /// the order in memory, which changes between launches, and a page could show a record twice or not at all.
    func sorted(_ records: [BlazeDataRecord]) -> [BlazeDataRecord] {
        records.sorted { left, right in
            areInOrder({ left.storage[$0] }, { right.storage[$0] }) ?? left.hasSmallerID(than: right)
        }
    }

    func sorted(_ records: [JoinedRecord]) -> [JoinedRecord] {
        records.sorted { left, right in
            if let inOrder = areInOrder({ left[$0] }, { right[$0] }) { return inOrder }
            if left.left.hasSmallerID(than: right.left) { return true }
            if right.left.hasSmallerID(than: left.left) { return false }
            guard let l = left.right else { return false }
            guard let r = right.right else { return true }
            return l.hasSmallerID(than: r)
        }
    }
}

private extension BlazeDataRecord {
    func hasSmallerID(than other: BlazeDataRecord) -> Bool {
        guard let id = storage["id"]?.uuidValue, let otherID = other.storage["id"]?.uuidValue else { return false }
        // `<` of UUID needs macOS 13 and iOS 16.
        return withUnsafeBytes(of: id.uuid) { left in
            withUnsafeBytes(of: otherID.uuid) { left.lexicographicallyPrecedes($0) }
        }
    }
}
