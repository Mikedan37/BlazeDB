# BlazeDB

**An encrypted database that runs inside your Swift app.** Save `Codable` structs to a local file, query them in plain Swift, and let your SwiftUI lists update themselves. There is no server to run and no SQL to write.

> [!WARNING]
> **BlazeDB 2.8.2 can lose or change stored data in normal use.** Read the [data integrity advisory](https://github.com/Mikedan37/BlazeDB/issues/695) for what is affected and what to do now.

[![CI](https://github.com/Mikedan37/BlazeDB/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Mikedan37/BlazeDB/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Mikedan37/BlazeDB?color=green)](RELEASE.md)
[![Platforms that build on the Swift Package Index](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FMikedan37%2FBlazeDB%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/Mikedan37/BlazeDB/builds)
[![Swift versions that build on the Swift Package Index](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FMikedan37%2FBlazeDB%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/Mikedan37/BlazeDB/builds)
[![License](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

<a id="start-here-new-users"></a>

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

CI compiles and runs exactly this code. To try it yourself, paste it into the `main.swift` of a command-line tool.

## Why BlazeDB

- **Encryption is the default.** Records are stored in AES-256-GCM encrypted pages, and every database needs a password.
- **Plain Swift.** Your structs are the schema. No SQL, no code generation, no separate model file.
- **Live SwiftUI lists.** A property wrapper keeps a view in step with the data.
- **Built for crashes.** Committed changes go through a write-ahead log and are recovered at the next open ([what is guaranteed](Docs/Status/DURABILITY_MODE_SUPPORT.md)).
- **Transactions.** Group changes and commit or roll back all of them ([guide](Docs/DEVELOPER_GUIDE.md#transactions)).
- **A command-line tool.** `blazedb` opens the same files once your app is closed, so you can look at your data and edit it ([CLI](Docs/Tools/BLAZESHELL_DOCUMENTATION.md)).

## Where it is used

| Project | What it keeps in BlazeDB | Runs on |
|---------|--------------------------|---------|
| [Seeker for iPhone](https://www.seekerscore.com/iphone) (TestFlight beta) | Resumes, the profile and saved jobs | iPhone |
| [Blaze](https://github.com/Mikedan37/blaze-releases), a coding agent for the terminal | The agent's memory | Mac |
| [Blaze Radar](https://github.com/Mikedan37/blaze-radar), a shared board for AI coding agents | The board of each repository. One background service owns the file | Mac |
| [daemon-inspector](https://github.com/Mikedan37/daemon-inspector), which watches background programs | Snapshots over time | Mac |
| A job runner written in Go, through the [C interface](Docs/Architecture/C_ABI_BYTE_KV.md) ([small public example](Examples/Go/README.md)) | Queued jobs, results and history. After a restart it continues with the jobs that were still queued | Linux server or Raspberry Pi, Mac |

These are all by the author of BlazeDB. More about them: [Real-world usage](Docs/Adoption/REAL_WORLD_USAGE.md). Do you use BlazeDB too? [Open an issue](https://github.com/Mikedan37/BlazeDB/issues/new/choose) and we will add you.

## What you can rely on

- **Committed data survives a crash.** Tests stop the process in the middle of writing, open the database again and check that every committed record is there ([details and limits](Docs/Status/DURABILITY_MODE_SUPPORT.md)).
- **Your files keep opening.** Tests open database files that earlier versions wrote.
- **Your code keeps compiling.** The stable part of the API does not change in breaking ways within 2.x ([which part that is](Docs/API_STABILITY.md)).
- **No surprises about limits.** What BlazeDB cannot do is written down, see [Is it a fit?](#is-it-a-fit)

**How it is tested**

| When | What |
|------|------|
| Every change | More than 600 tests on macOS and Linux. Builds for iOS, watchOS, tvOS, visionOS and Android, and a short open, save and query test in the iOS Simulator and an Android emulator |
| Every night | About 1,000 more tests, and a run that looks for threading bugs |
| Every week | Crash, stress and large-data tests |
| Every release | The [Swift Package Index](https://swiftpackageindex.com/Mikedan37/BlazeDB), an independent service, builds BlazeDB for every Apple platform, Linux, Android and WebAssembly, each with several Swift versions. [All results and logs](https://swiftpackageindex.com/Mikedan37/BlazeDB/builds), including the builds that fail |

<a id="try-blazedb-from-this-repo"></a>
<a id="add-blazedb-to-your-app"></a>

## Install

| | Minimum |
|---|---|
| Swift | 6.1 (Xcode 16.3) |
| iOS, iPadOS, tvOS | 15, the oldest that the current Xcode can build for |
| macOS | 15 (12 from the next release) |
| watchOS | 8 |
| visionOS | 1, without the SwiftUI part for now |
| Linux | a distribution with a Swift 6.1 toolchain |

**Xcode:** choose **File → Add Package Dependencies** and paste `https://github.com/Mikedan37/BlazeDB.git`. When Xcode lists the products, add only **BlazeDB** to your app.

**Swift package:** the `platforms` line is needed. Without it the build stops with "requires minimum platform version".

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

**Just looking?** Run the demo from a clone. It saves a few notes, closes the file, opens it again and prints `Success (persisted across reopen)`.

```bash
git clone https://github.com/Mikedan37/BlazeDB.git
cd BlazeDB
swift run HelloBlazeDB
```

## SwiftUI

Put the `Note` struct from above in a file of its own. This list updates by itself when a note is added, changed or deleted:

```swift
import SwiftUI
import BlazeDB

struct NotesView: View {
    @Environment(\.blazeDBClient) private var db
    @BlazeStorableQuery(kind: Note.self) private var notes: [Note]

    var body: some View {
        List {
            Button("Add a note") {
                _ = try? db?.put(Note(title: "New note", body: ""))
            }
            ForEach(notes) { note in
                Text(note.title)
            }
        }
    }
}
```

Open the database once, in the app, and hand it to your views:

```swift
import SwiftUI
import BlazeDB

@main
struct NotesApp: App {
    private let database = Result {
        try BlazeDB.open(name: "notes", password: DatabasePassword.loadOrCreate())
    }

    var body: some Scene {
        WindowGroup {
            switch database {
            case .success(let db):
                NotesView().blazeDBEnvironment(db)
            case .failure(let error):
                Text("Could not open your notes: \(error.localizedDescription)")
            }
        }
    }
}
```

`DatabasePassword` is the [Keychain helper](Docs/GettingStarted/README.md#where-to-keep-the-password) from the next section. Handle a failed open in a real app, as above. It happens, for example, when a backup is restored to a new phone, because the password stays on the old one.

Several model types in one database? Read [this note about 2.8.2](Docs/GettingStarted/README.md#typed-api) first. More: [SwiftUI database patterns](Docs/GettingStarted/SWIFTUI_DATABASE_PATTERNS.md).

## Where to keep the password

Do not put the real password in your source code. In an app, create a random one on first launch and store it in the Keychain: [ready-made code](Docs/GettingStarted/README.md#where-to-keep-the-password). If the password is lost, the data cannot be read again, not even by you. [How keys are derived](Docs/Status/KEY_MANAGEMENT_AND_COMPATIBILITY.md).

<a id="is-it-a-fit"></a>
<a id="do-not-use-blazedb-when-you-need"></a>
<a id="hard-nos"></a>

## Is it a fit?

| Good fit | Better with something else |
|----------|-------------------------|
| Notes, tasks, journals, offline catalogs and other structured data on the device | SQL, reporting or heavy analytics: SQLite or GRDB |
| Data that should be encrypted without extra setup | The fastest possible inserts with no encryption: SQLite |
| One app or one service that owns the file | Several processes writing to the same file |
| Data that stays on one device | Built-in sync between devices, or a hosted database |

Side by side with the alternatives: [Why not SQLite?](Docs/GettingStarted/WHY_NOT_SQLITE.md) and [Compare embedded storage for Swift](Docs/GettingStarted/COMPARE_EMBEDDED_SWIFT_STORAGE.md).

**Good to know before you commit**

- One process owns a database file at a time. A second one is refused ([why](Docs/Guarantees/WHY_SINGLE_WRITER.md)).
- The database engine is tested on macOS and Linux for every change. iOS, watchOS, tvOS and visionOS are compiled for every change, but the full test suite does not run on them. Android is [experimental](Docs/android-status.md), and WebAssembly is not supported. Details: [Compatibility](Docs/COMPATIBILITY.md).
- BlazeDB is young, and there has been no independent security audit yet. See [Support and limitations](Docs/Support/SUPPORT_AND_LIMITATIONS.md).

## Learn more

| If you want to… | Go to |
|-----------------|------------|
| Learn the basics step by step | [Getting Started](Docs/GettingStarted/README.md) |
| Build a SwiftUI app | [SwiftUI database patterns](Docs/GettingStarted/SWIFTUI_DATABASE_PATTERNS.md) |
| Look up a method | [API reference](Docs/API/API_REFERENCE.md) |
| Run more examples | [Examples](Examples/README.md) |
| Use it from C or Go | [C interface](Docs/Architecture/C_ABI_BYTE_KV.md) |
| Understand how it works | [Architecture](Docs/Architecture/README.md) |
| See measured performance | [Honest performance](Docs/Benchmarks/HONEST_PERFORMANCE.md), or run `./bench` (or `./dev bench`) |
| Find anything else | [Documentation index](Docs/README.md) |

## Project

[Release notes](RELEASE.md) · [Changelog](CHANGELOG.md) · [Roadmap](ROADMAP.md) · [Report a security problem](SECURITY.md) · [MIT license](LICENSE)

Contributions are welcome, and small ones too. Start with the [starter tasks](Docs/Contributing/STARTER_TASKS.md) and [CONTRIBUTING.md](CONTRIBUTING.md). Found a bug or got stuck? [Open an issue](https://github.com/Mikedan37/BlazeDB/issues/new/choose).
