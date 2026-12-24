# Files written by 0d71e849

Seeker iOS build 48 was built with 0d71e849. These files were written by that version's own code, not by the version
under test: a package outside this repository depended by path on a clone checked out at 0d71e849 and ran this program
once as a normal executable, so the key has the 600,000 PBKDF2 iterations of an app.

```swift
import BlazeDB
import Foundation

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let db = try BlazeDBClient(
    name: "build48", fileURL: folder.appendingPathComponent("build48.blazedb"), password: "Build48-Fixture-2026!"
)
let small = try (0..<3).map { try db.insert(BlazeDataRecord(["n": .int($0)])) }
try db.persist()
try db.delete(id: small[2]) // on the highest page
try db.delete(id: small[1])
let text = "HEAD" + (0..<1_000).map { String(format: "%05d", $0) }.joined() + "TAIL"
let long = try db.insert(BlazeDataRecord(["text": .string(text)]))
try db.persist()
try db.close()
```

The long record starts on page 2 and continues on page 1. `layout.indexMap` in `build48.meta` lists `[2, 1]`, the signed
list `[1, 2]`. `Build48PageOrderTests` opens a copy.
