# BlazeDB Safety Model

**Purpose:** Explicit guarantees about what BlazeDB does and does not promise.

This document exists to calm fear and set expectations.

---

## Crash Safety Guarantees

### What BlazeDB Guarantees

**After a crash (SIGKILL, power loss, kernel panic; see [the difference](#process-crash-and-power-loss)):**

1. **All committed writes survive**
- If `persist()` was called, data is on disk
- If `close()` was called, all data is flushed
- WAL replay restores committed state on next open

2. **No partial records**
- Either a record is fully written, or it doesn't exist
- No corrupted records due to crashes
- Page-level atomicity ensures this

3. **Uncommitted transactions are rolled back**
- If you called `beginTransaction()` but not `commitTransaction()`, changes are lost
- This is intentional - transactions are explicit

### What BlazeDB Does NOT Guarantee

- **A write that has not returned yet** may be missing after a crash. One that returned is in the write-ahead log and survives a crash of the process, with MVCC on or off
- **The last moments before a power loss** may be missing on Apple platforms. BlazeDB uses `fsync`, which does not force the drive to write out its own cache
- **Settings changes** (schema version, index definitions) may be missing if the crash happens before that call returned; the previous catalog stays in place
- **Concurrent process writers** are not supported; a second writer must fail with a clear lock error rather than proceed

---

## Atomicity Guarantees

### Single-Operation Atomicity

**Every operation is atomic:**

- `insert()` - Record is fully written or not written at all
- `update()` - Record is fully replaced or not replaced at all
- `delete()` - Record is fully removed or not removed at all

**No partial states possible.**

### Transaction Atomicity

**Transactions are all-or-nothing:**

- `beginTransaction()` starts a transaction
- Operations inside transaction are buffered
- `commitTransaction()` makes all changes visible atomically
- `rollbackTransaction()` discards all changes

**If crash occurs during transaction:**
- Uncommitted changes are lost (rolled back)
- Committed changes survive

---

## Process Crash and Power Loss

These are different events with different guarantees.

| | Process dies (crash, SIGKILL, iOS ends the app) | Power loss or kernel panic |
|---|---|---|
| A write that returned | Kept | Kept on Linux if the drive honors `fsync`. On Apple platforms the last moments can be lost |
| A write or transaction in progress | All of it or nothing | All of it or nothing |
| Consistency | Opens in the state of the last kept commit | The same. If the drive wrote things out of order and damaged the log or catalog, open refuses and changes nothing |

**Why they differ.** Every commit is written to the write-ahead log and handed over with `fsync` before the call returns. The operating system then has the data, and a dead process cannot take it back. On Apple platforms `fsync` does not force the drive to empty its own cache; only `F_FULLFSYNC` does, and BlazeDB does not use it because of its cost per commit. A sudden loss of power can therefore take the most recent commits. `persist()` uses the same `fsync`.

**On the next open** the commits in the log are applied to the last saved catalog, and unfinished ones are dropped. This needs no `persist()`.

What the tests cover: `CrashRecoveryModelTests` cuts the log at every commit and in the middle of commits, and combines it with every saved catalog version. Processes are also killed with SIGKILL. A real power loss, with a drive that reorders writes, is not tested.

### Copying the files yourself

Use `backup(to:)`, or close the database first and copy the `.blazedb`, `.meta` and `.salt` files. After a crash, or while the database is open, the latest records are only in the `.wal` file. A copy without it opens without them, and without an error.

### Opening with an older BlazeDB version

The catalog and the data file can be about 100 changes behind the log, or one large batch if the process dies while the catalog is being saved. This version catches up on open. Versions up to 2.8.2 do not: they apply the first commit in the log and then empty it, so the other changes are lost for good.

This only matters when the process died and an older version opens the database next, for example after going back to an earlier app build. `persist()` and `close()` save the complete catalog. If your users may go back, call `persist()` when the app moves to the background, or open the database once with this version first.

---

## Flush Behavior

### What `close()` Does

1. **Flushes all pending writes** to disk
2. **Flushes metadata** (index map, schema version)
3. **Closes file handles**
4. **Marks database as closed**

**After `close()`, all data is guaranteed on disk.**

### What `persist()` Does

1. **Flushes metadata** to disk
2. **Does NOT flush all pages** (only metadata)

**Use `persist()` for:**
- Ensuring metadata is saved (indexes, schema version)
- Periodic checkpoints during long operations

**Use `close()` for:**
- Ensuring ALL data is on disk before shutdown

### What Happens Without `close()`

**If process terminates without calling `close()`:**

- Pending writes may be lost
- Metadata may be stale
- WAL replay will restore committed writes
- Database will open successfully (with possible data loss)

**Always call `close()` before process exit.**

---

## Failure Modes

### Disk Full

**What happens:**
- Write operations fail with `BlazeDBError.ioFailure`
- Database remains in consistent state
- No corruption occurs

**What to do:**
- Free disk space
- Retry operation
- Or handle error gracefully

---

### Corruption

**What causes it:**
- Hardware failure (bad disk, RAM errors)
- File system bugs
- Manual file tampering

**What BlazeDB does:**
- Refuses to open when the catalog (`.meta`) is damaged, missing next to existing data, or when the data file is gone: `BlazeDBError.corruptedData`
- Refuses with `BlazeDBError.permissionDenied` when the catalog cannot be read right now, for example on a locked iPhone. Try again later
- Changes no file in either case, and never replaces the database with an empty one

**When single records are damaged** the database opens and the other records stay readable:

| Read | Damaged record |
|---|---|
| `fetchAll()`, `fetchBatch(ids:)` on a collection, queries | Left out, with an error in the log that names it |
| `readAll()` | Listed in `unreadable` with its id and a reason |
| `readAll().requireComplete()` | Throws `BlazeDBError.corruptedData` |
| `fetch(id:)`, `update`, `delete(id:)` | Throws. `deleteMany(ids:)` removes the record |
| `beginTransaction()` | Works; rollback leaves the record's pages as they are |
| `vacuum()` | Refuses, because compacting would remove it |

The reason tells damage (`damaged`, `authenticationFailed`) from a record this version cannot decode (`undecodable`, `unsupportedVersion`), a page that is empty (`empty`) and a file that cannot be read right now (`inaccessible`). When the system denies access to the file, as on a locked iPhone, all of these reads throw, except `readAll()`, which reports it. No read repairs, overwrites or removes a record.

**What you can do:**
- Restore from backup (export/restore)
- Use `blazedb doctor` to diagnose
- Write the readable records to a new database with `BlazeDBClient.recoverDatabase(at:password:to:)` (see [Recovery without a backup](#recovery-without-a-backup))

---

### Wrong Password

**What happens:**
- The database does not open, and none of its files change
- Error: `BlazeDBError.passwordMismatch`
- The error is the same when the `.meta` file next to the database was changed, or its `.salt` file was changed or lost. The password is checked with both, so BlazeDB cannot tell these apart

**What to do:**
- Use the password that the database was created with
- Restore `.meta` and `.salt` together with the database file when you put back a copy

**Note:** BlazeDB cannot recover data with wrong password. Encryption is real.

---

### Schema Mismatch

**What happens:**
- Database opens successfully
- But schema version doesn't match expected version
- Error on operations that require specific schema

**What to do:**
- Run migrations explicitly
- Or use `allowSchemaMismatch: true` (not recommended)

**BlazeDB will NOT:**
- Automatically migrate your data
- Guess how to transform your schema
- Silently change your data

---

## What Is NOT Guaranteed

### Multi-Process Access

**BlazeDB is single-writer.** That is the current product boundary. Short FAQ: [WHY_SINGLE_WRITER.md](WHY_SINGLE_WRITER.md).

- Only one process can write at a time
- Multiple readers are safe **in-process**
- A second process writer must fail with a clear lock error rather than proceed

**Do NOT:**
- Share database files across processes
- Use network filesystems (NFS, SMB) for writes
- Open same database from multiple apps

---

### Network Filesystems

**BlazeDB is not designed for:**
- NFS (Network File System)
- SMB (Windows shares)
- Cloud storage mounts

**Why:**
- File locking may not work correctly
- fsync behavior is unpredictable
- Performance will be terrible

**Use local filesystems only.**

---

### Automatic Migrations

**BlazeDB will NOT:**
- Automatically migrate your schema
- Guess how to transform your data
- Silently change your records

**You must:**
- Define migrations explicitly
- Run migrations explicitly
- Test migrations before production

---

## Recovery Procedures

### After Crash

1. **Open database normally**
- BlazeDB will replay WAL automatically
- Committed writes are restored
- Uncommitted writes are lost

2. **Check health:**
 ```swift
 let health = try db.health()
 if health.status != .ok {
 // Investigate warnings
 }
 ```

3. **Verify data:**
 ```swift
 let count = db.count()
 // Check if count matches expected
 ```

### After Corruption

1. **Run diagnostics:**
 ```bash
 blazedb doctor <db-path>
 ```

2. **Restore from backup:**
 ```swift
 try BlazeDBImporter.restore(from: backupURL, to: db)
 ```

3. **If no backup:**
- See [Recovery without a backup](#recovery-without-a-backup)
- Contact support with error details

---

## Recovery without a backup

```swift
let report = try BlazeDBClient.recoverDatabase(at: damagedURL, password: password, to: newURL)
print(report.recoveredRecords, report.unreadablePages)
```

The original files are only read. The catalog records which data is current, so a recovery without it has limits:

- Records deleted while MVCC was on, or by older versions that could leave a deleted page behind, may come back. Show the result to the user before replacing anything.
- Index definitions are kept when that part of the catalog still decodes. Search indexes, triggers and other catalog settings are not.
- `unreadablePages` lists pages with data that could not be read.

---

## Summary

**BlazeDB guarantees:**
- Crash-safe committed writes
- Atomic operations
- No partial records
- Explicit error messages

**BlazeDB does NOT guarantee:**
- Multi-process writes
- Network filesystem support
- Automatic migrations
- Recovery from wrong password

**Always:**
- Call `close()` before process exit
- Use local filesystems
- Run migrations explicitly
- Keep backups

This is how you build trust: by being explicit about limits.
