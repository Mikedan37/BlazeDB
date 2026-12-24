# BlazeDB Examples

Runnable examples from basic to advanced. Prefer the curated order below for onboarding. Support-state labels match the [documentation index](../Docs/README.md).

---

## Start Here (recommended order)

| Order | Example | What you learn | Run command |
|-------|---------|----------------|-------------|
| 1 | [HelloBlazeDB](HelloBlazeDB/) | Canonical `open → put → get → query → close → reopen` | `swift run HelloBlazeDB` |
| 2 | [CorePathSmoke](CorePathSmoke/) | Portable core path (`BLAZEDB_LINUX_CORE`) | `swift run CorePathSmoke` |
| 3 | [MVVMPattern](MVVMPattern/) | Repository + ViewModel without SwiftUI | `swift run MVVMPattern` |
| 4 | [BasicExample](BasicExample/) | CRUD operations | `swift run BasicExample` |
| 5 | [ReferenceConsumer](ReferenceConsumer/) | Lifecycle example | `swift run ReferenceConsumer` |
| 6 | [StartHere](StartHere/) | The samples in the README, word for word | `swift run StartHere` |
| 7 | [ReadmeSamples](ReadmeSamples/) | More documented patterns, run by CI | `swift run ReadmeSamples` |

---

## A finished app

| Example | What it shows | How to run it |
|---------|---------------|---------------|
| [Journal](JournalApp/README.md) | A SwiftUI app with an encrypted database: password in the Keychain, live list, search, filter, add, change and delete, and a database that does not open | Open `JournalApp/JournalApp.xcodeproj` in Xcode and press Run |

---

## Embeddable C ABI

| Example | What you learn |
|---------|----------------|
| [C/hello_blazedb.c](C/hello_blazedb.c) | Stable C ABI: open → put → get → free → delete → close |
| [Go/hello_blazedb.go](Go/hello_blazedb.go) | cgo smoke: job-queue-shaped byte-KV via `BlazeDBC` |
| [Go/README.md](Go/README.md) | Build steps and planned module layout |

See [C/README.md](C/README.md) for link flags after `swift build -c release --product BlazeDBC`.

---

## Application-shaped samples (not production deployments)

These Swift files illustrate how a real app might structure models and RLS; they are **examples**, not shipped products or endorsements.

| File | What it demonstrates |
|------|----------------------|
| [AshPileExample.swift](AshPileExample.swift) | Multi-tenant bug tracker sketch with `SecurityContext` and RLS |
| [AshPileWithRLS.swift](AshPileWithRLS.swift) | RLS policy patterns on typed stores |

Run from a unit test target or adapt into your app; there is no standalone `swift run AshPile` product today.

---

## All examples by support state

Labels used below:

| Label | Meaning |
|-------|---------|
| **Default** | Safe for normal OSS onboarding |
| **Advanced** | Core-supported, not first-day reading |
| **Conditional** | Build- or platform-gated |
| **Deferred** | Design or non-default packaging (sync / discovery style) |
| **Experimental** | Under development; confirm against current release notes |

### Default (shipped path)
| File | Description |
|------|-------------|
| `HelloBlazeDB/main.swift` | Minimal default API path (`open`, `put`, `get`, `query`, `close`, reopen) |
| `CorePathSmoke/main.swift` | Portable core-path smoke test (Linux/Android compile mode; runs on host) |
| `BasicExample/main.swift` | Core CRUD operations |
| `QuickStart.swift` | Minimal typed working example |
| `BasicUsageExample.swift` | Common embedded usage patterns |
| `KeyPathQueriesExample.swift` | Type-safe queries with key paths |
| `QueryBuilderExample.swift` | Raw/fluent query usage |
| `MonitorDatabases.swift` | Inspection / health-oriented operations |
| `ReferenceConsumer/main.swift` | Production lifecycle example |

### Advanced (core-supported)
| File | Description |
|------|-------------|
| `MigrationExamples.swift` | Schema migration workflow |
| `DynamicSchemaExample.swift` | Schemaless + evolving fields |
| `CodableExample.swift` | Codable model storage |
| `TypeSafeModels.swift` | Type-safe model patterns |
| `TypeSafeUsageExample.swift` | Type-safe API usage |
| `EventTriggersExample.swift` | Trigger-style hooks |
| `LazyDecodingExample.swift` | Lazy field loading |
| `DataSeedingExample.swift` | Test/seed data generation |
| `PrettyPrintExample.swift` | Debug formatting and inspection |

### Conditional (build- or platform-gated)
| File | Description |
|------|-------------|
| `TelemetryBasicExample.swift` | Telemetry API walkthrough; full telemetry packaging is not default OSS |
| `VectorIndexExample.swift` | Advanced indexing with platform/build caveats |
| `SwiftUIExample.swift` | SwiftUI integration with `@BlazeQuery` / `@BlazeQueryTyped` |
| `VaporServer/main.swift` | Optional server integration sample |

### Deferred (not default product path)
| File | Description |
|------|-------------|
| `SyncExample_*.swift` | Sync/distributed examples; deferred from default OSS runtime packaging |

See `SYNC_EXAMPLES_INDEX.md` for sync design docs and caveats.

### Experimental
| File | Description |
|------|-------------|
| `RLSExample.swift` | Row-level security samples; confirm availability against current release notes |
| `AshPileWithRLS.swift` | RLS app pattern sample |
| `AshPileExample.swift`, `AshPileDebugMenu.swift` | Companion app / experimental workflows |

---

## How to Run

**Executable examples** (in Package.swift):
```bash
swift run HelloBlazeDB
swift run BasicExample
swift run ReferenceConsumer
```

**Single-file examples:**
```bash
# Copy into your project or run with swift-sh
swift Examples/QuickStart.swift
```

---

## Adding Examples to Your Project

1. Copy the example file to your project
2. Add `import BlazeDB` at the top
3. Ensure your target depends on `BlazeDB`

---

## Need Help?

- [Getting Started Guide](../Docs/GettingStarted/README.md) - 5-minute setup
- [Complete Reference](../Docs/GettingStarted/HOW_TO_USE_BLAZEDB.md) - Full usage guide
- [Developer Guide](../Docs/DEVELOPER_GUIDE.md) - API reference
