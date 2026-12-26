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

// MARK: - Reads of uncommitted rows

/// Says when rows can be read that a rollback may still take back. It has its own lock, because readers must
/// not wait for `writeLock`.
internal final class UncommittedRows: @unchecked Sendable {
    private let lock = NSLock()
    private var open = 0
    private var begun = 0

    func begin() { lock.lock(); open += 1; begun += 1; lock.unlock() }
    func end() { lock.lock(); open -= 1; lock.unlock() }

    /// `begun` tells two moments apart even when a transaction began and ended between them.
    var state: (isOpen: Bool, begun: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (open > 0, begun)
    }
}

/// Remembers for one live query whether the result it shows can hold rows that were not committed.
///
/// A rollback refreshes only those queries. The others show nothing it took back, and refreshing them would
/// start an endless loop when their handler itself begins a transaction and rolls it back.
internal final class UncommittedReads: @unchecked Sendable {
    /// One refresh, from before it reads until its result is shown. Results are shown on the main thread, one
    /// after the other, and not always in the order in which they were read.
    final class Read: @unchecked Sendable {
        private let reads: UncommittedReads
        private let rows: UncommittedRows
        private let start: (isOpen: Bool, begun: Int)
        private var overlapped = true

        fileprivate init(_ reads: UncommittedReads, _ rows: UncommittedRows) {
            self.reads = reads
            self.rows = rows
            start = rows.state
        }

        /// The rows have been read.
        func end() { overlapped = start.isOpen || rows.state.begun != start.begun }

        /// Call this right before the result is shown, because showing it can lead to the next rollback.
        func show() { reads.finish(isStale: overlapped) }

        /// The same for an error. It replaces no rows: rows that were shown before and can be stale stay so.
        func fail() { reads.finish(isStale: overlapped ? true : nil) }

        /// The result will not be shown. What was shown before stays.
        func drop() { reads.finish(isStale: nil) }
    }

    private let lock = NSLock()
    private var running = 0
    private var stale = false

    /// Every read must end with `show()`, `fail()` or `drop()`.
    func begin(_ rows: UncommittedRows) -> Read {
        lock.lock()
        running += 1
        lock.unlock()
        return Read(self, rows)
    }

    private func finish(isStale: Bool?) {
        lock.lock()
        running -= 1
        if let isStale { stale = isStale }
        lock.unlock()
    }

    /// Whether a rollback has to refresh the query. Also true until the result of a running refresh is shown, because
    /// it may hold such rows.
    ///
    /// Each stale result gets one refresh. If that fails, the next rollback does not ask for another one: the handler
    /// of the error can be what rolls back, and it would never end.
    func takeStale() -> Bool {
        lock.lock()
        defer { stale = false; lock.unlock() }
        return stale || running > 0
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
        /// Whether the observer can have read rows that a rollback took back.
        let reads: UncommittedReads?
        /// `observe` promises each change. A live query (it has a client) only has to hear that something changed.
        var needsEachChange: Bool { rollbackClient == nil }
    }

    private var observers: [UUID: Registration] = [:]
    private let lock = NSLock()
    private var pendingChanges: [DatabaseChange] = []
    /// The clients that rolled back, and whether all their live queries have to refresh.
    private var pendingRollbacks: [ObjectIdentifier: Bool] = [:]
    private var pendingFlushWorkItem: DispatchWorkItem?
    /// How many of the pending changes waited already when the next clean-up was scheduled. Nil when none is.
    private var waitedBeforeCleanup: Int?
    /// Its own queue: a global one gets no thread while the program computes on all cores.
    private let cleanupQueue = DispatchQueue(label: "com.blazedb.changes.cleanup")
    private let batchDelay: TimeInterval = 0.05  // 50ms batching
    
    /// Thread-safe singleton (caller must ensure thread safety)
    static let shared = ChangeNotificationManager()
    
    private init() {}
    
    /// Register an observer
    ///
    /// With a `client`, it is also called after rows of that client were taken back. The list can then be empty.
    func registerObserver(
        alsoForRollbacksOf client: BlazeDBClient? = nil,
        ifReadBy reads: UncommittedReads? = nil,
        _ observer: @escaping ChangeObserver
    ) -> UUID {
        let id = UUID()
        
        lock.lock()
        observers[id] = Registration(observer: observer, rollbackClient: client.map { ObjectIdentifier($0) }, reads: reads)
        lock.unlock()
        
        BlazeLogger.debug("Observer registered: \(id)")
        return id
    }
    
    /// Unregister an observer
    func unregisterObserver(id: UUID) {
        lock.lock()
        let removed = observers.removeValue(forKey: id)
        scheduleCleanupLocked()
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
        scheduleCleanupLocked()
        lock.unlock()
    }

    /// Drop what nobody needs once it has waited for two batch delays. The caller holds `lock`.
    ///
    /// Normally the main queue empties the list by then. In a command line tool, or while the main thread is busy, it
    /// does not run, and the list grew with every write for the life of the process. Younger changes stay, so who
    /// registers right after a write hears of it. With an observer that needs each change nothing is dropped.
    private func scheduleCleanupLocked() {
        let needed = observers.isEmpty ? 0 : 1      // one change is enough to refresh the live queries
        guard waitedBeforeCleanup == nil, pendingChanges.count > needed,
              !observers.values.contains(where: { $0.needsEachChange }) else { return }
        waitedBeforeCleanup = pendingChanges.count
        let manager = self
        cleanupQueue.asyncAfter(deadline: .now() + 2 * batchDelay) {
            manager.cleanUp()
        }
    }

    private func cleanUp() {
        lock.lock()
        defer { lock.unlock() }
        let waited = waitedBeforeCleanup ?? 0
        waitedBeforeCleanup = nil
        guard !observers.values.contains(where: { $0.needsEachChange }) else { return }
        let old = min(waited, pendingChanges.count - (observers.isEmpty ? 0 : 1))
        if old > 0 { pendingChanges = Array(pendingChanges.dropFirst(old)) }
        scheduleCleanupLocked()
    }
    
    /// Notify the observers registered for it that rows of `client` were taken back.
    ///
    /// Call it when the restored rows can be read. It shares the batch with the changes.
    ///
    /// - Parameter toAll: Also those that show nothing that was taken back, because rows came back that they miss.
    func notifyRollback(of client: BlazeDBClient, toAll: Bool = false) {
        lock.lock()
        pendingRollbacks[ObjectIdentifier(client), default: false] = pendingRollbacks[ObjectIdentifier(client)] == true || toAll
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
        if waitedBeforeCleanup != nil { waitedBeforeCleanup = 0 }
        pendingFlushWorkItem = nil
        lock.unlock()
        
        // Copy observers to avoid data race
        let observersCopy = currentObservers.values.compactMap { registration -> ChangeObserver? in
            var wantsRollback = false
            if let client = registration.rollbackClient, let toAll = rollbacks[client] {
                wantsRollback = (registration.reads?.takeStale() ?? true) || toAll
            }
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
    
    /// Changes that wait for the main queue (for testing)
    var pendingChangeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingChanges.count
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
    /// The main queue has to run. While it does not, for example in a command line tool that never runs
    /// `RunLoop.main` or `dispatchMain()`, no change is delivered. Each one waits in memory, about 170 MB per million
    /// changes and without a limit, until it is delivered or the observer is gone. Closing the database does not end
    /// the wait.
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
    /// Only notifies when changes affect records matching the predicate. As with `observe(_:)`, every change of the
    /// database waits in memory, without a limit, while the main queue does not run.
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
    ///
    /// - Parameter reads: What the query reports its reads to. Rows that were taken back refresh it only if it can
    ///   show them. Without this, they always do.
    internal func observeForRefresh(
        reads: UncommittedReads? = nil, _ refresh: @escaping @Sendable () -> Void
    ) -> ObserverToken {
        let id = ChangeNotificationManager.shared.registerObserver(alsoForRollbacksOf: self, ifReadBy: reads) { [weak self] changes in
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

