//
//  RecordCache.swift
//  BlazeDB
//
//  Record-level caching for frequently-read records
//  Reduces repeated decoding and improves UI performance
import Foundation

/// Cache for decoded records (reduces repeated decoding)
/// 
/// Benefits:
/// - 10-50x faster for repeated record access
/// - Reduces CPU usage (no re-decoding)
/// - Improves UI responsiveness
/// 
/// Usage:
/// ```swift
/// // Per-database cache (recommended)
/// let cache = db.recordCache
/// if let cached = cache.get(id: recordID) {
///     return cached  // Cache hit - instant!
/// }
/// let decoded = try decode(record)
/// cache.set(id: recordID, record: decoded)
/// return decoded
/// ```
public final class RecordCache: @unchecked Sendable {
    /// Shared global instance (for backward compatibility)
    /// - Note: Prefer per-database caches via BlazeDBClient.recordCache
    public static let shared = RecordCache(name: "shared")
    
    /// Opaque proof that one acquisition owns a path's registry entry.
    internal struct OwnerToken: Equatable, Sendable {
        fileprivate let value: UInt64
    }
    private struct Entry {
        let cache: RecordCache
        var owner = OwnerToken(value: 0)  // 0 is never minted: an unobserved entry is unowned
    }
    /// Per-database cache registry (keyed by database path)
    nonisolated(unsafe) private static var perDatabaseCaches: [String: Entry] = [:]
    nonisolated(unsafe) private static var nextOwnerValue: UInt64 = 0  // guarded by registryLock
    private static let registryLock = NSLock()
    
    /// Acquire `databasePath`'s cache and become its owner; ownership moves to the newest acquirer.
    internal static func acquire(forDatabase databasePath: String) -> (cache: RecordCache, token: OwnerToken) {
        registryLock.lock()
        defer { registryLock.unlock() }
        nextOwnerValue &+= 1
        let token = OwnerToken(value: nextOwnerValue)
        let cache = perDatabaseCaches[databasePath]?.cache ?? RecordCache(name: databasePath)
        cache.clear()  // defence in depth: no session may inherit a previous owner's decodes
        perDatabaseCaches[databasePath] = Entry(cache: cache, owner: token)
        return (cache, token)
    }

    /// Release `databasePath`'s cache only while `token` owns it; a stale owner is a no-op.
    internal static func release(forDatabase databasePath: String, token: OwnerToken) {
        registryLock.lock()
        defer { registryLock.unlock() }
        guard let entry = perDatabaseCaches[databasePath], entry.owner == token else { return }
        perDatabaseCaches.removeValue(forKey: databasePath)
        entry.cache.clear()
    }

    /// Get or create a per-database cache, without taking ownership of it.
    ///
    /// Safe to call and to read from at any time, but do not write records to it while a database is
    /// open at the path: it is then that database's live cache, and a record written to it is what
    /// the open database returns. Clearing it only drops decoded copies. With no database open, it
    /// is an unowned cache, which opening a database at the path empties and takes over.
    /// - Parameter databasePath: The database file path
    /// - Returns: A RecordCache instance specific to this database
    public static func forDatabase(_ databasePath: String) -> RecordCache {
        registryLock.lock()
        defer { registryLock.unlock() }
        
        if let existing = perDatabaseCaches[databasePath] {
            return existing.cache
        }
        
        let cache = RecordCache(name: databasePath)
        perDatabaseCaches[databasePath] = Entry(cache: cache)
        return cache
    }
    
    /// Remove and empty the path's cache if no open database owns it.
    ///
    /// Safe to call at any time: it does nothing while an open database owns the path. Closing a
    /// database already removes its own cache, so there is no need to call this at close.
    /// - Parameter databasePath: The database file path
    public static func removeForDatabase(_ databasePath: String) {
        registryLock.lock()
        defer { registryLock.unlock() }
        
        guard let entry = perDatabaseCaches[databasePath], entry.owner == OwnerToken(value: 0) else { return }
        perDatabaseCaches.removeValue(forKey: databasePath)
        entry.cache.clear()
    }
    
    /// Name/identifier for this cache instance
    public let name: String
    
    /// Cache entry with timestamp
    private struct CacheEntry {
        let record: BlazeDataRecord
        let timestamp: Date
        let accessCount: Int
        
        var age: TimeInterval {
            return Date().timeIntervalSince(timestamp)
        }
    }
    
    private var cache: [UUID: CacheEntry] = [:]
    private let lock = NSLock()
    private var maxSize: Int = 1000  // Default: 1000 records
    private var maxAge: TimeInterval = 300.0  // Default: 5 minutes
    
    /// Cache statistics
    public struct CacheStats {
        public let size: Int
        public let hits: Int
        public let misses: Int
        public let hitRate: Double
        public let evictions: Int
    }
    
    private var hits: Int = 0
    private var misses: Int = 0
    private var evictions: Int = 0
    
    /// Initialize a new RecordCache instance
    /// - Parameter name: Name/identifier for this cache (for logging)
    public init(name: String = "unnamed") {
        self.name = name
        BlazeLogger.info("RecordCache '\(name)' initialized (maxSize: \(maxSize), maxAge: \(maxAge)s)")
    }
    
    // MARK: - Configuration
    
    /// Set maximum cache size (number of records)
    public func setMaxSize(_ size: Int) {
        lock.lock()
        defer { lock.unlock() }
        
        maxSize = size
        evictIfNeeded()
        BlazeLogger.info("RecordCache maxSize set to \(size)")
    }
    
    /// Set maximum age for cached records (seconds)
    public func setMaxAge(_ age: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        
        maxAge = age
        evictExpired()
        BlazeLogger.info("RecordCache maxAge set to \(age)s")
    }
    
    // MARK: - Cache Operations
    
    /// Get cached record by ID
    /// - Parameter id: Record ID
    /// - Returns: Cached record if found and not expired, nil otherwise
    public func get(id: UUID) -> BlazeDataRecord? {
        lock.lock()
        defer { lock.unlock() }
        
        guard let entry = cache[id] else {
            misses += 1
            return nil
        }
        
        // Check if expired
        if entry.age > maxAge {
            cache.removeValue(forKey: id)
            misses += 1
            evictions += 1
            return nil
        }
        
        // Update access count (for future LRU eviction)
        let updatedEntry = CacheEntry(
            record: entry.record,
            timestamp: entry.timestamp,
            accessCount: entry.accessCount + 1
        )
        cache[id] = updatedEntry
        
        hits += 1
        return entry.record
    }
    
    /// Store record in cache
    /// - Parameters:
    ///   - id: Record ID
    ///   - record: Decoded record to cache
    public func set(id: UUID, record: BlazeDataRecord) {
        lock.lock()
        defer { lock.unlock() }
        
        let entry = CacheEntry(
            record: record,
            timestamp: Date(),
            accessCount: 1
        )
        
        cache[id] = entry
        
        // Evict if needed
        evictIfNeeded()
    }
    
    /// Remove record from cache
    /// - Parameter id: Record ID
    public func remove(id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        
        cache.removeValue(forKey: id)
    }
    
    /// Clear all cached records
    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        
        let count = cache.count
        cache.removeAll()
        BlazeLogger.info("RecordCache cleared (\(count) records removed)")
    }
    
    /// Invalidate cache for records matching a pattern (by field value)
    /// - Parameters:
    ///   - field: Field name to check
    ///   - value: Value to match
    public func invalidate(field: String, equals value: BlazeDocumentField) {
        lock.lock()
        defer { lock.unlock() }
        
        var removed = 0
        cache = cache.filter { (id, entry) in
            if let fieldValue = entry.record.storage[field],
               fieldsEqual(fieldValue, value) {
                removed += 1
                return false
            }
            return true
        }
        
        if removed > 0 {
            BlazeLogger.debug("RecordCache invalidated \(removed) records (field: \(field))")
        }
    }
    
    // MARK: - Eviction
    
    /// Evict expired entries
    private func evictExpired() {
        let now = Date()
        let expired = cache.filter { (_, entry) in
            now.timeIntervalSince(entry.timestamp) > maxAge
        }
        
        for (id, _) in expired {
            cache.removeValue(forKey: id)
            evictions += 1
        }
        
        if !expired.isEmpty {
            BlazeLogger.debug("RecordCache evicted \(expired.count) expired entries")
        }
    }
    
    /// Evict oldest entries if cache is full (LRU)
    private func evictIfNeeded() {
        guard cache.count > maxSize else { return }
        
        // Sort by access count (least recently used first)
        let sorted = cache.sorted { (a, b) in
            if a.value.accessCount != b.value.accessCount {
                return a.value.accessCount < b.value.accessCount
            }
            return a.value.timestamp < b.value.timestamp
        }
        
        // Evict 10% of oldest/least-used entries
        let toEvict = max(1, cache.count / 10)
        for (id, _) in sorted.prefix(toEvict) {
            cache.removeValue(forKey: id)
            evictions += 1
        }
        
        BlazeLogger.debug("RecordCache evicted \(toEvict) entries (cache was full)")
    }
    
    // MARK: - Statistics
    
    /// Get cache statistics
    public func getStats() -> CacheStats {
        lock.lock()
        defer { lock.unlock() }
        
        let total = hits + misses
        let hitRate = total > 0 ? Double(hits) / Double(total) : 0.0
        
        return CacheStats(
            size: cache.count,
            hits: hits,
            misses: misses,
            hitRate: hitRate,
            evictions: evictions
        )
    }
    
    /// Reset statistics (keeps cache intact)
    public func resetStats() {
        lock.lock()
        defer { lock.unlock() }
        
        hits = 0
        misses = 0
        evictions = 0
    }
}

// MARK: - Helper Functions

// Note: fieldsEqual is defined in QueryBuilder.swift as internal, use that instead

