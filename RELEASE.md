# BlazeDB v2.8.3

**Tag:** `v2.8.3`  
**Date:** 2026-12-25

Patch release with one fix, and builds that work on the Swift Package Index for every Apple platform and for Android. Update if your application restores dumps or backups, or opens records in the old JSON format.

## The defect

Decoding an array inside an array never ended when the inner array held a value that Swift cannot read, such as `[[1e999]]`. Each pass added a value to memory, so the process kept growing until it was stopped or the system ran out. In a test with the 2.8.2 command line tool, reading a dump with one such value had not ended after 60 seconds and memory was still growing.

| | |
|---|---|
| Affected | 2.7.1 to 2.8.2 |
| Not affected | 2.7.0 and earlier |
| Reached through | dump restore, incremental backup restore, records in the old JSON format, sync state |
| Needs | damaged input, or input made outside BlazeDB. BlazeDB does not write such values itself |
| Now | the decode throws `DecodingError.dataCorrupted` |
| Workaround on older versions | do not restore dumps or backups from sources you do not trust |

## Compatibility

Files, dumps and backups that 2.8.2 could read are read the same way. The storage format, the Swift API and the C ABI (`blazedb.h`) are unchanged.

## Validation

- Tier 0, Tier 1 and Tier 2 pass on macOS (Apple silicon).
- `UnreadableArrayElementTests` covers the defect. It fails on 2.8.2 and passes on 2.8.3, and ends by itself on both: its decoder stops after 100 looks at the same element.
- Checked with the command line tools of both versions: each opens the database of the other and verifies and restores its dump. A dump with an unreadable value makes 2.8.2 run without end, and 2.8.3 refuses it at once.

The fix is four lines of product code. The rest is for builds: Android imports in four files, the settings for the Swift Package Index, and the old Xcode project in the root is removed. Open the folder in Xcode as a package.

## Install

SwiftPM:

```swift
.package(url: "https://github.com/Mikedan37/BlazeDB.git", from: "2.8.3")
```

Checkout + build:

```bash
git clone https://github.com/Mikedan37/BlazeDB.git
cd BlazeDB
git checkout v2.8.3
swift build -c release
```

## Full changelog

See [CHANGELOG.md](CHANGELOG.md) for the detailed list, and compare:

https://github.com/Mikedan37/BlazeDB/compare/v2.8.2...v2.8.3
