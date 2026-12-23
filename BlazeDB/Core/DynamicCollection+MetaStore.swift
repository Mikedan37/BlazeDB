import Foundation

extension DynamicCollection: MetaStore {
    public func fetchMeta() throws -> [String: BlazeDocumentField] {
        exclusively { metaData }
    }
    
    /// Replaces all metadata and saves it with the catalog.
    public func updateMeta(_ newMeta: [String: BlazeDocumentField]) throws {
        try exclusively {
            let previous = metaData
            metaData = newMeta
            do {
                try saveLayout()
            } catch {
                metaData = previous
                throw error
            }
        }
    }
}
