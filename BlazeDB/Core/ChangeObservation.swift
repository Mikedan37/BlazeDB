//
//  ChangeObservation.swift
//  BlazeDB
//
//  Real-time change observation and notifications
//  Created by Michael Danylchuk on 11/12/25.
//

import Foundation

// MARK: - Database Change Types

/// Represents a change to the database
public struct DatabaseChange: Sendable {
    public enum ChangeType: Sendable {
        case insert(UUID)
        case update(UUID)
        case delete(UUID)
        case batchInsert(count: Int)
        case batchUpdate(count: Int)
        case batchDelete(count: Int)
    }
    
    public let type: ChangeType
    public let collectionName: String?
    public let timestamp: Date
    public let recordID: UUID?
    
    public init(type: ChangeType, collectionName: String? = nil, timestamp: Date = Date()) {
        self.type = type
        self.collectionName = collectionName
        self.timestamp = timestamp
        
        // Extract record ID from change type
        switch type {
        case .insert(let id), .update(let id), .delete(let id):
            self.recordID = id
        default:
            self.recordID = nil
        }
    }
}

// MARK: - Observer Closure Type

public typealias ChangeObserver = @Sendable ([DatabaseChange]) -> Void

// MARK: - Observer Token

/// Token representing an active observer registration
/// Automatically unregisters when deallocated
public final class ObserverToken {
    private let id: UUID
    private let unregister: (UUID) -> Void
    
    init(id: UUID, unregister: @escaping (UUID) -> Void) {
        self.id = id
        self.unregister = unregister
    }
    
    deinit {
        unregister(id)
    }
    
    public func invalidate() {
        unregister(id)
    }
}

// MARK: - Change Notification Manager

/// Internal class managing change observers
/// Thread-safe: Uses NSLock for synchronization (legacy pattern, acceptable for notification system)
internal final class ChangeNotificationManager: @unchecked Sendable {
    
    private struct Registration {
        let observer: ChangeObserver
        /// The client whose rollbacks the observer wants too. It must stay alive while this is registered.
        let rollbackClient: ObjectIdentifier?
    }

    private var observers: [UUID: Registration] = [:]
    private let lock = NSLock()
    private var pendingChanges: [DatabaseChange] = []
    private var pendingRollbacks: Set<ObjectIdentifier> = []
    private var pendingFlushWorkItem: DispatchWorkItem?
    private let batchDelay: TimeInterval = 0.05  // 50ms batching
    
    /// Thread-safe singleton (caller must ensure thread safety)
    static let shared = ChangeNotificationManager()
    
    private init() {}
    
    /// Register an observer
    ///
    /// With a `client`, it is also called after rows of that client were taken back. The list can then be empty.
    func registerObserver(
        alsoForRollbacksOf client: BlazeDBClient? = nil,
        _ observer: @escaping ChangeObserver
    ) -> UUID {
        let id = UUID()
        
        lock.lock()
        observers[id] = Registration(observer: observer, rollbackClient: client.map { ObjectIdentifier($0) })
        lock.unlock()
        
        BlazeLogger.debug("Observer registered: \(id)")
        return id
    }
    
    /// Unregister an observer
    func unregisterObserver(id: UUID) {
        lock.lock()
        let removed = observers.removeValue(forKey: id)
        lock.unlock()
        // Freed only now: the closure can own a client, and closing that client can take this lock again.
        withExtendedLifetime(removed) {}

        BlazeLogger.debug("Observer unregistered: \(id)")
    }
    
    /// Notify observers of changes (batched for performance)
    func notifyChanges(_ changes: [DatabaseChange]) {
        guard !changes.isEmpty else { return }
        
        lock.lock()
        pendingChanges.append(contentsOf: changes)
        scheduleFlushLocked()
        lock.unlock()
    }
    
    /// Notify the observers registered for it that rows of `client` were taken back.
    ///
    /// Call it when the restored rows can be read. It shares the batch with the changes.
    func notifyRollback(of client: BlazeDBClient) {
        lock.lock()
        pendingRollbacks.insert(ObjectIdentifier(client))
        scheduleFlushLocked()
        lock.unlock()
    }
    
    /// Schedule batch notification if not already scheduled. The caller holds `lock`.
    private func scheduleFlushLocked() {
        guard pendingFlushWorkItem == nil else { return }
        let manager = self
        let workItem = DispatchWorkItem {
            manager.flushPendingChanges()
        }
        pendingFlushWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + batchDelay, execute: workItem)
    }
    
    /// Immediately flush pending changes to observers
    private func flushPendingChanges() {
        lock.lock()
        let changesToNotify = pendingChanges
        let rollbacks = pendingRollbacks
        let currentObservers = observers
        pendingChanges.removeAll()
        pendingRollbacks.removeAll()
        pendingFlushWorkItem = nil
        lock.unlock()
        
        // Copy observers to avoid data race
        let observersCopy = currentObservers.values.compactMap { registration -> ChangeObserver? in
            let wantsRollback = registration.rollbackClient.map { rollbacks.contains($0) } ?? false
            return changesToNotify.isEmpty && !wantsRollback ? nil : registration.observer
        }
        guard !observersCopy.isEmpty else { return }
        
        BlazeLogger.trace("Notifying \(observersCopy.count) observers of \(changesToNotify.count) changes")
        
        let changesCopy = changesToNotify
        
        // Notify on main thread for UI safety
        DispatchQueue.main.async {
            for observer in observersCopy {
                observer(changesCopy)
            }
        }
    }
    
    /// Get observer count (for testing)
    var observerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return observers.count
    }
}

// Bridges `BlazeDBClient` into a `@Sendable` change handler without capturing
// a non-Sendable client reference in the outer closure (Swift 6 / Linux).
private final class FilteredChangeBridge: @unchecked Sendable {
    private weak var client: BlazeDBClient?
    private let predicate: @Sendable (BlazeDataRecord) -> Bool
    private let forward: ChangeObserver

    init(
        client: BlazeDBClient,
        predicate: @escaping @Sendable (BlazeDataRecord) -> Bool,
        forward: @escaping ChangeObserver
    ) {
        self.client = client
        self.predicate = predicate
        self.forward = forward
    }

    func handleChanges(_ changes: [DatabaseChange]) {
        guard let client else { return }

        var relevantChanges: [DatabaseChange] = []

        for change in changes {
            if case .insert(let id) = change.type,
               let record = try? client.fetch(id: id),
               predicate(record) {
                relevantChanges.append(change)
            } else if case .update(let id) = change.type,
                      let record = try? client.fetch(id: id),
                      predicate(record) {
                relevantChanges.append(change)
            } else if case .delete = change.type {
                // Fail closed (#337): filtered observers do not receive delete events.
                // The deleted payload is gone, so predicate/RLS cannot be evaluated;
                // forwarding would leak identifiers for rows the observer may not see.
                continue
            }
        }

        if !relevantChanges.isEmpty {
            forward(relevantChanges)
        }
    }
}

// MARK: - BlazeDBClient Observation Extension

extension BlazeDBClient {
    
    // MARK: - Public Observation API
    
    /// Observe all changes to the database
    ///
    /// Receives notifications when records are inserted, updated, or deleted.
    /// Observer runs on the main thread for safe UI updates.
    ///
    /// Changes made in a transaction are delivered after it was committed, each once and in the order they
    /// were written. Changes that the transaction rolls back, also to a savepoint, are not delivered.
    ///
    /// The changes of `upsertMany`, `updateMany(ids:set:)`, `updateMany(where:set:)`, `deleteMany(where:)` and
    /// `purge()` are delivered after the last write of the call. If it throws half way, the changes that stay in
    /// the database are delivered. Records that a failed `upsertMany` had added are removed again outside a
    /// transaction, and are not delivered then.
    ///
    /// - Parameter observer: Closure called when changes occur
    /// - Returns: Token to manage observer lifetime
    ///
    /// ## Example
    /// ```swift
    /// let token = db.observe { changes in
    ///     for change in changes {
    ///         switch change.type {
    ///         case .insert(let id):
    ///             print("New record: \(id)")
    ///             refreshUI()
    ///         case .update(let id):
    ///             print("Updated: \(id)")
    ///             refreshUI()
    ///         case .delete(let id):
    ///             print("Deleted: \(id)")
    ///             refreshUI()
    ///         default:
    ///             break
    ///         }
    ///     }
    /// }
    /// // Observer automatically unregisters when token is deallocated
    /// ```
    ///
    /// ## SwiftUI Example
    /// ```swift
    /// struct BugListView: View {
    ///     @State private var bugs: [BlazeDataRecord] = []
    ///     @State private var observerToken: ObserverToken?
    ///
    ///     var body: some View {
    ///         List(bugs) { bug in
    ///             BugRow(bug: bug)
    ///         }
    ///         .onAppear {
    ///             observerToken = db.observe { _ in
    ///                 bugs = try? db.fetchAll() ?? []
    ///             }
    ///         }
    ///     }
    /// }
    /// ```
    @discardableResult
    public func observe(_ observer: @escaping ChangeObserver) -> ObserverToken {
        let id = ChangeNotificationManager.shared.registerObserver(observer)
        
        BlazeLogger.info("📡 Database observer registered")
        
        return ObserverToken(id: id) { id in
            ChangeNotificationManager.shared.unregisterObserver(id: id)
            BlazeLogger.info("📡 Database observer unregistered")
        }
    }
    
    /// Observe specific queries (filtered changes)
    ///
    /// Only notifies when changes affect records matching the predicate.
    ///
    /// - Parameters:
    ///   - predicate: Filter for relevant changes
    ///   - observer: Closure called when matching changes occur
    /// - Returns: Token to manage observer lifetime
    ///
    /// ## Example
    /// ```swift
    /// // Only observe high-priority bugs
    /// let token = db.observe(
    ///     where: { $0.storage["priority"]?.intValue == 5 },
    ///     changes: { changes in
    ///         print("High-priority bug changed!")
    ///     }
    /// )
    /// ```
    @discardableResult
    public func observe(
        where predicate: @escaping @Sendable (BlazeDataRecord) -> Bool,
        changes observer: @escaping ChangeObserver
    ) -> ObserverToken {
        let bridge = FilteredChangeBridge(client: self, predicate: predicate, forward: observer)
        let filteredObserver: ChangeObserver = { [bridge] changes in
            bridge.handleChanges(changes)
        }

        let id = ChangeNotificationManager.shared.registerObserver(filteredObserver)
        
        BlazeLogger.info("📡 Filtered database observer registered")
        
        return ObserverToken(id: id) { id in
            ChangeNotificationManager.shared.unregisterObserver(id: id)
        }
    }
    
    // MARK: - Internal Notification Methods
    
    /// Calls `refresh` after every batch of changes, as `observe(_:)` does, and also after rows of this database
    /// were taken back. A query can have read those while they were there, and no change is delivered for them.
    internal func observeForRefresh(_ refresh: @escaping @Sendable () -> Void) -> ObserverToken {
        let id = ChangeNotificationManager.shared.registerObserver(alsoForRollbacksOf: self) { [weak self] changes in
            // `close()` rolls an open transaction back too, and then nothing can be read any more.
            if changes.isEmpty, self?.isClosed != false { return }
            refresh()
        }
        return ObserverToken(id: id) { id in
            ChangeNotificationManager.shared.unregisterObserver(id: id)
        }
    }
    
    /// Queue a single insert for the observers
    internal func notifyInsert(id: UUID) {
        notifyBatchChanges([DatabaseChange(type: .insert(id), collectionName: name)])
    }
    
    /// Queue a single update for the observers
    internal func notifyUpdate(id: UUID) {
        notifyBatchChanges([DatabaseChange(type: .update(id), collectionName: name)])
    }
    
    /// Queue a single delete for the observers
    internal func notifyDelete(id: UUID) {
        notifyBatchChanges([DatabaseChange(type: .delete(id), collectionName: name)])
    }
    
    /// Queue changes for the observers
    ///
    /// Call this and the methods above in a `performSafeWrite` block, right after the store write that made the
    /// change. The block's lock decides whether the change belongs to a transaction. When the block throws later,
    /// the changes queued so far are delivered, except those of records that were taken back.
    internal func notifyBatchChanges(_ changes: [DatabaseChange]) {
        pendingChanges += changes
    }

    /// From here on no transaction can roll the pending changes back. The caller holds `writeLock`.
    internal func settlePendingChanges() {
        settledChanges += pendingChanges
        pendingChanges = []
    }

    /// Hand the settled changes to the observers, or leave that to the end of the write that is still running
    /// and can yet take them back. The caller holds `writeLock`.
    internal func publishSettledChanges() {
        guard safeWriteDepth == 0 else { return }
        ChangeNotificationManager.shared.notifyChanges(settledChanges)
        settledChanges = []
    }
}

