//
//  QueryBuilder+RangeOptimization.swift
//  BlazeDB
//

import Foundation

extension QueryBuilder {
    
    /// Records whose value is between `min` and `max`, both included. Pass nil to leave one side open.
    ///
    /// It compares the values in the records. It does not look them up in an index: a query reads all records
    /// in any case, and the keys of an index can have another type than the values
    /// ([#659](https://github.com/Mikedan37/BlazeDB/issues/659)).
    @discardableResult
    public func whereRange(_ field: String, min: BlazeDocumentField?, max: BlazeDocumentField?) -> QueryBuilder {
        if let min { self.where(field, greaterThanOrEqual: min) }
        if let max { self.where(field, lessThanOrEqual: max) }
        return self
    }
}
