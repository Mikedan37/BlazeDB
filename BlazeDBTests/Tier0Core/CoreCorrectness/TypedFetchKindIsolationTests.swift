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

    /// The same model before and after a rename.
    private struct User: BlazeStorable, Equatable {
        var id: UUID
        var name: String
    }

    private struct Member: BlazeStorable, Equatable {
        static let previousTypeNames = ["User"]
        var id: UUID
        var name: String
    }

    private struct Person: BlazeStorable {
        var id: UUID
        var name: String
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("typed-fetch-kind-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KeyManager.setTestPBKDF2IterationsOverride(nil)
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

    func testRenamedTypeReadsRowsOfItsPreviousName() throws {
        let db = try BlazeDBClient(name: "rename", fileURL: tempDir.appendingPathComponent("rename.blazedb"), password: password)
        defer { try? db.close() }
        let old = User(id: UUID(), name: "Ada")
        try db.insert(old)
        try db.insert(Invoice(id: UUID(), amount: 42))
        var member = Member(id: old.id, name: "Ada")

        XCTAssertEqual(try db.fetchAll(Member.self), [member])
        XCTAssertEqual(try db.fetch(Member.self, id: old.id), member)
        XCTAssertEqual(try db.query(Member.self).all(), [member])
        let byNewKey: Member? = try db.get("member:\(old.id.uuidString)")
        XCTAssertEqual(byNewKey, member)
        let byInvoiceKey: Member? = try db.get("invoice:\(old.id.uuidString)")
        XCTAssertNil(byInvoiceKey)

        let inNewNamespace: [Member] = try db.query("member").all()
        XCTAssertEqual(inNewNamespace, [member])
        let inOldNamespace: [Member] = try db.query("user").where("name", equals: "Ada").limit(1).all()
        XCTAssertEqual(inOldNamespace, [member])
        let inOtherNamespace: Member? = try db.query("invoice").first()
        XCTAssertNil(inOtherNamespace)

        // Saving moves the row to the new name.
        member.name = "Ada L."
        try db.update(member)
        XCTAssertEqual(try db.fetch(id: old.id)?.storage[BlazeRecordKind.storageKey]?.stringValue, "member")
        XCTAssertEqual(try db.fetchAll(Member.self), [member])
    }

    func testRenamedTypeInAsyncReads() async throws {
        let db = try BlazeDBClient(name: "rename3", fileURL: tempDir.appendingPathComponent("rename3.blazedb"), password: password)
        defer { try? db.close() }
        let id = UUID()
        try await db.insert(User(id: id, name: "Ada"))
        let all = try await db.fetchAll(Member.self)
        let queried = try await db.query(Member.self).all()
        let one = try await db.fetch(Member.self, id: id)
        XCTAssertEqual([all, queried, [one].compactMap { $0 }], Array(repeating: [Member(id: id, name: "Ada")], count: 3))
    }

    /// Without the old name the rows are left out, not lost.
    func testRenameWithoutPreviousNameLeavesTheRowsStored() throws {
        let db = try BlazeDBClient(name: "rename2", fileURL: tempDir.appendingPathComponent("rename2.blazedb"), password: password)
        defer { try? db.close() }
        let old = User(id: UUID(), name: "Ada")
        try db.insert(old)

        XCTAssertEqual(try db.fetchAll(Person.self).count, 0)
        XCTAssertNil(try db.fetch(Person.self, id: old.id))
        XCTAssertEqual(try db.fetchAll(User.self), [old])
        XCTAssertEqual(try db.fetchAll().count, 1)
    }

    func testRowWithoutKindIsStillRead() throws {
        let db = try BlazeDBClient(name: "legacy", fileURL: tempDir.appendingPathComponent("legacy.blazedb"), password: password)
        defer { try? db.close() }
        let id = try db.insert(BlazeDataRecord(["name": .string("Ada")]))
        XCTAssertEqual(try db.fetchAll(User.self), [User(id: id, name: "Ada")])
        XCTAssertEqual(try db.query(User.self).all(), [User(id: id, name: "Ada")])
    }
}
