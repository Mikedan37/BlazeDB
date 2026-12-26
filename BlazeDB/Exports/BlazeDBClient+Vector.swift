//
//  BlazeDBClient+Vector.swift
//  BlazeDB
//
//  Vector index convenience methods for BlazeDBClient
//
#if !BLAZEDB_LINUX_CORE
import Foundation

extension BlazeDBClient {
    
    /// Enable vector index for a field
    /// - Parameter fieldName: Field name containing vector embeddings
    public func enableVectorIndex(fieldName: String) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try collection.enableVectorIndex(fieldName: fieldName)
    }
    
    /// Disable vector index
    public func disableVectorIndex() throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try collection.disableVectorIndex()
    }
    
    /// Rebuild vector index (useful after bulk updates)
    public func rebuildVectorIndex() throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try collection.rebuildVectorIndex()
    }
    
    /// Get vector index statistics
    public func getVectorIndexStats() -> VectorIndexStats? {
        return collection.getVectorIndexStats()
    }
}
#endif // !BLAZEDB_LINUX_CORE
