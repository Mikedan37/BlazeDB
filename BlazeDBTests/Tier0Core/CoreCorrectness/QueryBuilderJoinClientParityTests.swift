import Foundation
import XCTest
@testable import BlazeDBCore

/// `QueryBuilder.join(_:on:equals:type:)` must return the same rows as
/// `BlazeDBClient.join(with:on:equals:type:)` on the same data: it honours `equals:`
/// and, for right and full joins, emits right rows that no left row references.
/// So must `DynamicCollection.join(with:on:equals:type:)`.
final class QueryBuilderJoinClientParityTests: XCTestCase {
    private let databaseName = "query_builder_join_client_parity"
    private let password = "QueryBuilderJoinParity-Test-2026!"
    private var databaseURLs: [URL] = []
    private var previousIterationsOverride: Int?

    /// One fixture of the parity table: its rows are joined on `foreignKey` = `primaryKey`.
    private struct Scenario {
        let name: String
        let foreignKey: String
        let primaryKey: String
        let left: [BlazeDataRecord]
        let right: [BlazeDataRecord]
        var softDeletedLabels: Set<String> = []
    }

    override func setUp() {
        super.setUp()
        // Join semantics, not key derivation, are under test: bound PBKDF2 cost per database open.
        previousIterationsOverride = KeyManager.currentTestPBKDF2IterationsOverride()
        KeyManager.setTestPBKDF2IterationsOverride(1_000)
    }

    override func tearDown() {
        for url in databaseURLs {
            for artifact in databaseArtifacts(for: url) { try? FileManager.default.removeItem(at: artifact) }
        }
        databaseURLs = []
        KeyManager.setTestPBKDF2IterationsOverride(previousIterationsOverride)
        super.tearDown()
    }

    // MARK: - Parity table: every join type x key case

    func testJoinOnIdWithEveryRowMatchedMatchesClient() throws {
        let alice = UUID()
        let bob = UUID()
        try assertBuilderMatchesClient(Scenario(
            name: "id key, every row matched",
            foreignKey: "authorId", primaryKey: "id",
            left: [
                post("post-a1", authorId: .uuid(alice)),
                post("post-a2", authorId: .uuid(alice)),
                post("post-b-string-fk", authorId: .string(bob.uuidString))
            ],
            right: [person("user-alice", id: alice), person("user-bob", id: bob)]
        ))
    }

    func testJoinOnIdWithUnmatchedLeftRowsMatchesClient() throws {
        let alice = UUID()
        try assertBuilderMatchesClient(Scenario(
            name: "id key, left rows without a match",
            foreignKey: "authorId", primaryKey: "id",
            left: [
                post("post-a1", authorId: .uuid(alice)),
                post("post-dangling", authorId: .uuid(UUID())),
                post("post-no-fk"),
                post("post-int-fk", authorId: .int(7))
            ],
            right: [person("user-alice", id: alice)]
        ))
    }

    func testJoinOnIdWithRightOnlyOrphanMatchesClient() throws {
        try assertBuilderMatchesClient(idOrphanScenario())
    }

    func testJoinOnIdHidesSoftDeletedRowsLikeClient() throws {
        let alice = UUID()
        let gone = UUID()
        try assertBuilderMatchesClient(Scenario(
            name: "id key, soft-deleted rows on both sides",
            foreignKey: "authorId", primaryKey: "id",
            left: [
                post("post-a1", authorId: .uuid(alice)),
                post("post-to-gone", authorId: .uuid(gone)),
                post("post-deleted", authorId: .uuid(alice))
            ],
            right: [
                person("user-alice", id: alice),
                person("user-gone", id: gone),
                person("user-gone-orphan", id: UUID())
            ],
            softDeletedLabels: ["post-deleted", "user-gone", "user-gone-orphan"]
        ))
    }

    func testJoinOnEmailWithEveryRowMatchedMatchesClient() throws {
        try assertBuilderMatchesClient(emailMatchedScenario())
    }

    func testJoinOnEmailWithUnmatchedLeftRowsMatchesClient() throws {
        try assertBuilderMatchesClient(Scenario(
            name: "email key, left rows without a match",
            foreignKey: "authorEmail", primaryKey: "email",
            left: [
                post("post-a1", authorEmail: "alice@example.com"),
                post("post-dangling", authorEmail: "nobody@example.com"),
                post("post-no-fk")
            ],
            right: [person("user-alice", id: UUID(), email: "alice@example.com")]
        ))
    }

    func testJoinOnEmailWithRightOnlyOrphanMatchesClient() throws {
        try assertBuilderMatchesClient(emailOrphanScenario())
    }

    func testJoinOnEmailWithDuplicateRightKeysMatchesClient() throws {
        try assertBuilderMatchesClient(emailDuplicateScenario())
    }

    // MARK: - The join of two collections

    func testCollectionJoinMatchesClient() throws {
        for scenario in [idOrphanScenario(), emailMatchedScenario(), emailOrphanScenario(), emailDuplicateScenario()] {
            try withDatabases(scenario) { left, right, scenario in
                for type in [JoinType.inner, .left, .right, .full] {
                    let rows = try left.collection.join(
                        with: right.collection, on: scenario.foreignKey, equals: scenario.primaryKey, type: type
                    )
                    XCTAssertEqual(canonical(rows), try clientRows(left, right, scenario, type: type),
                                   "[\(scenario.name), \(type) join] DynamicCollection.join rows differ from BlazeDBClient.join")
                }
            }
        }
    }

    // MARK: - The reported instances, read directly

    func testBuilderJoinOnEmailReturnsMatchedPairs() throws {
        try withDatabases(emailMatchedScenario()) { left, right, scenario in
            XCTAssertEqual(
                try builderRows(left, right, scenario, type: .inner),
                ["post-a1 + user-alice", "post-a2 + user-alice", "post-b1 + user-bob"],
                "join(on: \"authorEmail\", equals: \"email\") must match on the email field"
            )
        }
    }

    func testBuilderRightJoinIncludesRightOnlyOrphan() throws {
        try withDatabases(idOrphanScenario()) { left, right, scenario in
            let rows = try builderRows(left, right, scenario, type: .right)
            XCTAssertTrue(rows.contains("(none) + user-orphan"),
                          "A right join must include the right row no left row references; got \(rows)")
            XCTAssertTrue(rows.contains("post-a1 + user-alice"), "got \(rows)")
        }
    }

    func testBuilderFullJoinIncludesLeftOnlyAndRightOnlyRows() throws {
        try withDatabases(idOrphanScenario()) { left, right, scenario in
            let rows = try builderRows(left, right, scenario, type: .full)
            XCTAssertTrue(rows.contains("post-dangling + (none)"),
                          "A full join must include the left row with no match; got \(rows)")
            XCTAssertTrue(rows.contains("(none) + user-orphan"),
                          "A full join must include the right row no left row references; got \(rows)")
            XCTAssertTrue(rows.contains("post-a1 + user-alice"), "got \(rows)")
        }
    }

    /// The parity table compares two code paths, so pin the client's own answers:
    /// a fixture on which both paths return nothing would prove nothing.
    func testClientJoinOracleReturnsExpectedRows() throws {
        try withDatabases(emailMatchedScenario()) { left, right, scenario in
            XCTAssertEqual(try clientRows(left, right, scenario, type: .inner),
                           ["post-a1 + user-alice", "post-a2 + user-alice", "post-b1 + user-bob"])
        }
        try withDatabases(emailDuplicateScenario()) { left, right, scenario in
            XCTAssertEqual(try clientRows(left, right, scenario, type: .inner),
                           ["post-b1 + user-bob", "post-dup + user-dup-1", "post-dup + user-dup-2"])
        }
        try withDatabases(emailOrphanScenario()) { left, right, scenario in
            XCTAssertEqual(try clientRows(left, right, scenario, type: .right),
                           ["(none) + user-orphan", "post-a1 + user-alice"])
            XCTAssertEqual(try clientRows(left, right, scenario, type: .full),
                           ["(none) + user-orphan", "post-a1 + user-alice", "post-dangling + (none)"])
        }
        try withDatabases(idOrphanScenario()) { left, right, scenario in
            XCTAssertEqual(try clientRows(left, right, scenario, type: .right),
                           ["(none) + user-orphan", "post-a1 + user-alice"])
            XCTAssertEqual(try clientRows(left, right, scenario, type: .full),
                           ["(none) + user-orphan", "post-a1 + user-alice", "post-dangling + (none)"])
            XCTAssertEqual(try clientRows(left, right, scenario, type: .left),
                           ["post-a1 + user-alice", "post-dangling + (none)"])
        }
        let alice = UUID()
        let bob = UUID()
        try withDatabases(Scenario(
            name: "id key, every row matched",
            foreignKey: "authorId", primaryKey: "id",
            left: [
                post("post-a1", authorId: .uuid(alice)),
                post("post-a2", authorId: .uuid(alice)),
                post("post-b-string-fk", authorId: .string(bob.uuidString))
            ],
            right: [person("user-alice", id: alice), person("user-bob", id: bob)]
        )) { left, right, scenario in
            XCTAssertEqual(try clientRows(left, right, scenario, type: .inner),
                           ["post-a1 + user-alice", "post-a2 + user-alice", "post-b-string-fk + user-bob"])
        }
        try withDatabases(Scenario(
            name: "id key, left row without the foreign-key field",
            foreignKey: "authorId", primaryKey: "id",
            left: [post("post-no-fk")],
            right: [person("user-alice", id: UUID())]
        )) { left, right, scenario in
            XCTAssertEqual(try clientRows(left, right, scenario, type: .left), ["post-no-fk + (none)"])
            XCTAssertEqual(try clientRows(left, right, scenario, type: .inner), [])
            XCTAssertEqual(try clientRows(left, right, scenario, type: .full),
                           ["(none) + user-alice", "post-no-fk + (none)"])
        }
    }

    // MARK: - Right rows a join reads

    /// The right collection's record cache holds every record it decoded, so it shows which rows a join read.
    func testBuilderInnerAndLeftJoinOnIdLeaveUnreferencedRightRowUnread() throws {
        let cases: [(type: JoinType, rows: [String])] = [
            (.inner, ["post-a1 + user-alice"]),
            (.left, ["post-a1 + user-alice", "post-dangling + (none)"])
        ]
        for (type, expectedRows) in cases {
            // Fresh databases per join type: a repeated fetchAll can be served without touching recordCache.
            try withDatabases(idOrphanScenario()) { left, right, scenario in
                let aliceID = try rightID("user-alice", in: scenario)
                let orphanID = try rightID("user-orphan", in: scenario)
                right.collection.recordCache.clear()

                XCTAssertEqual(try builderRows(left, right, scenario, type: type), expectedRows,
                               "[\(type) join] unexpected rows")
                XCTAssertNotNil(right.collection.recordCache.get(id: aliceID),
                                "[\(type) join] the referenced right row must be read")
                XCTAssertNil(right.collection.recordCache.get(id: orphanID),
                             "[\(type) join] a right row no left row references must stay unread")
            }
        }
    }

    // MARK: - Scenarios shared by several tests

    private func idOrphanScenario() -> Scenario {
        let alice = UUID()
        return Scenario(
            name: "id key, right-only orphan and left-only row",
            foreignKey: "authorId", primaryKey: "id",
            left: [post("post-a1", authorId: .uuid(alice)), post("post-dangling", authorId: .uuid(UUID()))],
            right: [person("user-alice", id: alice), person("user-orphan", id: UUID())]
        )
    }

    private func emailMatchedScenario() -> Scenario {
        Scenario(
            name: "email key, every row matched",
            foreignKey: "authorEmail", primaryKey: "email",
            left: [
                post("post-a1", authorEmail: "alice@example.com"),
                post("post-a2", authorEmail: "alice@example.com"),
                post("post-b1", authorEmail: "bob@example.com")
            ],
            right: [
                person("user-alice", id: UUID(), email: "alice@example.com"),
                person("user-bob", id: UUID(), email: "bob@example.com")
            ]
        )
    }

    private func emailOrphanScenario() -> Scenario {
        Scenario(
            name: "email key, right row no left row references",
            foreignKey: "authorEmail", primaryKey: "email",
            left: [
                post("post-a1", authorEmail: "alice@example.com"),
                post("post-dangling", authorEmail: "nobody@example.com")
            ],
            right: [
                person("user-alice", id: UUID(), email: "alice@example.com"),
                person("user-orphan", id: UUID(), email: "orphan@example.com")
            ]
        )
    }

    private func emailDuplicateScenario() -> Scenario {
        Scenario(
            name: "email key, duplicate right keys",
            foreignKey: "authorEmail", primaryKey: "email",
            left: [
                post("post-dup", authorEmail: "dup@example.com"),
                post("post-b1", authorEmail: "bob@example.com")
            ],
            right: [
                person("user-dup-1", id: UUID(), email: "dup@example.com"),
                person("user-dup-2", id: UUID(), email: "dup@example.com"),
                person("user-bob", id: UUID(), email: "bob@example.com")
            ]
        )
    }

    // MARK: - Parity assertion

    private func assertBuilderMatchesClient(
        _ scenario: Scenario,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        try withDatabases(scenario) { left, right, scenario in
            let joinTypes: [JoinType] = [.inner, .left, .right, .full]
            for type in joinTypes {
                let expected = try clientRows(left, right, scenario, type: type)
                XCTAssertFalse(expected.isEmpty,
                               "[\(scenario.name), \(type) join] client oracle returned no rows",
                               file: file, line: line)
                XCTAssertEqual(try builderRows(left, right, scenario, type: type), expected,
                               "[\(scenario.name), \(type) join] QueryBuilder rows differ from BlazeDBClient.join",
                               file: file, line: line)
            }
        }
    }

    /// Rows from `BlazeDBClient.join`, as a sorted multiset of "left + right" labels.
    private func clientRows(
        _ left: BlazeDBClient,
        _ right: BlazeDBClient,
        _ scenario: Scenario,
        type: JoinType
    ) throws -> [String] {
        canonical(try left.join(with: right, on: scenario.foreignKey, equals: scenario.primaryKey, type: type))
    }

    /// Rows from `QueryBuilder.join(...).execute()`, as a sorted multiset of "left + right" labels.
    private func builderRows(
        _ left: BlazeDBClient,
        _ right: BlazeDBClient,
        _ scenario: Scenario,
        type: JoinType
    ) throws -> [String] {
        let result = try left.query()
            .join(right.collection, on: scenario.foreignKey, equals: scenario.primaryKey, type: type)
            .execute()
        return canonical(try result.joined)
    }

    /// Order-insensitive form of a join result; a missing side reads "(none)".
    private func canonical(_ rows: [JoinedRecord]) -> [String] {
        rows.map { row in
            let leftLabel = row.left.storage["label"]?.stringValue ?? "(none)"
            let rightLabel = row.right?.storage["label"]?.stringValue ?? "(none)"
            return "\(leftLabel) + \(rightLabel)"
        }.sorted()
    }

    // MARK: - Fixtures

    private func rightID(_ label: String, in scenario: Scenario) throws -> UUID {
        let row = scenario.right.first { $0.storage["label"]?.stringValue == label }
        return try XCTUnwrap(row?.storage["id"]?.uuidValue, "no right row labelled \(label)")
    }

    private func post(_ label: String, authorId: BlazeDocumentField? = nil, authorEmail: String? = nil) -> BlazeDataRecord {
        var storage: [String: BlazeDocumentField] = ["label": .string(label)]
        if let authorId { storage["authorId"] = authorId }
        if let authorEmail { storage["authorEmail"] = .string(authorEmail) }
        return BlazeDataRecord(storage)
    }

    private func person(_ label: String, id: UUID, email: String? = nil) -> BlazeDataRecord {
        var storage: [String: BlazeDocumentField] = ["label": .string(label), "id": .uuid(id)]
        if let email { storage["email"] = .string(email) }
        return BlazeDataRecord(storage)
    }

    /// Opens a fresh left and right database seeded with `scenario`, runs `body`, then closes both.
    private func withDatabases(
        _ scenario: Scenario,
        _ body: (BlazeDBClient, BlazeDBClient, Scenario) throws -> Void
    ) throws {
        let id = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
        let leftURL = directory.appendingPathComponent("QueryBuilderJoinParity-L-\(id).blazedb")
        let rightURL = directory.appendingPathComponent("QueryBuilderJoinParity-R-\(id).blazedb")
        databaseURLs.append(contentsOf: [leftURL, rightURL])

        let left = try BlazeDBClient(name: databaseName, fileURL: leftURL, password: password)
        let right = try BlazeDBClient(name: databaseName, fileURL: rightURL, password: password)
        defer {
            try? left.close()
            try? right.close()
        }
        try seed(left, with: scenario.left, softDeleting: scenario.softDeletedLabels)
        try seed(right, with: scenario.right, softDeleting: scenario.softDeletedLabels)
        try body(left, right, scenario)
    }

    private func seed(_ database: BlazeDBClient, with records: [BlazeDataRecord], softDeleting labels: Set<String>) throws {
        for record in records {
            let id = try database.insert(record)
            if let label = record.storage["label"]?.stringValue, labels.contains(label) {
                try database.softDelete(id: id)
            }
        }
    }

    private func databaseArtifacts(for url: URL) -> [URL] {
        let base = url.deletingPathExtension()
        return [url, base.appendingPathExtension("meta"), base.appendingPathExtension("salt"), base.appendingPathExtension("wal")]
    }
}
