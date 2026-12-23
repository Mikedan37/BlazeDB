import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// Overflow pages are written straight to the main file. When a reused page
/// still has an older image in the WAL, checkpoint used to copy that image back
/// over the overflow page and cut the record.
final class OverflowReusedPageWALTests: XCTestCase {
    private func withStore(_ body: (PageStore) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("overflow-reused-wal-\(UUID().uuidString).blazedb")
        defer {
            for ext in ["blazedb", "wal"] {
                try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension(ext))
            }
        }
        let store = try PageStore(fileURL: url, key: SymmetricKey(size: .bits256))
        defer { store.close() }
        try body(store)
    }

    /// Pages 2 and 3 get WAL images as small records, then become overflow pages.
    private func reuse(_ store: PageStore, durableSmallWrites: Bool) throws {
        for page in 1...3 {
            let small = Data(repeating: UInt8(page), count: 100)
            if durableSmallWrites { try store.writePage(index: page, plaintext: small) }
            else { try store.writePageUnsynchronized(index: page, plaintext: small) }
        }
        if !durableSmallWrites { try store.synchronize() }
        for page in 1...3 { try store.deletePage(index: page) }

        let payload = Data((0..<11_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var free = [2, 3]
        let pages = try store.writePageWithOverflowUnsynchronized(index: 1, plaintext: payload) { free.removeFirst() }
        XCTAssertEqual(pages, [1, 2, 3])
        try store.synchronize()
        XCTAssertEqual(try store.readPageWithOverflow(index: 1), payload, "before checkpoint")
        try store.checkpoint()
        XCTAssertEqual(store.validateOverflowChain(rootPageID: 1), .valid)
        XCTAssertEqual(try store.readPageWithOverflow(index: 1), payload, "after checkpoint")
    }

    func testCheckpointKeepsOverflowBytesAfterDurableSmallWrites() throws {
        try withStore { try reuse($0, durableSmallWrites: true) }
    }

    func testCheckpointKeepsOverflowBytesAfterBatchedSmallWrites() throws {
        try withStore { try reuse($0, durableSmallWrites: false) }
    }
}
