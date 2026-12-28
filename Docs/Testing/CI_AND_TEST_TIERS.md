# CI And Test Tiers

This file is the single source of truth for BlazeDB CI lanes and test-tier intent.

If this file conflicts with other docs, treat this file and `.github/workflows/*.yml` as authoritative.

### Documentation verification (maintainers)

| Level | What | Script / target |
|-------|------|-----------------|
| **L1 — Quickstart** | `swift run HelloBlazeDB` from clean worktree | `./Scripts/verify-readme-quickstart.sh` |
| **L2 — Public API** | Core exported APIs | `BlazeDB_Tier0` → `PublicAPIVerificationTests` |
| **L3 — README samples** | Runnable README Swift patterns | `./Scripts/verify-readme-samples.sh` → `ReadmeSamples` |

Coverage mapping, status classifications (**Verified** / **Manual** / **Out of scope**), and contributor rules: [`Examples/ReadmeSamples/README.md`](../../Examples/ReadmeSamples/README.md). Checklist ↔ harness sync: `./Scripts/check-readme-sample-coverage.sh` (runs before L3 verification).

For **normal PR expectations** (one branch, preflight, validation list, docs, squash merge), see **[CONTRIBUTING.md](../../CONTRIBUTING.md#pr-expectations)**. For **branch naming** and local habits, see `Docs/Guides/WORKFLOW_AND_STYLE_GUIDE.md`.

## CI Lane Snapshot

Use this table for day-to-day expectations.

| Lane | Goal | Trigger | Blocking | Current workflow(s) |
| ---- | ---- | ------- | -------- | ------------------- |
| PR Gate (push / pull request) | Catch obvious breakage quickly | `pull_request`, `push` | Yes | `ci.yml` |
| Nightly Confidence (daily) | Broad daily cross-platform confidence with independent jobs | Daily + manual | Yes | `nightly.yml` |
| Deep Validation (weekly) | **Delta-only** long-tail tiers (not PR/nightly) | Weekly + manual | No | `deep-validation.yml` |
| Full-size tests | Heavy tests at full size, one process per test | Weekly (Sunday 09:00 UTC), pushes to `main` that touch storage, transactions, MVCC or encryption, before a release, manual | Release gate | `full-size.yml` |
| Release Validation & Publish (tags / manual) | Validate tagged releases | `v*` tag + manual | Release-only | `release.yml` |
| Legacy Tag Probe (manual) | Check older tags still build | Manual | No | `tag-probe.yml` |

**Deep validation** uses **`deep-validation.yml`** weekly (Sundays 03:00 UTC) plus manual dispatch. It is **delta-only**: it does **not** repeat Tier0/Tier1/macOS Tier2 strict or Linux Tier0/Tier1/Tier2 core. See [Workflow inventory](#workflow-inventory) for job ids and filters.

### Cadence: PR gate vs nightly vs weekly deep

- **PR (`ci.yml`):** Fast gate on every push/PR — macOS Tier0 + Tier1, README L1/L3, **KMM iOS bridge build + framework link + `iosSimulatorArm64Test`**, Apple platform cross-compile (iOS/watchOS/tvOS/visionOS), Linux Tier0, Android `BlazeDBAndroidBridge` cross-compile + **`:shared:compileDebugKotlinAndroid`** (see workflow file for CLI/build steps).
- **Nightly (`nightly.yml`):** **Bounded** daily confidence — macOS Tier2 strict, clean checkout, README quickstart, Tier0 TSan, Linux Tier1 + Tier2 **core** only. It does **not** own Linux Tier2 extended, Linux Tier3 heavy/perf, macOS Tier3, or Tier1 TSan.
- **Weekly deep (`deep-validation.yml`):** **Delta-only** — runs **only** surfaces not already owned above: macOS Tier3 heavy (+ `RUN_HEAVY_STRESS`) + Tier3 destructive (`./Scripts/run-tier3.sh`), macOS **Tier1** ThreadSanitizer (nightly already runs Tier0 TSan), Linux **`BlazeDB_Tier2_Extended`** + Tier3 heavy/perf. No full-stack re-run of Tier0–Tier2 on a weekly schedule.

### Rollout status

- Completed:
  - PR gate caching and verify-step trim in `ci.yml`
  - Tier1 canonical target naming cleanup (`BlazeDB_Tier1`) in active workflows/scripts/docs
  - `nightly.yml` split into isolated failure-domain jobs
  - Weekly **`deep-validation.yml`** as **delta-only** long-tail lanes (Tier3, Linux extended, Tier1 TSan); redundant `tier1-depth.yml` retired

## CI Philosophy: Tiered, Not Sequential

BlazeDB uses a tiered testing model where tiers represent signal class and runtime cost, **not** promotion order.

- Tiers are classification labels, not execution stages.
- Linux nightly lanes run as independent sibling jobs.
- There is no Linux Tier1 → Tier2 → Tier3 dependency chain.

**Important:** Linux nightly tiers are parallel classification lanes, not staged promotion gates.

This is intentional:

- Tier surfaces validate different behavior classes and do not consume each other's artifacts.
- Sequential staging would add wall-clock without adding correctness.
- Parallel sibling lanes maximize nightly signal by exposing failures across all surfaces in the same run.

Design tradeoff (intentional):

- Favor: broader signal per run + faster critical-path completion.
- Accept: higher runner concurrency consumption versus staged early-exit gating.

In short: the nightly workflow optimizes for coverage visibility and time-to-signal, not strict tier promotion.

## Workflow Inventory

- `.github/workflows/ci.yml`
- Triggers: push and pull_request on `main`, `develop`
- All jobs use **`actions/checkout` with `fetch-depth: 0`** so tags and worktree scripts match a full clone.
- **Primary check (blocking):** `macOS 15 — build, CLI, tests`
- Runner: `macos-15`; **does not** use `swift-actions/setup-swift` — tests run with **Xcode’s** `swift` so XCTest/`XCTestCore` resolves (OSS Swift on macOS does not).
- `actions/cache` on `.build` (keyed by `runner.os`, `Package.swift`, `Package.resolved`)
- `swift build --target BlazeDBCore`, CLI targets (`BlazeDoctor`, `BlazeDump`, `BlazeInfo`)
- `BLAZEDB_TEST_SCOPE=tier0 swift test --filter BlazeDB_Tier0`, then `swift test --filter 'BlazeDB_Tier1\.'` (macOS PR; it builds again, because the first command leaves Tier 1 out). A step that runs no tests fails. **Nightly** adds **Linux** canonical Tier1 plus Tier2 **core** — see `nightly.yml`.
- `./Scripts/verify-readme-quickstart.sh` and `./Scripts/verify-readme-samples.sh` (README `HelloBlazeDB` + all documented Swift samples via `ReadmeSamples`)
- **KMM shared module (`Examples/android/shared`):** `./Scripts/build-kmm-ios-bridge.sh`, then Gradle `:shared:linkDebugFrameworkIosSimulatorArm64` + `:shared:iosSimulatorArm64Test` (runtime `BlazeDB.open` / `put` / `query` on iOS simulator). See [KMM CI (Android + iOS)](#kmm-ci-android--ios).
- `verify-clean-checkout.sh` runs in nightly only. **`verify-readme-quickstart.sh`** and **`verify-readme-samples.sh`** run in the **PR gate** (macOS) and nightly README verification jobs.
- **Secondary (blocking):** `Linux (Swift 6.2) — core + Tier 0`
- Runner: `ubuntu-22.04`
- `actions/cache` on `.build` (same key shape), then `swift build` + CLI targets + `swift test --filter BlazeDB_Tier0`

- **Secondary (blocking):** `Apple platforms — cross-compile BlazeDBCore`
- Runner: `macos-15`; uses **Xcode’s** `swift` (same constraint as the primary macOS job — OSS Swift breaks Apple SDK cross-compilation).
- Runs `./Scripts/ci-apple-cross-compile.sh`: compile-only `swift build --target BlazeDBCore` for **iOS** (simulator + device), **watchOS** (simulator + device), and **tvOS** (simulator + device). Then it repeats the builds of the [Swift Package Index](https://swiftpackageindex.com/Mikedan37/BlazeDB/builds) with `xcodebuild`, using the scheme named in `.spi.yml`, for **iOS**, **macOS**, **tvOS**, **watchOS** and **visionOS**. SwiftPM alone does not notice a wrong scheme or a stray Xcode project in the root, and cannot build for visionOS at all. All of them block the pull request. The script asserts `Package.swift` `platforms:` are covered — add targets there when Apple ships another OS.
- **Compile-only:** no XCTest or simulator runtime in this job. macOS-hosted Tier0/Tier1 remain the behavioral gate; optional Phase 2 is nightly iOS Simulator Tier0 after this lane is stable.

- **Secondary (blocking):** `Android — Cross-Compile`
- Runner: `ubuntu-22.04`
- OSS Swift **6.3.2** via `./Scripts/install-android-swift.sh` (must match Android SDK bundle in `Scripts/android-swift-config.sh` — **not** Xcode Swift)
- Caches `.build`, `~/.swiftpm/swift-sdks`, and NDK under the SDK bundle
- Runs `./Scripts/ci-android-cross-compile.sh` (arm64 + x86_64: `libBlazeDBAndroidBridge.so`, then the whole package, as the Swift Package Index builds it, and a check that all four library products are there)
- Verifies both `.build/aarch64-unknown-linux-android28/debug/` and `.build/x86_64-unknown-linux-android28/debug/` bridge libs
- **KMM Android compile-only (Linux):** Java 17 + `./Scripts/setup-android-gradle-sdk-linux.sh`, then `./gradlew :shared:compileDebugKotlinAndroid`. Uploads native libs for downstream KMM jobs.
- **`KMM Android — x86_64 Emulator Runtime`:** Job `kmm-android-emulator` — `ubuntu-latest` + Linux KVM + `reactivecircus/android-emulator-runner` (`arch: x86_64`) + `./Scripts/ci-kmm-android-emulator-smoke.sh` (`connectedDebugAndroidTest` with `-PBLAZEDB_ANDROID_ABIS=x86_64`).
- **`KMM Android — arm64 Artifact Packaging`:** Job `kmm-android-packaging` — macOS stages arm64 native libs + `./Scripts/package-kmm-artifacts.sh`. See [KMM CI (Android + iOS)](#kmm-ci-android--ios).

- `.github/workflows/tag-probe.yml`
- Trigger: **manual** (`workflow_dispatch`) only
- Runs `./Scripts/check-release-tag-builds.sh` (last three `v*` tags) on Ubuntu; use when you care about old tag buildability, not on every push

- `.github/workflows/nightly.yml`
- Trigger: **daily schedule** and **manual** (`workflow_dispatch`)
- Runs medium-confidence coverage in **separate rerunnable jobs** (Linux Tier1 and Tier2 core are sibling jobs, not a promotion pipeline):
  - `macOS 15 — Tier2 (strict)`: `BlazeDB_Tier2` + `BlazeDB_Tier2_Extended` via `./Scripts/run-tier2.sh --strict`
  - `macOS 15 — clean checkout verification`: `./Scripts/verify-clean-checkout.sh`
  - `macOS 15 — README quickstart verification`: `./Scripts/verify-readme-quickstart.sh` and `./Scripts/verify-readme-samples.sh`
  - `macOS 15 — Tier0 (ThreadSanitizer)`: `swift test --sanitize thread --filter BlazeDB_Tier0`
  - `Linux (Swift 6.2) — Tier1`: canonical `BlazeDB_Tier1` via filter `'BlazeDB_Tier1\.'` (`linux-tier1`)
  - `Linux (Swift 6.2) — Tier2 (core)`: `BlazeDB_Tier2` via `'BlazeDB_Tier2\.'` only (`linux-tier2-core`). Linux Tier2 extended and Tier3 heavy/perf are **not** nightly; they run in weekly **`deep-validation.yml`** (`deep-linux-tier2-extended`, `deep-linux-tier3-heavy`, `deep-linux-tier3-heavy-profile`, `deep-linux-tier3-heavy-perf`).
- Jobs in `nightly.yml` are root-owned and do not depend on `BlazeDBExtraTests`.
- **Operational policy:** nightly failures are triaged within 24–48 hours.

### Test sizes: small by default, full size on request

The heavy tests have two sizes. **Small is the default everywhere, on GitHub and on a developer's Mac.** It checks the same behaviour on less data, so it shows a regression quickly. Until 2026-12 full size was the local default, and an ordinary local run could need many GB.

| Size | When | How |
|---|---|---|
| Small | every normal run | nothing to set |
| Medium | the weekly GitHub suites, for `BlazeDBStressTests` | `RUN_HEAVY_STRESS=1` in `deep-validation.yml` |
| Full | every Sunday, before a release, and after a change to storage, transactions, MVCC, encryption or these tests | `full-size.yml`, which runs `./Scripts/run-tier3-full-size.sh`; `release.yml` publishes only after it passes |

The switch is in `BlazeDBTests/Tier3Heavy/Helpers/TestSize.swift`. A new heavy test takes its size from `TestSize.isFull`, never from `GITHUB_ACTIONS`, and its suite is added to the list in `run-tier3-full-size.sh`.

**Why full size runs one test per process:** whole suites at full size in one process ran out of memory on GitHub's machines (7 GB on macOS, 16 GB on Linux). The process ended without any failed assertion. One process per test keeps memory from adding up, and the script prints each test's peak. Do not set `BLAZEDB_FULL_SIZE=1` for a whole suite. If a single test comes near the machine's memory, make the test need less memory; do not skip it.

**What small means in the Tier3 performance sources:** one `measure` iteration, no `XCTMemoryMetric` where it raised the peak, smaller fixtures for the heaviest baselines (smaller still on Linux). Performance numbers from different sizes are not comparable, so `BaselinePerformanceTests` keeps a history file for each size.

### Tier3 placement (nightly vs weekly/deep)

- **Nightly** does **not** run Linux Tier2 extended, Linux Tier3 heavy/perf, macOS Tier3 stacks, or **Tier1** ThreadSanitizer. Those run only in **weekly** **`deep-validation.yml`** (delta jobs: **`deep-linux-tier2-extended`**, **`deep-linux-tier3-heavy`**, **`deep-linux-tier3-heavy-profile`**, **`deep-linux-tier3-heavy-perf`**, **`deep-macos-tier3-heavy-destructive`**, **`deep-macos-tsan-tier1`**).
- Any change to nightly Tier3 placement should update **this file** and **`nightly.yml`** together.

### Nightly stability trade-offs (documented)

- **Associated object storage model:**
  - Apple platforms use Objective-C associated objects (standard extension-storage pattern).
  - Linux uses the `AssociatedObjects` dictionary fallback (no Objective-C runtime available).
  - To remove TSan races from concurrent first access, manager creation now uses an atomic `getOrCreate(...)` path guarded by `NSLock`.
  - Trade-off: first-time associated-object initialization is globally serialized per process; expected contention is low and chosen for correctness.

- **Observer-removal test determinism:**
  - `ChangeObservationTests.testObserverRemoval` uses explicit expectations and synchronized state checks instead of sleep-only timing.
  - Trade-off: test logic is slightly more verbose, but avoids scheduler-dependent flakes in nightly lanes.

- **Cross-platform default-path assertions:**
  - `ConvenienceAPITests.testDefaultDatabaseURL` validates against `defaultDatabaseDirectory` semantics instead of hardcoded `"Application Support/BlazeDB"` text.
  - Trade-off: less strict about path string formatting, more correct across Linux/macOS path conventions.

- `.github/workflows/deep-validation.yml`
- Trigger: **weekly schedule** (Sundays 03:00 UTC) and **manual** (`workflow_dispatch`)
- **Delta-only weekly validation** — does **not** repeat Tier0/Tier1/macOS Tier2 strict or Linux Tier0/Tier1/Tier2 core (those are **`ci.yml`** and **`nightly.yml`**). Jobs:
  - **`deep-macos-tier3-heavy-destructive`:** `swift test` **`BlazeDB_Tier3_Heavy`** (+ `RUN_HEAVY_STRESS`) + **`BlazeDB_Tier3_Heavy_Perf`**, then **`./Scripts/run-tier3.sh`** (destructive / fault-injection). The steps do not depend on each other: a failed test in one does not skip the next. No Tier0–Tier2 steps.
  - **`deep-macos-tsan-tier1`:** ThreadSanitizer on **`BlazeDB_Tier1` only** (nightly **`nightly-macos-tsan-tier0`** already covers Tier0 TSan).
  - **`deep-linux-tier2-extended`:** **`BlazeDB_Tier2_Extended`** only.
  - **`deep-linux-tier3-heavy`:** **`BlazeDB_Tier3_Heavy`** stress/fuzz, skipping `BaselinePerformanceTests` + `PerformanceProfilingTests` (those run in the profile job so the suite fits the 6h GitHub-hosted cap).
  - **`deep-linux-tier3-heavy-profile`:** `BaselinePerformanceTests` + `PerformanceProfilingTests` (parallel with stress/fuzz).
  - **`deep-linux-tier3-heavy-perf`:** **`BlazeDB_Tier3_Heavy_Perf`**. No Linux Tier0/Tier1/Tier2 core (PR + nightly own those).

- `.github/workflows/release.yml`
- Trigger: tag push `v*`
- Behavior:
- Run `BlazeDB_Tier0`, `BlazeDB_Tier1` and the full-size tests (`full-size.yml`): the publish gate. Optional manual `run_deep_validation` adds Tier3 heavy + Tier0 TSan.
- Does **not** run `BlazeDB_Tier2` or `BlazeDB_Tier2_Extended` (Nightly / Deep Validation own those).
- Build release artifact
- Generate release notes
- Publish GitHub release
- Blocking: release-only

## KMM CI (Android + iOS)

Kotlin Multiplatform integration lives in `Examples/android/shared` (`expect class BlazeDB` in `commonMain`). **Experimental — validation complete, frozen.** Do not describe as a shipped KMM SDK or expand scope until users ask for registry publish — see `Docs/android-status.md`.

### What PR gate (`ci.yml`) proves

| Job | Platform | CI step | Runtime? |
| --- | --- | --- | --- |
| `macOS 15 — build, CLI, tests` | iOS (simulator) | `./Scripts/build-kmm-ios-bridge.sh` → `:shared:linkDebugFrameworkIosSimulatorArm64` + `:shared:iosSimulatorArm64Test` | **Yes** — `BlazeDBRuntimeSmokeTest` (`open` / `put` / `query`) |
| `Android — Cross-Compile` | Android (native + JVM/Kotlin) | OSS Swift cross-compile + `:shared:compileDebugKotlinAndroid` | Compile-only on Linux |
| `KMM Android — x86_64 Emulator Runtime` | Android (x86_64 emulator, Linux KVM) | `ci-kmm-android-emulator-smoke.sh` | **Yes** — instrumentation test (`open` / `put` / `query`) |
| `KMM Android — arm64 Artifact Packaging` | Android (arm64 packaging, macOS) | `package-kmm-artifacts.sh` | No — AAR / native `.so` / packaging verify |

### What CI does **not** prove (local scripts)

| Surface | Script | Notes |
| --- | --- | --- |
| Android emulator KMM runtime | `./Scripts/prove-kmm-android-runtime.sh` or `./Scripts/ci-kmm-android-emulator-smoke.sh` | Instrumentation test on arm64 emulator |
| KMM packaging | `./Scripts/package-kmm-artifacts.sh` | AAR + native `.so` bundle + `BlazeDBKMM.xcframework` |
| iOS only | `./Scripts/prove-kmm-ios-runtime.sh` | Same as macOS CI KMM steps |
| Both | `./Scripts/prove-kmm-runtime.sh` | Runs iOS test + Android emulator smoke |

Legacy `./Scripts/prove-android-runtime.sh` still accepts older JNI UI markers; prefer `prove-kmm-*` for the shared `BlazeDB` API.

### Maintainer notes

- iOS tests embed `libswift_Concurrency.dylib` next to `test.kexe` (`embedSwiftConcurrencyIosSimulatorArm64Test` in `shared/build.gradle.kts`) because some simulator runtimes do not resolve `@rpath/libswift_Concurrency.dylib` for Kotlin/Native test binaries.
- Android cross-compile on macOS hosts requires **OSS Swift** or Docker (`prove-android-runtime-docker-crosscompile.sh`); Xcode Swift fails for `--swift-sdk …-android…`.
- KMM Gradle uses `RepositoriesMode.PREFER_PROJECT` in `Examples/android/settings.gradle.kts` so Kotlin/Native can add Ivy repos.

## Tier Purposes

- **Canonical targets (end-state taxonomy):** `BlazeDB_Tier0`, `BlazeDB_Tier1`, `BlazeDB_Tier2`, `BlazeDB_Tier3_Heavy`, `BlazeDB_Tier3_Destructive`.
- **PR3 transitional companions (temporary, pending PR4 normalization):** `BlazeDB_Tier2_Extended`, `BlazeDB_Tier3_Heavy_Perf`.

- `BlazeDB_Tier0`
- Fast deterministic correctness gate for PRs and local preflight.
- Must stay bounded and stable.

- `BlazeDB_Tier1`
- Canonical PR correctness gate from `BlazeDBTests/Tier1Core/`.
- Sources: `BlazeDBTests/Tier1Core/` in root package.
- See `Package.swift` for the small exclude list (e.g. Darwin-only `SecureConnectionTests.swift`).

- `BlazeDB_Tier2`
- Integration and recovery scenarios.
- `BlazeDB_Tier2_Extended` is a **transitional companion target** containing reclassified legacy Tier1Extended suites under Tier2 ownership.
- Declared in root `Package.swift`.
- Non-blocking by default in script form; enforced in nightly via strict mode.
- Tier2 `BlazeDBPersistAPITests.testPersistPerformance` uses a **relaxed CI ceiling** (0.5s) and a **strict local ceiling** (0.1s). Stricter persist timing invariants also live in `BlazeDB_Tier3_Heavy` `PerformanceInvariantTests` (skipped on CI).

- `BlazeDB_Tier3_Heavy` / `BlazeDB_Tier3_Destructive`
- Stress, fuzz, and destructive/fault-injection lanes.
- `BlazeDB_Tier3_Heavy_Perf` is a **transitional companion target** containing reclassified legacy Tier1Perf suites under Tier3 ownership.
- Declared in root `Package.swift`; run via `swift test --filter BlazeDB_Tier3_Heavy` or `./Scripts/run-tier3.sh`.
- Manual/explicit use only; never default PR gate.

## Lane Contract And Budget Enforcement Policy

This section defines the behavioral contract for each lane. If observed behavior and lane name diverge, **behavior wins** and the test must move.

### Lane definitions (required semantics)

| Lane class | Purpose | Typical content | Not allowed |
| ---- | ---- | ---- | ---- |
| Tier1 fast signal | Fast breakage detection for PR feedback | Deterministic logic/invariant/regression checks with small fixtures | Long-running data/query/persistence/recovery or stress behavior |
| Extended / Integration | Heavier correctness across realistic data and storage behavior | Query-heavy integration, persistence/recovery, larger fixtures, cross-component flows | Destructive/fault-injection and benchmark-like stress |
| Perf / Stress | Long-running, scale-sensitive, destructive, or benchmark-adjacent behavior | High-cardinality datasets, soak runs, fuzz/stress, fault injection | Blocking fast-signal expectations |

### Hard budgets

These budgets are enforced as lane contracts, not suggestions.

| Budget type | Tier1 fast signal | Extended / Integration | Perf / Stress |
| ---- | ---- | ---- | ---- |
| Lane total wall clock | <= 15 minutes | <= 120 minutes | <= 240 minutes (or explicit manual lane) |
| Per-suite wall clock | <= 2 minutes | <= 20 minutes | no fixed cap; must be documented |
| Per-test wall clock | <= 90 seconds | <= 10 minutes | no fixed cap; must be documented |

Notes:
- Any suite consistently above Tier1 thresholds is integration or stress by behavior and must be moved.
- If CI hardware changes materially, rerun baseline and adjust thresholds in this file in the same PR.

### Default enforcement rule (move by default)

If a test or suite exceeds its lane budget:
1. It moves to the appropriate heavier lane by default.
2. It may remain only with a written exemption that includes:
   - explicit reason it must stay in the current lane,
   - measured timing evidence,
   - owner,
   - expiry/review date.

No open-ended "temporary" exemptions.

### CI rollout behavior

Budget enforcement is staged to avoid noisy rollout:

1. Baseline phase (warn-only):
   - collect per-test and per-suite durations,
   - publish over-budget warnings in CI summary/artifacts,
   - open migration issues for repeated offenders.
2. Enforcement phase (fail):
   - fail CI when Tier1 budgets are exceeded without active exemption,
   - fail CI when exemption metadata is missing or expired.

Policy: once baseline is established, do not revert from fail -> warn without an explicit incident note and owner.

### Migration checklist (required when moving tests)

When re-tiering a test/suite:
1. Move file/target ownership to the correct lane.
2. Update `Package.swift` target membership/excludes as needed.
3. Update lane runner scripts under `Scripts/`.
4. Update workflow invocations under `.github/workflows/`.
5. Update this file and any user-facing testing docs in the same PR.
6. Capture before/after runtime evidence in the PR description.

### Exemption checklist (only when necessary)

A valid exemption must include:
- suite/test identifier,
- measured p50/p95 runtime,
- reason it must stay in-lane,
- risk of moving lanes,
- owner and review date.

If review date passes, exemption is invalid and CI should fail until renewed or removed.

### Naming must match behavior

Lane names are contracts. If a suite behaves like integration/stress, do not label it "Tier1."

Mislabeling creates false expectations for developer feedback and hides CI cost. Rename lanes/targets when behavior changes.

## Reporting vocabulary

Use precise language so status and dashboards do not blur the PR gate with deeper lanes.

| Say this | Meaning |
| -------- | ------- |
| **Tier1 PR gate** / **Tier1** | `BlazeDB_Tier1` only—the default blocking Tier1 lane on PRs. |
| **Canonical tiers** | `BlazeDB_Tier0`, `BlazeDB_Tier1`, `BlazeDB_Tier2`, `BlazeDB_Tier3_Heavy`, `BlazeDB_Tier3_Destructive` (end-state model). |
| **PR3 transitional companions** | `BlazeDB_Tier2_Extended`, `BlazeDB_Tier3_Heavy_Perf`; temporary bridge targets slated for PR4 filesystem/target normalization. |
| **Nightly Confidence (daily)** | `nightly.yml`: macOS Tier2 strict, clean checkout, README quickstart, Tier0 TSan; **Linux** `linux-tier1` + `linux-tier2-core` only (no Linux Tier0 nightly — covered in PR `ci.yml`). |
| **Deep Validation (weekly)** | `deep-validation.yml` (weekly, Sun 03:00 UTC + manual), **delta-only**: **`deep-macos-tier3-heavy-destructive`**, **`deep-macos-tsan-tier1`**, **`deep-linux-tier2-extended`**, **`deep-linux-tier3-heavy`**, **`deep-linux-tier3-heavy-profile`**, **`deep-linux-tier3-heavy-perf`** — does not re-run PR/nightly tiers. |
| **KMM PR gate** | iOS: `iosSimulatorArm64Test`. Progression: `Android — Cross-Compile` → `KMM Android — x86_64 Emulator Runtime` (`kmm-android-emulator`) → `KMM Android — arm64 Artifact Packaging` (`kmm-android-packaging`). |
| **Canonical Tier1** | `BlazeDB_Tier1` (single canonical Tier1 target). |

Inventory/bootstrap code may still bucket all three SwiftPM modules under a single **`T1`** label for file-level manifests; that is a storage convenience. **Human-facing** summaries (CI names, release notes, team chat) should use the table above, not a vague “T1 passed.”

### Suites relocated off canonical Tier1 (inventory)

These used to inflate Linux Tier1 wall-clock; they now live in **`BlazeDB_Tier2`** or **`BlazeDB_Tier3_Heavy`**. On **Linux**, `BlazeDB_Tier2` **core** runs nightly (`linux-tier2-core`); `BlazeDB_Tier2_Extended` and Tier3 heavy/perf run in weekly **`deep-validation.yml`** (`deep-linux-tier2-extended`, `deep-linux-tier3-heavy`, `deep-linux-tier3-heavy-profile`, `deep-linux-tier3-heavy-perf`), not nightly. macOS nightly keeps `BlazeDB_Tier2` + `BlazeDB_Tier2_Extended` via `./Scripts/run-tier2.sh --strict` plus operational scripts; release tag validation covers **Tier0 + Tier1** only per `release.yml` (Tier2 stays on Nightly / Deep).

| Logical area | File under `BlazeDBTests/…` | SPM module | Linux nightly |
| ------------ | --------------------------- | ---------- | ------------- |
| Type-safety edge cases | `Tier2Integration/BlazeDBIntegrationTests/EdgeCases/TypeSafetyEdgeCaseTests.swift` | `BlazeDB_Tier2` | `linux-tier2-core` (extended in weekly/deep) |
| Codable integration | `…/Integration/CodableIntegrationTests.swift` | `BlazeDB_Tier2` | `linux-tier2-core` (extended in weekly/deep) |
| Client API (`BlazeDBClientTests`) | `…/Core/BlazeDBTests.swift` | `BlazeDB_Tier2` | `linux-tier2-core` (extended in weekly/deep) |
| Persist API | `…/Persistence/BlazeDBPersistAPITests.swift` | `BlazeDB_Tier2` | `linux-tier2-core` (extended in weekly/deep) |
| Data seeding | `…/DataSeedingTests.swift` | `BlazeDB_Tier2` | `linux-tier2-core` (extended in weekly/deep) |
| Subqueries | `…/SQL/SubqueryTests.swift` | `BlazeDB_Tier2` | `linux-tier2-core` (extended in weekly/deep) |
| Filesystem errors | `…/Core/BlazeFileSystemErrorTests.swift` | `BlazeDB_Tier2` | `linux-tier2-core` (extended in weekly/deep) |
| Key-path query | `…/Features/KeyPathQueryTests.swift` | `BlazeDB_Tier2` | `linux-tier2-core` (extended in weekly/deep) |
| Query EXPLAIN (scale-heavy) | `Tier3Heavy/Query/QueryExplainTests.swift` | `BlazeDB_Tier3_Heavy` | `deep-linux-tier3-heavy` / `deep-macos-tier3-heavy-destructive` (not nightly) |

`Tier1Core/DXQueryExplainTests.swift` remains in **`BlazeDB_Tier1`** (different, lighter DX coverage)—do not confuse with `QueryExplainTests` in Tier3.

**Linux nightly (scheduled) coverage:** `linux-tier1` (canonical Tier1) and `linux-tier2-core` (Tier2 **core** only). **`BlazeDB_Tier2_Extended`** and **Tier3** heavy/perf are **not** nightly; they run in weekly **`deep-validation.yml`** (`deep-linux-tier2-extended`, `deep-linux-tier3-heavy`, `deep-linux-tier3-heavy-profile`, `deep-linux-tier3-heavy-perf`).

### Shared helpers (symlinks)

- `Tier1Extended/Helpers` and `Tier1Perf/Helpers` symlink to `Tier1Core/Helpers` where those trees still use the legacy layout.
- **`BlazeDBIntegrationTests`** pulls only **`XCTestCase+FixtureRequire.swift`** and **`TypeSafetyTestBug.swift`** from `Tier1Core/Helpers` via `Tier1CoreHelpers/` symlinks (avoids duplicating `TestHelpers.swift` with the integration target’s own `TestHelpers.swift`).
- **`Tier3Heavy`** symlinks **`XCTestCase+FixtureRequire.swift`** at the target root for `Query/QueryExplainTests.swift` (Tier3 already has its own `Helpers/TestCleanupHelpers.swift`).

If a platform step misbehaves with symlinks, replace with a small **shared test-support target**—see `Package.swift`.

### `BlazeDB_Tier1` excludes

Three files remain **excluded** from `BlazeDB_Tier1` in `Package.swift`:

| File | Root cause | Issue | Fix |
| ---- | ---------- | ----- | --- |
| `Security/SecureConnectionTests.swift` | Wrong target ownership — tests `SecureConnection` (in `Distributed/`) + `import Network` (Apple-only). 3 of 4 tests are pure crypto. | [#73](https://github.com/Mikedan37/BlazeDB/issues/73) | Split: transport test → distributed lane, crypto tests → Tier1Core |
| `Security/KeyManagerTests.swift` | 2 of 7 tests call deleted `KeyManager.generateSalt(for:)`. Other 5 compile fine. | [#74](https://github.com/Mikedan37/BlazeDB/issues/74) | Replace `generateSalt` with manual salt, remove exclusion |
| `Concurrency/BlazeDBAsyncTests.swift` | Async APIs gated behind `#if !BLAZEDB_LINUX_CORE`; test has no matching guard. APIs are NOT removed. | [#75](https://github.com/Mikedan37/BlazeDB/issues/75) | Add `#if !BLAZEDB_LINUX_CORE` to test file, remove exclusion |

All other `Tier1Core` directories and files (Aggregation, API, Query, Integration, Features, Migration, etc.) are now included in the PR gate.

## Local Entry Points

- `./Scripts/preflight.sh`
- Runs exactly the local gate expected before push:
- `swift build`
- `./Scripts/run-tier0.sh`

- Tier runners:
- `./Scripts/run-tier0.sh`
- `./Scripts/run-tier1.sh` (Tier 0 + `BlazeDB_Tier1` + execution coverage)
- `./Scripts/run-tier2-tier3-companions.sh` — local runner for `BlazeDB_Tier2` + `BlazeDB_Tier2_Extended` + `BlazeDB_Tier3_Heavy` + `BlazeDB_Tier3_Heavy_Perf` (weekly CI runs only the **delta** subset: extended + Tier3; use this script for a full local companion sweep)
- `./Scripts/run-tier2.sh`
- `./Scripts/run-tier3.sh`
- `./Scripts/run-tier3-full-size.sh [regular expression]` — the heavy tests at full size, one process each, with their memory peaks

- KMM runtime proof (PR gate + local):
- `./Scripts/build-kmm-ios-bridge.sh` — static Swift bridge for iOS device + simulator
- `./Scripts/prove-kmm-ios-runtime.sh` — iOS simulator `iosSimulatorArm64Test` (also in macOS PR job)
- `./Scripts/prove-kmm-android-runtime.sh` — Android emulator via sample app (`KMM RUNTIME OK`; CI uses `ci-kmm-android-emulator-smoke.sh` on Linux x86_64)
- `./Scripts/prove-kmm-runtime.sh` — both platforms

## Interpreting CI failures (first artifact, not last passer)

The **last passing test** in the log only identifies the **next execution candidate**, not necessarily the **root cause**. Sanitizer runs, worker death, and infra limits often make the “last green” line a red herring.

**Default hypothesis order for late failures when Tier0 Thread Sanitizer is currently green**

1. Real XCTest failure (assertion or thrown error with test context)
2. Order or shared-state contamination (parallel workers, globals, shared paths)
3. Late runtime or infra failure (timeout, SIGKILL, OOM, runner cancellation)
4. Sanitizer output — **only** when the **first** failing artifact is actually a sanitizer report (do not infer sanitizer from “we fixed a race once”)

Tier0 TSan being green does **not** prove there are no races anywhere, no sanitizer-only issues in other lanes, or no parallelism-dependent failures. It **does** mean you should not treat an older, fixed failure class (for example associated-object lazy-init races) as the automatic explanation for every later failure without matching log evidence.

**Buckets collapse only on the first failing artifact**, for example: first `XCTAssert…` line, first thrown error with test context, first TSan report block, first timeout or kill line, or first cancellation/OOM signal.

**Quick checklist when triaging**

- What is the **first** failing artifact (assertion, throw, timeout, kill, cancellation, sanitizer)?
- Was the failure **early**, **mid-run**, or **late**?
- Is Tier0 TSan green on the branch?
- Is the suspect test the **named failing test**, or merely the **next execution candidate** after an unrelated last pass?

## Nightly Triage Policy

- Nightly failures are treated as real work and triaged within **24–48 hours**.
- If nightly remains red beyond that window, either:
  - fix the failing lane, or
  - temporarily quarantine the failing job with an explicit issue link and owner.

## Before Merge Checklist

- Confirm working tree is intentional (`git status`, `git diff`).
- Run `./Scripts/preflight.sh`.
- Ensure required checks are green on PR (primary: `macOS 15 — build, CLI, tests`).
- Do not mix workflow behavior changes with docs-only cleanup in the same PR unless explicitly scoped.

## Maintenance Policy

- Any workflow trigger/job/command change must update this file in the same PR.
- Any test-tier target rename must update:
- this file
- `CONTRIBUTING.md`
- tier runner scripts under `Scripts/`
