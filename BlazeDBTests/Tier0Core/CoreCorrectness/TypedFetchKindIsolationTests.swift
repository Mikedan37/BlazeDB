import Foundation
import XCTest
@testable import BlazeDBCore

/// Mixed `BlazeStorable` types share one file. Typed bulk reads must not
/// decode another type's row just because Codable ignores extra keys.
final class TypedFetchKindIsolationTests: XCTestCase {
    private let password = "TypedFetchKind-2026!"
    private var tempDir: URL!

    private struct Account: BlazeStorable {
        var id: UUID
        var name: String?
    }

    private struct Invoice: BlazeStorable {
        var id: UUID
        var amount: Int
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("typed-fetch-kind-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testFetchAllDoesNotReturnOtherStorableKinds() throws {
        let url = tempDir.appendingPathComponent("mixed.blazedb")
        let db = try BlazeDBClient(name: "typed-kind", fileURL: url, password: password)
        defer { try? db.close() }

        let account = Account(id: UUID(), name: "Ada")
        let invoice = Invoice(id: UUID(), amount: 42)
        try db.insert(account)
        try db.insert(invoice)

        let accounts = try db.fetchAll(Account.self)
        XCTAssertEqual(accounts.map(\.id), [account.id])
        XCTAssertEqual(accounts.first?.name, "Ada")

        let invoices = try db.fetchAll(Invoice.self)
        XCTAssertEqual(invoices.map(\.id), [invoice.id])
        XCTAssertEqual(invoices.first?.amount, 42)

        let queried = try db.query(Account.self).all()
        XCTAssertEqual(queried.map(\.id), [account.id])

        let fetchedInvoiceAsAccount = try db.fetch(Account.self, id: invoice.id)
        XCTAssertNil(fetchedInvoiceAsAccount)

        let limited = try db.query(Account.self).limit(1).all()
        XCTAssertEqual(limited.map(\.id), [account.id])
    }

    func testUpdatingFetchedAccountsDoesNotRewriteOtherKinds() throws {
        let url = tempDir.appendingPathComponent("rewrite.blazedb")
        let db = try BlazeDBClient(name: "typed-kind-rewrite", fileURL: url, password: password)
        defer { try? db.close() }

        let account = Account(id: UUID(), name: "Ada")
        let invoice = Invoice(id: UUID(), amount: 42)
        try db.insert(account)
        try db.insert(invoice)

        for var loaded in try db.fetchAll(Account.self) {
            loaded.name = loaded.name ?? "unknown"
            try db.update(loaded)
        }

        let rawInvoice = try db.fetch(id: invoice.id)
        XCTAssertEqual(rawInvoice?.storage["amount"]?.intValue, 42)
        XCTAssertEqual(
            rawInvoice?.storage[BlazeRecordKind.storageKey]?.stringValue,
            BlazeRecordKind.normalizedName(for: Invoice.self)
        )
        XCTAssertNil(rawInvoice?.storage["name"])
    }
}
