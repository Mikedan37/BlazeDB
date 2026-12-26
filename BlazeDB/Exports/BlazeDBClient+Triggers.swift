//
//  BlazeDBClient+Triggers.swift
//  BlazeDB
//
//  Trigger persistence integration
//
#if !BLAZEDB_LINUX_CORE
import Foundation

extension BlazeDBClient {

    private func triggerMetadataEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func triggerMetadataDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
    
    /// Persist trigger definition to StorageLayout metaData
    internal func persistTriggerDefinition(_ definition: TriggerDefinition) throws {
        // Not while a rollback to a savepoint replaces the files, and not next to another trigger that is added.
        writeLock.lock()
        defer { writeLock.unlock() }
        var meta = try collection.fetchMeta()
        
        // Load existing trigger definitions from metaData
        var triggerDefinitions: [TriggerDefinition] = []
        if let triggersData = meta["_triggers"]?.dataValue,
           let decoded = try? triggerMetadataDecoder().decode([TriggerDefinition].self, from: triggersData) {
            triggerDefinitions = decoded
        }
        
        // Add new definition if not already present
        if !triggerDefinitions.contains(where: { $0.name == definition.name }) {
            triggerDefinitions.append(definition)
            
            // Encode and store in metaData
            let encoded = try triggerMetadataEncoder().encode(triggerDefinitions)
            meta["_triggers"] = .data(encoded)
            
            try collection.updateMeta(meta)
            BlazeLogger.debug("Persisted trigger definition: \(definition.name)")
        }
    }
    
    /// Reload triggers from StorageLayout metaData (called on DB open)
    internal func reloadTriggers() {
        let meta = (try? collection.fetchMeta()) ?? [:]
        
        // Load trigger definitions from metaData
        var triggerCount = 0
        if let triggersData = meta["_triggers"]?.dataValue,
           let decoded = try? triggerMetadataDecoder().decode([TriggerDefinition].self, from: triggersData) {
            triggerCount = decoded.count
        }
        
        // Triggers are metadata only - actual handlers are in Swift code
        // This is just for tracking which triggers exist
        BlazeLogger.debug("Loaded \(triggerCount) trigger definition(s) from storage")
    }
    
    /// Hook into onInsert to persist trigger definition
    /// This is called from the Triggers extension
    internal func persistTriggerOnInsert(_ definition: TriggerDefinition) {
        do {
            try persistTriggerDefinition(definition)
        } catch {
            BlazeLogger.warn("persistTriggerOnInsert: failed for '\(definition.name)': \(error.localizedDescription)")
        }
    }
}
#endif // !BLAZEDB_LINUX_CORE
