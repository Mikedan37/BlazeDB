import Foundation

extension DynamicCollection {
    public var pageCount: Int {
        queue.sync {
            Set(indexMap.values.flatMap { $0 }).count
        }
    }
    
    public var orphanedPageCount: Int {
        queue.sync {
            let usedPages = Set(indexMap.values.flatMap { $0 })
            let allPages = Set(0..<nextPageIndex)
            return allPages.subtracting(usedPages).count
        }
    }
    
    public var recordCount: Int {
        queue.sync {
            indexMap.count
        }
    }
    
    // These read through fetchAll(), which enters the queue itself. Entering it here as well
    // deadlocks when a writer queues up in between.

    public var largestRecordSize: Int {
        encodedRecordSizes().max() ?? 0
    }
    
    public var pageWarningCount: Int {
        encodedRecordSizes().filter { $0 >= 3900 }.count
    }

    private func encodedRecordSizes() -> [Int] {
        ((try? fetchAll()) ?? []).compactMap { try? BlazeBinaryEncoder.encode($0).count }
    }
}
