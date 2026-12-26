# Stable C ABI + Byte KV Design

**Status:** Implemented (v2.8.0), commit `ac689c1d`; open errors arrive after v2.8.2  
**Audience:** Engine maintainers and language-binding authors  
**Header:** [`BlazeDBC/include/blazedb.h`](../../BlazeDBC/include/blazedb.h)

## Goal

Make BlazeDB embeddable from any language that can call C, without exposing Swift types, JSON, or `BlazeStorable`. The first non-Swift consumer is expected to be a Go manager behind a `Storage` interface.

## Layering

```text
   Go     Rust     Python     Swift (typed)
     \      |        |         /
          BlazeDBC  (stable C ABI)
              │
        Swift Byte KV API
              │
        BlazeDB Engine
              │
             Disk
```

There is one storage implementation. The C ABI only speaks bytes. Typed Swift APIs remain available as a convenience on the same engine.

## Compatibility rule (day one)

Once a C function is published in `blazedb.h` for a given major line, its **caller-visible signature and documented behavior do not change** within that line. New capabilities appear only via:

- new functions
- new enum values
- new flags
- versioned option structs (for example `blazedb_open_ex`)

Never by changing what an existing argument means.

### What this stability promise covers

| Covered | Meaning |
|---------|---------|
| Exported symbol names | Published `blazedb_*` names remain available |
| Function signatures | Parameter types, counts, and return types for published functions stay the same |
| Documented behavior | Semantics described for those functions stay the same (same success/error meaning for the same inputs) |
| Opaque handles | `BlazeDB *` stays opaque; callers must not depend on layout |

| Not covered / not promised by this document | Meaning |
|---------------------------------------------|---------|
| Opaque struct memory layout | Callers must not inspect or serialize internal fields |
| Binary drop-in across OS/ABI/toolchain | Rebuild and relink against the matching `libBlazeDBC` for your platform |
| Swift typed APIs | `BlazeStorable` / `BlazeDB` Swift surface evolves under normal SwiftPM versioning |
| Android `blazedb_bridge_*` demo exports | Separate from the long-term `blazedb.h` surface (see out-of-scope below) |
| Major-version breaks | A future 3.x may intentionally change the C surface; that requires a new major and a migration note |

If a change would break an existing published signature or its documented meaning, it does not ship as a silent patch: it waits for a new symbol, a new option struct, or an intentional major version.

## Published C API (v2.8.0)

Opaque handles (implementation stays in Swift):

```c
typedef struct BlazeDB BlazeDB;
typedef struct BlazeDBIterator BlazeDBIterator; /* reserved; no functions in v2.8.0 */
```

```c
typedef enum {
    BLAZEDB_OK = 0,
    BLAZEDB_NOT_FOUND = 1,
    BLAZEDB_IO_ERROR = 2,
    BLAZEDB_CORRUPT = 3,
    BLAZEDB_INVALID_ARGUMENT = 4,
    BLAZEDB_AUTH_FAILED = 5,
    BLAZEDB_INTERNAL_ERROR = 6,
    BLAZEDB_UNSUPPORTED_VERSION = 7 /* after v2.8.2; only from blazedb_last_error */
} BlazeDBResult;

BlazeDB *blazedb_open(const char *path, const char *password);
BlazeDBResult blazedb_last_error(void);         /* after v2.8.2 */
const char *blazedb_last_error_message(void);   /* after v2.8.2 */
void blazedb_close(BlazeDB *db);

BlazeDBResult blazedb_put(
    BlazeDB *db,
    const char *key,
    const void *data,
    size_t length);

BlazeDBResult blazedb_get(
    BlazeDB *db,
    const char *key,
    void **data,
    size_t *length);

BlazeDBResult blazedb_delete(BlazeDB *db, const char *key);

void blazedb_free(void *ptr);
```

### Open / password

- `password == NULL` → open returns `NULL`.
- `password == ""` → open returns `NULL`.
- Password must also satisfy the engine’s open-time strength policy (same as Swift `BlazeDB.open`).
- Do **not** overload `NULL` later to mean plaintext. Future plaintext/readonly/create flags go through `blazedb_open_ex` + `BlazeDBOpenOptions` (not in v2.8.0).

### Open errors (after v2.8.2)

When `blazedb_open` returns `NULL`, `blazedb_last_error` returns the reason as a code and `blazedb_last_error_message` as text:

```c
BlazeDB *db = blazedb_open(path, password);
if (db == NULL) {
    fprintf(stderr, "open failed (%d): %s\n", (int)blazedb_last_error(), blazedb_last_error_message());
}
```

| Cause | Code |
|-------|------|
| Wrong password | `AUTH_FAILED` |
| The signed part of the catalog (`.meta`) was altered but is still readable, or the salt (`.salt`) was altered or lost | `AUTH_FAILED` |
| The catalog cannot be decoded, or is missing next to a data file that is not empty. This includes a file that is not a BlazeDB database | `CORRUPT` |
| The data file is missing or empty and the write-ahead log (`.wal`) is empty, but the catalog lists records | `CORRUPT` |
| The salt file of an existing database is empty, or the write-ahead log is damaged in the middle | `CORRUPT` |
| The write-ahead log holds records that this database's key cannot decrypt, for example because it belongs to another database. A log written by v2.8.2 or earlier is not checked for this | `CORRUPT` |
| The format version of the database is not supported or cannot be read | `UNSUPPORTED_VERSION` |
| A file could not be opened, the catalog, the salt, the write-ahead log or records that open needs could not be read, or a file other than the data file could not be written, for example because of its permissions | `IO_ERROR` |
| The database is already open, in this process or another | `IO_ERROR` |
| `NULL` or empty argument, or a password that fails the strength policy | `INVALID_ARGUMENT` |
| The parent directory does not exist, or the path contains `..` (see below) | `INVALID_ARGUMENT` |
| Any other failure; see the message | `INTERNAL_ERROR` |

Some causes cannot be told apart, or hide another one:

- **Wrong password or altered files.** The password is checked through the catalog's signature. An altered catalog and an altered or lost salt fail the same check, so all of them are `AUTH_FAILED`, and the message says so. Once a process has opened a database, it recognizes a wrong password for it directly, as long as the salt has not changed.
- **Unsigned catalogs.** 2.8.2 could leave an unsigned catalog behind when the process was killed soon after a restore or an async vacuum. A wrong password for such a database, if it has records, is `CORRUPT`, because its records cannot be decrypted.
- **Weak passwords.** A password that fails the policy is `INVALID_ARGUMENT` before the catalog or the write-ahead log is checked, also for an existing database. Once the process has opened that database, it is `AUTH_FAILED` like any other wrong password.
- **Unreachable directories.** A parent directory that the process may not reach, because of the permissions of a directory above it, is reported as missing, so it is `INVALID_ARGUMENT` and not `IO_ERROR`. A parent directory that can be reached but not written is `IO_ERROR`.
- **Paths with `..`.** A relative path is first resolved against the working directory, which removes its `..` components, so `../app.blazedb` opens. An absolute path with a `..` component is `INVALID_ARGUMENT`, and so is any path with `..` inside a name, such as `a..b.blazedb`.
- **Damaged records.** Open does not check the data pages of a database with a signed catalog, so one with a damaged page still opens. A write-ahead log that is cut off at its end opens too, without the incomplete write. `put`, `get` and `delete` return `CORRUPT` when a page of the key's record fails to decrypt, was overwritten or has lost part of its data. The first page of the record has two exceptions. With an unknown format version, the result is `INTERNAL_ERROR`, because a newer release may have written the page. With only zeros, the page looks like that of a deleted record, so `get` returns `NOT_FOUND`, and `put` and `delete` do not return `CORRUPT` either.
- **Failed log replay.** The engine does not always tell the C layer why writing the log back to the data file failed. Such a failure, a full disk included, can be `INTERNAL_ERROR` for now. A later release may give it, or any other `INTERNAL_ERROR`, a more specific code, so treat an unknown code as a failure.

Ownership, lifetime and threads:

- The library owns the message. The caller must not free it. It is valid until the next `blazedb_open` on the same thread or until that thread ends.
- The message is UTF-8 and never `NULL`; it is `""` when the code is `BLAZEDB_OK`. The library never puts the password in it. It can contain file paths and line breaks.
- Branch on the code. The text may change between releases.
- Both functions describe the most recent `blazedb_open` on the calling thread. The code is `BLAZEDB_OK` after a successful open and on a thread that has not called open. No other function changes them.
- Call them on the thread that called `blazedb_open`. Go can move a goroutine to another thread between two calls, so call `runtime.LockOSThread` before the open and `runtime.UnlockOSThread` after reading the error.

### Memory ownership

- `blazedb_get` allocates; caller must `blazedb_free` the buffer on `BLAZEDB_OK`.
- On non-OK, when `data`/`length` are non-NULL, sets `*data = NULL` and `*length = 0`.
- `blazedb_free(NULL)` is a no-op.
- Empty values (`length == 0`) are valid: `get` still returns `BLAZEDB_OK` with a non-NULL buffer that must be freed.

### Handle lifetime

- A handle is valid from `blazedb_open` until `blazedb_close`. It is not an address: never dereference it. Handle values are never reused within a process.
- `blazedb_close` is idempotent: `NULL`, closed and never-issued handles are ignored.
- `put`/`get`/`delete` on a `NULL`, closed or never-issued handle return `BLAZEDB_INVALID_ARGUMENT`.
- `blazedb_close` may run concurrently with other calls on the handle. It first invalidates the handle, so new calls return `BLAZEDB_INVALID_ARGUMENT`. It then waits for the calls in progress, which complete normally, and closes the database.
- A repeated `blazedb_close` does not wait: it may return before the first has finished closing the database.
- Buffers from `blazedb_get` stay valid after `blazedb_close` and still need `blazedb_free`.
- Calls on a closed handle used to be undefined behavior, so this contract changes no defined behavior.

### Delete

- `blazedb_delete` returns `BLAZEDB_OK` if the key was absent (idempotent).

### Result meanings

| Code | Meaning |
|------|---------|
| `OK` | Success |
| `NOT_FOUND` | Key does not exist |
| `IO_ERROR` | OS / filesystem failure |
| `CORRUPT` | Database cannot be trusted |
| `INVALID_ARGUMENT` | Caller violated the API contract |
| `AUTH_FAILED` | Password incorrect / auth failure |
| `INTERNAL_ERROR` | Unexpected engine failure |
| `UNSUPPORTED_VERSION` | Database format version not supported; only from `blazedb_last_error` (after v2.8.2) |

## Byte semantics

- Keys are UTF-8 strings (C: NUL-terminated `const char*`). Empty keys are invalid.
- After UTF-8 encoding, keys are opaque bytes for identity (SHA-256 → record id; original key stored for collision checks).
- Values are arbitrary binary blobs.
- `get` returns **exactly** the bytes `put` stored.
- The library **never** interprets value bytes (no JSON, Protobuf, Codable knowledge in the ABI).

## Swift surface (same milestone)

```swift
try db.put(key: "job:42", value: data)
let data = try db.get(key: "job:42") // Data?
try db.delete(key: "job:42")
```

Product: `BlazeDBC` (dynamic shared library + `blazedb.h`; optional `BlazeDBCStatic`), separate from the Android JSON demo bridge (`blazedb_bridge_*`).

Build artifacts:

- Preferred: `.build/release/libBlazeDBC.dylib` / `libBlazeDBC.so`
- Optional: `.build/release/libBlazeDBC.a` via `--product BlazeDBCStatic`

## Explicitly out of v2.8.x

- Dynamic `.so` / `.dylib` product packaging ✅ (v2.8.1)
- Go / Rust / Python wrappers (planned: Go in 2.9.0)
- `blazedb_open_ex`, plaintext mode, iterators, prefix scans
- JSON / model C APIs
- Renaming or freezing `blazedb_bridge_*` as the long-term ABI

## Success smoke

```text
open → put → get → free → get → free → delete → get (NOT_FOUND) → close
```

Exercises allocation twice and verifies delete changes observable behavior.
