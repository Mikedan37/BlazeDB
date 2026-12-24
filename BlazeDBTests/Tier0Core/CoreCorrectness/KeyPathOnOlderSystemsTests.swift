import Foundation
import XCTest
#if canImport(BlazeDBCore)
@testable import BlazeDBCore
#else
@testable import BlazeDB
#endif

/// Before macOS 13.3, iOS 16.4, tvOS 16.4 and watchOS 9.4 a key path does not give the name of its
/// property. These tests take that path on every system.
final class KeyPathOnOlderSystemsTests: XCTestCase {
    private enum Status: String, Codable { case open, done }
    private struct Place: Codable { var street: String; var zip: String }

    private struct Job: BlazeStorable {
        var urgent: Bool
        var id = UUID()
        var title: String
        var small: Int8
        var note: String?
        var priority: Int
        var estimate: Int?
        var score: Double
        var status: Status
        var flag: Bool?
        var due: Date?
        var tags: [String]
        var counts: [String: Int]
        var place: Place
        var link: URL?
        var blob: Data
        var owner: UUID

        static let limit = 3
        var label: String { title + "!" }
    }

    private final class Reference: BlazeStorable {
        var id = UUID()
        var title = ""
    }

    private func job(_ i: Int) -> Job {
        let odd = i % 2 == 1
        return Job(
            urgent: odd, title: "job \(i % 4)", small: Int8(i), note: odd ? "note \(i)" : nil, priority: i % 5,
            estimate: odd ? i : nil, score: Double(i) / 2, status: odd ? .open : .done, flag: odd ? true : nil,
            due: odd ? Date(timeIntervalSince1970: Double(i) * 86_400) : nil, tags: odd ? ["a"] : [], counts: odd ? ["a": 1] : [:],
            place: Place(street: "s", zip: "z"), link: odd ? URL(string: "https://example.com") : nil, blob: Data([1]), owner: UUID()
        )
    }

    override func setUp() { KeyPathDescriptions.ignoredForTests = true }
    override func tearDown() { KeyPathDescriptions.ignoredForTests = false }

    private func names<Model, Value>(_ keyPath: KeyPath<Model, Value>, _ example: Model) -> (older: String?, current: String?) {
        KeyPathDescriptions.ignoredForTests = true
        let older = StoredProperty(keyPath).name(example: { example })
        KeyPathDescriptions.ignoredForTests = false
        defer { KeyPathDescriptions.ignoredForTests = true }
        return (older, StoredProperty(keyPath).name(example: { nil }))
    }

    func testNamesAreTheSameAsOnCurrentSystems() {
        for value in [job(0), job(1)] {
            func check<Value>(_ keyPath: KeyPath<Job, Value>, _ expected: String) {
                let (older, current) = names(keyPath, value)
                XCTAssertEqual(older, expected)
                XCTAssertEqual(current, expected)
            }
            check(\.urgent, "urgent"); check(\.id, "id"); check(\.title, "title"); check(\.small, "small")
            check(\.note, "note"); check(\.priority, "priority"); check(\.estimate, "estimate"); check(\.score, "score")
            check(\.status, "status"); check(\.flag, "flag"); check(\.due, "due"); check(\.tags, "tags")
            check(\.counts, "counts"); check(\.place, "place"); check(\.link, "link"); check(\.blob, "blob"); check(\.owner, "owner")
        }
    }

    /// No name is better than a wrong one: the first field of `place` lies where `place` does.
    func testNoNameIsGuessed() {
        XCTAssertNil(names(\Job.label, job(1)).older)
        XCTAssertNil(names(\Job.place.street, job(1)).older)
        XCTAssertNil(names(\Job.place.zip, job(1)).older)
        XCTAssertNil(names(\Reference.title, Reference()).older)
        XCTAssertNil(StoredProperty(\Job.title).name(example: { nil }))
    }

    func testTheNameIsLookedUpAgainUntilThereIsAnExample() {
        let property = StoredProperty(\Job.title)
        XCTAssertNil(property.name(example: { nil }))
        XCTAssertEqual(property.name(example: { self.job(1) }), "title")
        XCTAssertEqual(property.name(example: { XCTFail("the name is known"); return nil }), "title")
    }

    func testQueriesFindTheSameAsOnCurrentSystems() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("older-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try BlazeDBClient(name: "older", fileURL: dir.appendingPathComponent("older.blazedb"), password: "Older-Systems-2026!")
        defer { try? db.close() }

        // Built before there is any row to take the name from.
        let early = db.query(Job.self).where(\.title, equals: "job 1").orderBy(\.priority)
        _ = try db.insert(BlazeDataRecord(["title": .string("job 1"), "priority": .int(9)])) // not a Job
        let jobs = (0..<20).map(job)
        for job in jobs { try db.put(job) }
        let owner = jobs[3].owner
        let day = Date(timeIntervalSince1970: 7 * 86_400)

        func results() throws -> [[UUID]] {
            func ids(_ change: (TypeSafeQueryBuilder<Job>) -> TypeSafeQueryBuilder<Job>) throws -> [UUID] {
                try change(db.query(Job.self)).orderBy(\.score, descending: true).all().map(\.id)
            }
            return [
                try ids { $0.where(\.title, equals: "job 1") },
                try ids { $0.where(\.urgent, equals: true) },
                try ids { $0.where(\.owner, equals: owner) },
                try ids { $0.where(\.title, notEquals: "job 1") },
                try ids { $0.where(\.priority, greaterThan: 2) },
                try ids { $0.where(\.score, lessThan: 4.5) },
                try ids { $0.where(\.priority, greaterThanOrEqual: 3) },
                try ids { $0.where(\.score, lessThanOrEqual: 4.5) },
                try ids { $0.where(\.title, contains: "2") },
                try ids { $0.where(\.note, contains: "note 1") },
                try ids { $0.where(\.priority, in: [1, 4]) },
                try ids { $0.whereNil(\.due) },
                try ids { $0.whereNotNil(\.estimate) },
                try ids { $0.filter { ($0.due ?? .distantPast) > day }.limit(3).offset(1) },
            ]
        }
        let older = try results()
        KeyPathDescriptions.ignoredForTests = false
        let current = try results()
        KeyPathDescriptions.ignoredForTests = true
        for (index, pair) in zip(older, current).enumerated() {
            XCTAssertEqual(pair.0, pair.1, "query \(index)")
            XCTAssertFalse(pair.0.isEmpty, "query \(index) should find something")
            XCTAssertLessThan(pair.0.count, 20, "query \(index) should leave something out")
        }

        XCTAssertEqual(try early.all().map(\.priority), [0, 1, 2, 3, 4], "a query built while the database was empty")
        let points = try db.graph(Job.self).x(\.title).y(.count).toPoints()
        XCTAssertTrue(points.contains { $0.x as? String == "job 2" && $0.y as? Int == 5 }, "\(points)")
    }
}
