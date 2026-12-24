# README sample verification

Canonical mapping between [README.md](../../README.md) and executable verification.  
**Maintainers:** update this file whenever README samples or harness functions change.

## Documentation verification model

| Level | What it checks | How it runs |
|-------|----------------|-------------|
| **L1 — Quickstart** | Path A: clone → `swift run HelloBlazeDB` | `./Scripts/verify-readme-quickstart.sh` |
| **L2 — Public API** | Core CRUD, query, transactions, export, etc. | `BlazeDB_Tier0` → `PublicAPIVerificationTests` |
| **L3 — README samples** | The README's own code, and more documented patterns | `./Scripts/verify-readme-samples.sh` → `StartHere` and `ReadmeSamples` |

**Goal:** every user-facing workflow that claims to be executable has a verification strategy — not every fenced code block.

L1 and L3 run in the **PR gate** (macOS) and **nightly** README jobs. L2 runs in Tier0 on every PR.

## Status meanings

| Status | Meaning |
|--------|---------|
| **Verified** | Executed or compared in CI via `StartHere`, `ReadmeSamples` or `HelloBlazeDB` |
| **Compile-only** | Compiled but not executed: SwiftUI views and Keychain access |
| **Manual** | Package manifests, install steps, external tooling — verified by human review |
| **Out of scope** | SwiftUI, platform-specific guides, conceptual prose — covered elsewhere or not executable in this harness |

## Contributor rule

If a README change introduces **executable BlazeDB API usage**, either:

1. **Add or update** a matching verification in `main.swift` and a row in the coverage table below, or  
2. **Document here** why the section is intentionally not verified (status **Manual** or **Out of scope**).

Every new example must land in one of those buckets — not an undocumented third state.

## Coverage table

The complete samples in `README.md` and `Docs/GettingStarted/README.md` are the code in [Examples/StartHere](../StartHere), word for word. CI compiles them and runs the first one. Change both together.

| Documented in | Status | Verified by | CI |
|---------------|--------|-------------|-----|
| [README: first sample](../../README.md#start-here-new-users) | Verified | `StartHere` executable, word for word | L3 |
| [README: SwiftUI](../../README.md#swiftui) | Compile-only | `StartHere` target, word for word | L3 |
| [README: Install, `Package.swift`](../../README.md#install) | Verified | Version and platforms compared with `VERSION` and `Package.swift` | L3 |
| [README: Install, clone and run](../../README.md#install) | Verified | `HelloBlazeDB` executable | L1 |
| [Getting Started: password in the Keychain](../../Docs/GettingStarted/README.md#where-to-keep-the-password) | Compile-only | `StartHere` target, word for word | L3 |
| [Getting Started: default API](../../Docs/GettingStarted/README.md#default-api-recommended) | Verified | `verifyStartHere()` | L3 |
| [Getting Started: typed API](../../Docs/GettingStarted/README.md#typed-api) | Verified | `verifyDirectCRUD()` | L3 |
| Minimal note | Verified | `verifyMinimalNote()` | L3 |
| Lists and list items | Verified | `verifyListItems()` | L3 |
| TypedStore | Verified | `verifyTypedStore()` | L3 |
| Raw API | Verified | `verifyRawAPI()` | L3 |
| Opening a database | Verified | `verifyOpening()` | L3 |
| Transactions | Verified | `verifyTransactions()` | L3 |
| Utilities | Verified | `verifyUtilities()` | L3 |

## Run locally

```bash
# All L3 samples (same as CI)
swift run ReadmeSamples

# One section (matches CI failure messages)
swift run ReadmeSamples --only transactions
swift run ReadmeSamples --only start-here

# Compare the documentation with the code that CI runs
./Scripts/check-readme-sample-coverage.sh
```

Valid `--only` keys: `start-here`, `minimal-note`, `list-items`, `direct-crud`, `typed-store`, `raw-api`, `opening`, `transactions`, `utilities`.

## Checklist enforcement

`Scripts/check-readme-sample-coverage.sh` compares the README samples with `Examples/StartHere`, and reads **this file's coverage table**:

- Every **Verified** row with a `verify*()` function → function exists in `main.swift` and is invoked from `main()`.
- Every **Verified** row with `HelloBlazeDB` → executable target exists in `Package.swift`.

Run automatically at the start of `./Scripts/verify-readme-samples.sh`.
