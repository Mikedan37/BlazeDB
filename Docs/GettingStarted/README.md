# Getting Started with BlazeDB

## Your First 5 Minutes


| Step | What to Do                                    | Time  |
| ---- | --------------------------------------------- | ----- |
| 1    | [Install BlazeDB](#step-1-install)            | 1 min |
| 2    | [Run the example](#step-2-run-example)        | 1 min |
| 3    | [Copy the starter code](#step-3-starter-code) | 2 min |
| 4    | [Learn the basics](#step-4-learn-basics)      | 5 min |


---

## Step 1: Install

You need Swift 6.1 (Xcode 16.3) and macOS 15 or iOS 15. In your `Package.swift`, the `platforms` line is needed. Without it the build stops with "requires minimum platform version".

```swift
// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MyApp",
    platforms: [.macOS(.v15), .iOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/Mikedan37/BlazeDB.git", from: "2.8.2")
    ],
    targets: [
        .executableTarget(name: "MyApp", dependencies: ["BlazeDB"])
    ]
)
```

Or in Xcode: **File > Add Package Dependencies** > paste the URL. When Xcode lists the products, add only **BlazeDB** to your app.

---

## Step 2: Run Example

```bash
git clone https://github.com/Mikedan37/BlazeDB.git
cd BlazeDB
swift run HelloBlazeDB
```

If you see `Success (persisted across reopen)`, BlazeDB is working.

---

## Step 3: Starter Code

Paste this into the `main.swift` of a command-line tool. It is the same code as in the [README](../../README.md#start-here-new-users), and CI runs it.

```swift
import Foundation
import BlazeDB

struct Note: BlazeStorable {
    var id = UUID()
    var title: String
    var body: String
}

// Creates the encrypted file on first use. A password needs 12 or more characters
// with upper and lower case letters and a number.
let db = try BlazeDB.open(name: "demo", password: "Example-Passw0rd")

var note = Note(title: "Groceries", body: "Milk")
try db.put(note)                                  // save

note.body = "Milk and eggs"
try db.put(note)                                  // update: same id, new content

let groceries: [Note] = try db.query("note")      // find: the type name in lower case
    .where("title", equals: "Groceries")
    .all()
print(groceries.map(\.body))

let same: Note? = try db.get("note:\(note.id)")   // load one by id
print(same?.body ?? "not found")

try db.delete(note)                               // remove
try db.close()
```

**That's it.** You have a working, encrypted, crash-safe database with type-safe models.

For SwiftUI, continue with [SWIFTUI_DATABASE_PATTERNS.md](SWIFTUI_DATABASE_PATTERNS.md).

---

## Step 4: Learn Basics

### Product Scope Note

This guide focuses on the **default shipped embedded core**.  
Distributed sync/server/discovery and full telemetry behavior are conditional/deferred surfaces and are not part of the default OSS onboarding path.

### API Tiers

All of them work on the same database, so you can mix them:


| Tier                            | Protocol                                                          | Best for                                                    |
| ------------------------------- | ----------------------------------------------------------------- | ----------------------------------------------------------- |
| **Default API (recommended)**   | `db.put(model)` / `db.get("note:<uuid>")` / `db.query("note")`    | Most apps                                                   |
| **Typed API**                   | `db.fetch(T.self, id:)` / `db.query(T.self)` with key paths       | Queries checked by the compiler. Read the notes below first |
| **TypedStore (secondary)**      | `db.typed(T.self)` → scoped handle                                | View models, service layers that want a bound store         |
| **Raw explicit (advanced)**     | `BlazeDataRecord`                                                 | Dynamic schemas, migration scripts, schemaless exploration  |
| **Manual mapping**              | `BlazeDocument`                                                   | Custom serialization, non-Codable types, full field control |


### Default API (recommended)

Each model type has a namespace, its name in lower case (`Note` is `"note"`, `TodoItem` is `"todoitem"`). Use it to load and to query, as in the starter code. More conditions go into the same call chain:

```swift
let urgent: [Todo] = try db.query("todo")
    .where("priority", greaterThan: 7)
    .all()
```

`put` adds the record, or replaces the one with the same id. `insert` and `update` are there too, for when you want an error if the record already exists or is missing.

### Typed API

The same with key paths, so the compiler checks the field names:

```swift
struct Todo: BlazeStorable {
    var id = UUID()
    var title: String
    var priority: Int
    var done = false
}

let same = try db.fetch(Todo.self, id: todo.id)
let urgent = try db.query(Todo.self)
    .where(\.priority, greaterThan: 7)
    .orderBy(\.title)
    .all()
```

Know these limits first:

- **In 2.8.2, use it only when the database holds one model type.** Typed reads, and the SwiftUI lists, also return records of another type when all its fields match, for example a `Tag` as a `Folder` when both have only a name. Saving such a value replaces the other record. The default API does not have this problem, and the next release fixes it.
- **In 2.8.2, comparisons of dates find nothing**, as in `.where(\.due, greaterThan: date)`. The next release fixes this too.
- **In 2.8.2, key paths need iOS and tvOS 16.4 or watchOS 9.4.** On older systems such a query finds nothing. Use the default API there. The next release fixes this as well.

### SwiftUI (default path)

For **most** SwiftUI apps: **`BlazeStorable`** models, **`.blazeDBEnvironment(_)`** once at the root, **`@BlazeStorableQuery(kind:)`** for lists, **`@Environment(\.blazeDBClient)`** for writes. **`@BlazeQuery`** is **only** for **`BlazeDocument`** (manual **`BlazeDataRecord`** mapping). **`@BlazeDataQuery`** is for raw rows (advanced). Wrappers refresh from change notifications. Start at [SWIFTUI_DATABASE_PATTERNS.md](SWIFTUI_DATABASE_PATTERNS.md) and [SWIFTUI_INTEGRATION.md](../Guides/SWIFTUI_INTEGRATION.md).

### Raw Explicit API (Advanced)

```swift
let record = BlazeDataRecord([
    "name": .string("Alice"),
    "age": .int(30),
    "active": .bool(true)
])
let id = try db.insert(record)

let results = try db.query()
    .where("active", equals: .bool(true))
    .execute()
    .records
```

### Manual Mapping API (Advanced)

Use when you need full control over how fields map to/from storage:

```swift
struct Bug: BlazeDocument {
    var id: UUID
    var title: String
    // ...
    func toStorage() throws -> BlazeDataRecord { /* custom mapping */ }
    init(from storage: BlazeDataRecord) throws { /* custom mapping */ }
}
```

---

## Where to keep the password

A database cannot be opened without its password, and nobody can recover it. So do not ask people to invent one, and do not write it in your source code. Create a random one on first launch and keep it in the Keychain:

```swift
import Foundation
import Security

enum DatabasePassword {
    struct KeychainError: Error { let status: OSStatus }

    /// Returns the password stored in the Keychain. The first time, it creates a random one and stores it.
    static func loadOrCreate(account: String = "blazedb") throws -> String {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Bundle.main.bundleIdentifier ?? "BlazeDB",
            kSecAttrAccount as String: account,
        ]

        var search = item
        search[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &found)
        if status == errSecSuccess, let data = found as? Data, let password = String(data: data, encoding: .utf8) {
            return password
        }
        // After any other error, such as a locked device, stop here. A new password could not open the existing file.
        guard status == errSecItemNotFound else { throw KeychainError(status: status) }

        let password = makePassword()
        var new = item
        new[kSecValueData as String] = Data(password.utf8)
        new[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(new as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
        return password
    }

    /// Two random UUIDs, and an ending with every kind of character BlazeDB asks for.
    static func makePassword() -> String {
        UUID().uuidString + UUID().uuidString + "aA1!"
    }
}
```

```swift
let db = try BlazeDB.open(name: "myapp", password: DatabasePassword.loadOrCreate())
```

- On iPhone, iPad, Apple Watch and Apple TV the password stays on the device. iCloud Keychain does not sync it, and a backup restored to a new device brings the database file but not the password. The helper then creates a new password, and opening the old file fails. Show that to the user and offer to start over. If people must be able to move their data, give them an export, or keep a copy of the password somewhere safe.
- On a Mac the entry is in the login keychain, which backups and a move to another Mac can include.
- A Keychain entry can outlive the app. After a reinstall the app finds the old password and uses it for a new, empty database, which works.
- On a Linux server, read the password from the environment or from your secret store.

---

## Where Is My Data Stored?


| Platform | Location                                              |
| -------- | ----------------------------------------------------- |
| macOS    | `~/Library/Application Support/BlazeDB/myapp.blazedb` |
| Linux    | `~/.local/share/blazedb/myapp.blazedb`                |
| iOS      | `<Sandbox>/Library/Application Support/BlazeDB/myapp.blazedb` |

Canonical paths, telemetry defaults, and migration notes: **[DEFAULT_STORAGE_PATHS.md](DEFAULT_STORAGE_PATHS.md)**.


---

## Next Steps


| Guide                                                | What You'll Learn                                  |
| ---------------------------------------------------- | -------------------------------------------------- |
| [SWIFTUI_DATABASE_PATTERNS.md](SWIFTUI_DATABASE_PATTERNS.md) | How to pass and use `BlazeDBClient` cleanly in SwiftUI |
| [KMM_GETTING_STARTED.md](KMM_GETTING_STARTED.md) | Kotlin Multiplatform + Compose (Android/iOS shared Kotlin) |
| [SWIFTUI_FACADE_MIGRATION.md](SWIFTUI_FACADE_MIGRATION.md) | Renaming `@BlazeQuery` / `@BlazeQueryTyped` after the typed-default facade update |
| [HOW_TO_USE_BLAZEDB.md](HOW_TO_USE_BLAZEDB.md)       | Complete guide: migrations, backups, health checks |
| [Examples](../../Examples/)                          | Working code for common patterns                   |
| [LINUX_GETTING_STARTED.md](LINUX_GETTING_STARTED.md) | Linux-specific setup                               |


### Advanced / Conditional Discovery

- Advanced core-supported paths: migrations, schema validation, indexing, raw/manual APIs
- Conditional/deferred paths: distributed sync/server/discovery, full telemetry manager behavior, and row-level security policy surfaces (currently internal/under-development for full CRUD enforcement)

---

## Common Questions

**Do I need a schema?**
No. BlazeDB is schemaless. Each record can have different fields. Use `BlazeStorable` for compile-time type safety without runtime schema setup.

**Can I add a property to a model later?**
Yes, but make it optional (`var isPinned: Bool?`), or write an `init(from:)` that uses `decodeIfPresent`. A default value alone is not enough: Swift's generated decoder still expects the field, so records saved before the change would be missing from lists and queries. They stay in the file.

**Is my data encrypted?**
Yes, by default. AES-256-GCM encryption is enabled automatically.

**What happens if my app crashes?**
Committed data survives. BlazeDB uses write-ahead logging for crash safety.

**Can I use this with SwiftUI?**
Yes. Default: **`BlazeStorable`** + **`@BlazeStorableQuery`** + **`.blazeDBEnvironment`** (see [SWIFTUI_DATABASE_PATTERNS.md](SWIFTUI_DATABASE_PATTERNS.md)). `Examples/SwiftUIExample.swift` focuses on **`@BlazeDataQuery`** (raw rows) and similar patterns; it is **not** the minimal default app shape.

**Can I use this with Vapor?**
Yes. See [HOW_TO_USE_BLAZEDB.md](HOW_TO_USE_BLAZEDB.md#8-using-blazedb-in-a-server-vapor-example).

**What about nested Codable types?**
Nested structs are stored as serialized JSON strings. They round-trip correctly, but nested fields are not individually queryable via KeyPath filters. Flatten fields you need to query.