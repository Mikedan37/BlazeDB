# Changelog

All notable changes to BlazeDB are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Embeddable **C ABI** ships in the same **2.x** version stream as the Swift package (starting with **2.8.0**).

## [Unreleased]

### Changed

- **The minimum on the Mac is now macOS 12, no longer macOS 15.** Nothing in the package needs the newer system. CI still runs the tests on macOS 15.
- `export(format: .json)`, `export(to:)` and `JSONEncoder` on a record write binary values as `{"_blazeType":"data","_blazeValue":"<base64>"}`, no longer as a bare base64 string. 2.8.2 reads that as a dictionary.
- **Observers and live queries hear of a transaction's writes only after `commitTransaction()`.** Each change is then delivered once, in write order. Changes that are rolled back, also by a throwing `transaction { }` block, by `close()` or to a savepoint, are not delivered. They used to be announced as soon as the write returned, so observers and live queries could act on writes that were then undone. If your code relied on hearing of a write while its transaction is still open, move that work to after the commit. Also outside transactions, a write that an after-trigger makes through the client is now announced after the write that fired the trigger, not before it.
- **Opening refuses a damaged database instead of rebuilding it.** When the catalog (`.meta`) is damaged, or missing next to existing data, or the data file is gone, open throws `BlazeDBError.corruptedData`. When the catalog cannot be read right now, for example on a locked iPhone, open throws `BlazeDBError.permissionDenied`. No file is changed. To start over with an empty database, delete all of its files, not only the `.blazedb` file. Before, open deleted the catalog and rebuilt it from pages, which could bring back deleted records, or started empty. An unsigned catalog, which 2.8.2 could leave behind after a restore or an async vacuum, is accepted once its entries were checked against the encrypted records, and then signed. Databases written by 2.7.0 or older cannot be opened, as before since 2.7.1, but they are no longer replaced by an empty one: open throws and changes no file. See [Compatibility](Docs/COMPATIBILITY.md#databases-of-older-versions).
- `restore(from:)` checks the backup, also that every record and all of its pages can be read, and puts the current database back if anything fails or the process dies. A backup that was cut off used to replace a good database, and restore reported success. `restore(from:)`, `backup(to:)`, `incrementalBackup(to:)` and `export(to:)` refuse a path that leads to a file of the open database, which they used to delete or overwrite. `backup(to:)` also refuses a folder; it used to delete it with everything in it. When a database is opened over a link to its data file, its backups are real copies now, also the one that undoes an interrupted transaction, and `recoverDatabase` no longer changes the damaged original. `verifyBackup(at:)` makes the same check now; it called such a backup valid. **A backup of a database that already has an unreadable record is refused too**. `recoverDatabase(at:password:to:)` saves its readable records. 2.8.2 often left a deleted record in the catalog when the app was killed after a delete. Outside a transaction, `backup(to:)` leaves those out, so its backups can be restored. Still refused are a backup that 2.8.2 itself made with such a record, and one with a large record whose delete was killed half way.
- `vacuum() async` uses the crash-safe implementation. Both forms stop when a record cannot be read, instead of dropping it.
- With MVCC enabled (experimental), `update(id:with:)` now replaces the record, as it always has with MVCC off: fields not in the new record are dropped, and `updatedAt` is set. It used to merge the new fields into the old record. If you do not send them, `createdAt`, `project` and `isDeleted` are now dropped too, the same as with MVCC off. For a partial update use `updateFields(id:fields:)`: if you enabled MVCC and pass partial records to `update` or `upsert`, switch to it.
- `updateMany(ids:set:)` now skips ids that `fetch` hides (soft-deleted records and records the RLS select policy hides) and leaves them out of the returned count. It used to update them, and with MVCC off a soft-deleted record came back undeleted.
- **Typed reads return only rows of their own type.** `fetchAll(T.self)`, `fetch(T.self, id:)` and `query(T.self)` used to return rows of any other type whose fields happened to match, and saving such a value replaced the original row. Every row stores the name of its Swift type, so **if you renamed a `BlazeStorable` type, list the old name**: `static let previousTypeNames = ["OldName"]`. Without it those rows stay stored but are not returned, and a warning is logged. Rows without a stored type are read as before.
- Records that are equal in every `orderBy` field are ordered by id. Their order used to follow the order in memory, which changes between launches, so a page could show a record twice or leave one out ([#352](https://github.com/Mikedan37/BlazeDB/issues/352)).
- Graph queries without date binning return X as the grouped value (`Int`, `Double`, `Bool`, `Date`, `UUID` or `String`), sorted by its own type. X used to be text, so a number, bool, date or UUID X no longer casts to `String`.

- **Single inserts and MVCC deletes no longer rewrite the whole catalog.** With 10,000 records an insert went from about 31 ms to 0.6 ms, and a delete from 54 ms to 0.5 ms. After a crash the catalog is brought up to date from the write-ahead log. If the process died and you then open the database with an older BlazeDB version, about 100 of the latest changes can be missing there; open it once with this version first.
- The write-ahead log is emptied every 100 changes, or when it passes 400 KB.
- Writes no longer copy all environment variables of the process to find out whether a diagnostic switch is on. In a process with 14 variables, updating a small record takes a fifth to two fifths less time than in 2.8.2, and a 6 KB record as long as there.

### Added

- `BlazeDBClient.readAll()` returns the readable records together with the id and reason of each record that could not be read. `readAll().requireComplete()` returns every record or throws. `fetchAll()` still returns the readable records, and now logs an error that names the others.
- `BlazeDBClient.recoverDatabase(at:password:to:)` writes the readable records of a database that will not open to a new database and reports what it could not read. The original files are only read.
- C ABI: `blazedb_last_error` and `blazedb_last_error_message` say why `blazedb_open` returned `NULL`, per thread. They tell a wrong password, a damaged database, an unsupported format version (new code `BLAZEDB_UNSUPPORTED_VERSION`) and an I/O error apart; an altered catalog or salt looks like a wrong password. See [Open errors](Docs/Architecture/C_ABI_BYTE_KV.md#open-errors-after-v282). In Swift, the `BlazeDBError.transactionFailed` that open throws when it cannot initialize or recover the storage now carries the original error as `underlyingError`, and its description repeats that error's text. `blazedb_put`, `blazedb_get` and `blazedb_delete` return `BLAZEDB_IO_ERROR` when reading the database file fails; v2.8.2 returned `BLAZEDB_CORRUPT`, and could then treat a large value as missing.

### Fixed

- Adding a trigger or a unique index, setting the schema version, or calling `clearReuseablePages()` waits for a `rollbackToSavepoint` that is running on another thread. In 2.8.2 it could save the catalog from after the savepoint over the restored one, and after the commit confirmed records were gone. Two triggers that are added at the same moment are both saved. A spatial or vector index that is enabled while `vacuum()` runs on another thread is there afterwards; before, the call returned without an error and the index was missing.
- **Opening a database and saving its catalog no longer collect memory in programs without an autorelease pool**, such as command line tools or a long loop on the main thread. About five temporary objects per record stayed behind with every open, and three with every save of the catalog, until the caller's pool ended. 2.8.2 is affected as well.
- **Writes no longer collect in memory while the main queue does not run**, as in a command line tool or while the main thread is busy. Every write waited in one list for the main queue, also when nobody observed a database, and `close()` did not empty it. Now they are dropped after about 0.1 seconds when nobody observes, a live query keeps only the last one, and what waited for an observer is released when the last observer is gone. `observe` still gets each change once and in order, so with such an observer the list grows until the main queue runs, about 170 MB per million changes. An observer registered while the main queue has not run for more than 50 ms may no longer get writes from before that time. 2.8.2 is affected as well.
- **Typed queries work on iOS and tvOS 15.0 to 16.3 and on watchOS 8.0 to 9.3.** `where(\.title, equals:)`, `orderBy(\.title)` and the graph axes with key paths found nothing there, without an error, because those systems do not give the name of a key path.
- **Dumps (`export(to:)`) that hold text like a UUID or a date can be restored, and the text stays the same.** `BlazeDBImporter` refused them with "Header hash mismatch - dump may be tampered", also in 2.8.2, although nothing was wrong with them. This includes dumps that 2.8.2 wrote. In untyped records, text spelled exactly as BlazeDB writes a UUID (`550E8400-E29B-41D4-A716-446655440000`) or a date (`2026-12-24T10:00:00Z`) still comes back as one.
- Restoring a dump no longer changes numbers in arrays. In 2.8.2, `[1703371234567]` came back as an unrelated number.
- Values stored with `put(key:value:)` or `blazedb_put` can be read after restoring a dump that 2.8.2 wrote. They used to throw `corruptedData`.
- `export` in every format throws when a record cannot be read, instead of leaving it out, and an export that fails keeps the file that was there before.
- A damaged dump or JSON file with a number that is out of range, such as `[1e999]`, is refused. Reading it never ended and used more and more memory.
- **Date queries on typed models find their rows.** `where(\.due, greaterThan: date)` returned nothing, because typed models store dates to the second and only text with fractions of a second was read as a date. `dateValue` reads both now.
- Embeddings given as `.vector` are added to the vector index.
- `incrementalBackup(to:since:)` holds the new and changed records. It looked for fields named `created_at` and `updated_at`, while BlazeDB sets `createdAt` and `updatedAt`, so **earlier incremental backups may lack records**, or be empty.
- `get(_:)` with a plain UUID returns `nil` for a row of another type, like the other typed reads. A renamed type needs its old name in `previousTypeNames` here, too.
- `toPointsTyped()` with a `Double` axis keeps whole numbers.
- `vacuum()` works again on a database that 2.8.2 left with a deleted record in its catalog, which happened when the app was killed soon after a delete. All pages of such a record are empty, so nothing is lost. An unsigned catalog may list one too.
- A transaction's backup files are handed over to the drive before they count as complete, and an incomplete one no longer replaces the database.
- `deleteMany(where:)` that RLS refuses for one record deletes nothing. After a write of several records failed half way, for example `purge()` on a damaged record, inserts and `vacuum()` keep working, and records the failed write had added do not come back after a crash. Updates it had already made to existing records stay.
- With MVCC enabled (experimental), a rollback no longer loses records that the transaction had updated or deleted, and `purge()` and `deleteMany(ids:)` no longer free pages of other records. MVCC stays on after `rollbackToSavepoint` and `restore(from:)`.
- `PageStore(fileURL:key:)` keeps the write-ahead log when there is a catalog next to the file, because the catalog may not list the latest records yet.
- Open refuses a write-ahead log whose record length is damaged in the middle, and keeps the log. It used to take the damage for the end of the log, drop every committed write behind it and empty the log.
- One failed `fsync` while the write-ahead log is emptied no longer leaves a database that the next open refuses. The writes after it were confirmed, but went behind a hole in the log ([#674](https://github.com/Mikedan37/BlazeDB/issues/674)).
- Records larger than one page, written by 2.8.2 or older on reused pages, could disappear after the database was reopened: the signed catalog listed their pages in the wrong order. The right order is in the same file, and open now uses it, so these records are back. If an older version already saved the file again after such a reopen, the right order is gone from the catalog. `readAll()` then names the record, and `recoverDatabase` returns it.
- `.vector` values read back from disk are the numbers that were stored, to about 6 significant digits. They used to come back as unrelated numbers. Vectors stored by earlier versions are read correctly too ([#602](https://github.com/Mikedan37/BlazeDB/issues/602)).
- `vacuum()` no longer changes the fields `project` and `createdAt`. It wrote the project of the open database into every record, and gave a record without a creation date the current time. In 2.8.2 only the form without `await` did that.
- `StorageManager.performCleanup()` no longer deletes every record. It looked for ids that are stored as text, but BlazeDB stores them as UUIDs. It removes only what a killed delete left behind now, and keeps records that it cannot read. `BlazeDBClient` does not use it.
- `vacuum()` keeps the indexes of a database that 2.8.2 left when the app was killed. 2.8.2 saved the index definitions only on `close()`, and without them `vacuum()` dropped the index, so lookups found nothing.
- Setting `onResults` of a live query no longer hangs when the old handler was the last owner of an object that also sets `onResults` while it is freed, such as a view model. The same goes for `unregisterTrigger(name:)` and an object that unregisters its trigger.
- A database that 2.8.2 wrote accepts inserts right after the upgrade. After a rolled back delete, or with MVCC on, its catalog offered pages of stored records for new ones, and inserts failed with "Data corruption detected". A page from the list of free pages is now used only if it is really empty.
- `updateMany(ids:set:)` no longer drops every field it does not set; it now goes through `updateFields`.
- Concurrent `updateFields` calls on the same record no longer lose each other's fields.
- With MVCC on, acknowledged writes no longer disappear when the process dies before the next catalog save.
- Inserting records no longer drops the schema version, triggers, ordering, index definitions and search settings from the catalog, and `vacuum()` keeps indexes and search.
- Open no longer fills a compound index in the wrong order when its fields are not in alphabetical order, such as `["to", "from"]`. `fetch(byIndexedFields:values:)` missed records, or returned some with the two values swapped. In 2.8.2 this could happen when the app was killed after an async `vacuum()` or a restore, before it closed the database. Run `vacuum()` once to repair an index that is already wrong ([#663](https://github.com/Mikedan37/BlazeDB/issues/663)).
- A write that threw, such as `insertMany` with an existing id, no longer takes effect after a crash.
- `rollbackToSavepoint` no longer loses records that were deleted or updated after the savepoint.
- A rollback also restores the schema version and other settings, index definitions, and the search, spatial and vector indexes. A migration that was rolled back used to count as done, and searches missed restored records.
- `rollbackToSavepoint`, `vacuum()` and `restore(from:)` keep the range, spatial and vector indexes of the open database. Location queries on other fields than `latitude` and `longitude` found nothing afterwards, without an error.
- A disk failure at the end of a transaction or a restore no longer lets a later open undo confirmed writes. A commit, rollback or restore reports success only once its result stays, and a client whose rollback failed refuses every read and write until the database is opened again. When a commit cannot tell whether it is saved, it says so. `getSchemaVersion()` now throws after `close()`, like the other reads.
- Deleted pages, and changes from an interrupted transaction, no longer come back from the write-ahead log.
- A power loss while a write is saved no longer leaves a database that does not open. Parts of the last write can be missing from the log then, although later parts of it arrived. That write was not confirmed, so open leaves it out and logs a warning. If the disk loses the end of the log later on, the files can look the same, and then the last confirmed write is left out too. A log with damage in front of a later write is still refused ([#693](https://github.com/Mikedan37/BlazeDB/issues/693)).
- A write that the disk takes only in part, for example when it is full, no longer leaves bytes in the log that stop the database from opening after the next save.
- Opening a database whose write-ahead log cannot be read right now throws and keeps the log, so the writes in it are back at the next open that can read it. It used to take the failed read for the end of the log and empty it, and acknowledged writes were lost. `persist()`, and starting or committing a transaction, also throw while the log cannot be read ([#618](https://github.com/Mikedan37/BlazeDB/issues/618)).
- `fetch(id:)` throws instead of returning another record when the catalog points at the wrong page.
- `GROUP BY` no longer merges different values: a missing field, `.null` and `"null"`; `5` and `"5"`; two arrays, two dictionaries or two vectors of one length; dates within one second; or `("a+b", "c")` and `("a", "b+c")` over two fields. Only groups that would share a key get a new, tagged one, such as `string:5` for `"5"` next to an int `5`; every other key stays as it was. See [Group Keys](Docs/GettingStarted/QUERY_PERFORMANCE.md#group-keys).
- In the opt-in unified WAL mode of `PageStore`, a commit or checkpoint whose `fsync` fails now throws, and recovery does not bring that commit back ([#459](https://github.com/Mikedan37/BlazeDB/issues/459)). `BlazeDBClient` does not use this mode.
- In the opt-in unified WAL mode of `PageStore`, `checkpoint()` syncs the data file before it empties the log, and throws and keeps the log if that sync fails. It used to empty the log without that sync, so a power loss right after it could lose committed pages ([#637](https://github.com/Mikedan37/BlazeDB/issues/637)). `BlazeDBClient` does not use this mode.
- In the opt-in unified WAL mode of `PageStore`, the store opens after a crash cut off the last entry of the log, or left zeros there. It used to be refused when the entry held a page. An open also empties a log without a commit. What a crash had left there could make a later open fail, although everything after it was confirmed. If more is unreadable than one unfinished write can explain, the open throws `BlazeDBError.corruptedData` with the path of the log, because confirmed writes may be missing, and the log stays as it is. Confirmed writes can still be lost without an error: the last one, or several, for example if the log was cut short, because that looks like an unfinished write. So when an open leaves out the end of a log, it logs a warning and keeps that log as `<name>.wal-kept-<n>` next to the database. BlazeDB never deletes these files. If the log was cut off exactly between two entries, there is no warning and no kept log either ([#669](https://github.com/Mikedan37/BlazeDB/issues/669)). `BlazeDBClient` does not use this mode.
- In the opt-in unified WAL mode of `PageStore`, `rollback()` of a `BlazeTransaction` throws when the disk refuses both the sync of its commit and to shorten the log. It used to report success, although the next open could still apply the transaction. Open the store again to see whether it counts ([#669](https://github.com/Mikedan37/BlazeDB/issues/669)). `BlazeDBClient` does not use this mode.
- In the opt-in unified WAL mode of `PageStore`, `close()` and `checkpoint()` keep the log while a committed page could not be written to the data file, for example on a full disk, and the next open writes it. They used to empty the log, and the page was lost. An entry that could only be written to the log in part is cut off, because the next open could not read past it ([#644](https://github.com/Mikedan37/BlazeDB/issues/644)). `BlazeDBClient` does not use this mode.
- In the opt-in unified WAL mode of `PageStore`, a page removed with `deletePage` stays deleted after a crash. Unsynchronized writes that are still waiting are committed with it ([#645](https://github.com/Mikedan37/BlazeDB/issues/645)). `BlazeDBClient` does not use this mode.
- One failed write or sync of the data file no longer costs a record. An `update` to more than one page threw although the write-ahead log had it, and the next insert wrote over its pages. A `delete` threw, showed an older version of the record, and took it away at the next open. **This could happen with `BlazeDBClient` and default settings.** An operation that is in the log now counts, and the log is kept until the data file has everything ([#684](https://github.com/Mikedan37/BlazeDB/issues/684)).
- `rollbackTransaction()` no longer reports success when it could not delete a record of the transaction from the write-ahead log. A crash brought that record back. It tries again now, and throws if that fails too; the next open then restores the state from before the transaction ([#685](https://github.com/Mikedan37/BlazeDB/issues/685)).
- `PageStore.write(_:)` counts the pages that are only in the write-ahead log so far. It could give new data the index of a confirmed page and replace that page ([#672](https://github.com/Mikedan37/BlazeDB/issues/672)).
- A value that was rolled back no longer returns when writing the log to the data file stops half way, for example on a full disk. The next change of the record made it permanent.
- **When the data file cannot be written for a long time, writes throw** once the write-ahead log has 64 MB. Everything confirmed until then is kept. `persist()` tries again.
- After a failed sync, BlazeDB no longer trusts the next one. The system may drop what it could not write and report success the next time, so what is confirmed stays in memory and in the log until the data file has it, and is written again. In the opt-in unified WAL mode of `PageStore`, a confirmed page could be lost. In both modes, a repeated `PageStore.synchronize()` could confirm pages that were not in the log. Without a log (`enableWAL: false`), a store whose sync failed refuses to confirm anything until it is opened again ([#680](https://github.com/Mikedan37/BlazeDB/issues/680)).
- On Linux, reading with MVCC enabled while another thread writes no longer crashes. Writes did not exclude readers there.
- An `insertMany` that throws no longer leaves its records in the secondary indexes. After such an id was inserted again with other values, a lookup by the old value returned it.
- With MVCC enabled (experimental), a `delete(id:)` that throws because it could not be saved keeps the record. `fetch`, `fetchAll()` and queries hid it until the database was reopened, and a later insert could reuse its page, which lost the record for good ([#661](https://github.com/Mikedan37/BlazeDB/issues/661)).
- With MVCC off, `delete(id:)` removes the record from the secondary indexes also when a `beforeDelete` trigger changed an indexed field. After such an id was inserted again with other values, `whereRange` on the value the trigger had set returned the new record ([#662](https://github.com/Mikedan37/BlazeDB/issues/662)).
- With MVCC enabled (experimental), `delete(id:)` and `deleteMany(where:)` remove the record from the secondary indexes. After a deleted id was inserted again with other values, `whereRange` on the old value returned it, also after a reopen ([#648](https://github.com/Mikedan37/BlazeDB/issues/648)). Opening the database does not remove an id that an earlier version left in an index; `vacuum()` does, because it rebuilds the indexes.
- `explain()`, `explainCost()`, `lazy()` and `stats()` no longer read the indexes or the list of records while another thread changes them. `explainCost()` and `lazy()` could crash that way ([#681](https://github.com/Mikedan37/BlazeDB/issues/681)).
- `fetchAll()` with MVCC on (experimental), `fetchLazy(id:)`, and spatial and vector queries no longer crash when another thread writes, or switches the spatial or vector index, at the same moment ([#690](https://github.com/Mikedan37/BlazeDB/issues/690)). The same goes for `advancedSearch()` and a right or full `join` on a `DynamicCollection`. Such joins no longer hang when they run in opposite directions, or from a filter closure, while other threads write.
- `insertMany` and `deleteMany(ids:)` are one commit on Linux and Android too, so a crash keeps the whole batch or none of it.
- The whole package compiles for Android, including the C library `BlazeDBC` and the command line tools. Before, only `BlazeDBAndroidBridge` did.
- Damaged records no longer hide healthy ones. After 16 damaged large records in one session, every record not yet in memory was reported as not found.
- `fetchAll`, `fetchBatch` and `fetch(id:)` throw `BlazeDBError.permissionDenied` when the file cannot be read right now, for example on a locked iPhone. They could return an empty result or "not found", and large records stayed "not found" after the device was unlocked.
- `fetch(id:)` throws for a record whose page was overwritten or cut off. It returned nil, as for a record that does not exist.
- `fetch`, `fetchAll`, `update` and `delete` that overlap `vacuum()` wait for the compacted file. They could use the old catalog on the new file, and return too few records or report corruption in a healthy database. A query built before `vacuum()` and run after it throws; build it again.
- `vacuum()` puts the database back when it cannot rename the old files. The client stayed unusable, and the next open could find no data file.
- Opening a database that is already open, while the first client is in a transaction, `vacuum()` or `restore(from:)`, now throws like at any other time, after waiting up to 5 seconds for files that are being replaced. Two opens at once after a crash can no longer delete the database. It used to restore the backup over the files in use, and the transaction was lost although its commit reported success ([#615](https://github.com/Mikedan37/BlazeDB/issues/615)).
- An open that is refused because the database is already open no longer reads the write-ahead log of the client that has it open. It could also write the pages in that log to another file, if that file had received the descriptor number of the refused open in the meantime. The same goes for an open that cannot lock the file for another reason. `rollbackToSavepoint` no longer makes such an open of its own database after every rollback ([#621](https://github.com/Mikedan37/BlazeDB/issues/621)).
- A finished transaction, rollback or restore is no longer undone by the next open when its backup could not be removed ([#277](https://github.com/Mikedan37/BlazeDB/issues/277)). Every write made after it was lost too.
- When `rollbackToSavepoint` fails halfway, the client refuses further work and the next open restores the state from before the transaction. A commit or rollback after such a failure reported success and deleted the only good copy.
- `rollbackToSavepoint` throws for a savepoint of an earlier transaction. It used to restore that savepoint, and every record committed since was lost. The files of a savepoint are now removed when its transaction ends; they stayed next to the database ([#623](https://github.com/Mikedan37/BlazeDB/issues/623)).
- A savepoint can have any name. One with a slash, such as `order/1`, overwrote the backup of its transaction, and after `rollbackToSavepoint` the records could not be read. After a crash the next open refused the database, also with an empty name if the transaction had written something before the savepoint. Two names could also share a file, such as `s` and `s.meta`. A savepoint that fails halfway no longer damages the older one of the same name, and releasing a savepoint, or rolling back to an older one, removes both of its files at once ([#639](https://github.com/Mikedan37/BlazeDB/issues/639)).
- `savepoint`, `rollbackToSavepoint` and `releaseSavepoint` throw when no transaction is open, also after a `beginTransaction()` that failed. They took a leftover backup file for an open transaction, so the next transaction could roll back to a savepoint from before it began, and records stored in between were lost ([#641](https://github.com/Mikedan37/BlazeDB/issues/641)).
- `beginTransaction()` that throws no longer leaves a backup behind that the next open would restore, dropping every write made since.
- `health()`, `stats()` and `observe()` no longer hang forever when another thread writes at the same moment.
- `deleteMany(ids:)` announces only the records it deleted to observers and live queries, each once. Without row-level security it also announced ids that are not in the database. An id that is listed twice was counted and announced twice; it counts once now in the returned number, too ([#655](https://github.com/Mikedan37/BlazeDB/issues/655)).
- `updateMany(where:set:)`, `deleteMany(where:)`, `softDelete(id:)` and `purge()` are announced to observers and live queries now, one change per record; `softDelete(id:)` arrives as an update. They notified nobody. **An observer that writes with one of these now hears of its own write** ([#624](https://github.com/Mikedan37/BlazeDB/issues/624)).
- A failed `upsertMany` no longer announces records that it took back. The changes of `upsertMany` and `updateMany(ids:set:)` are now announced after the last write of the call. When such a call, `updateMany(where:set:)`, `deleteMany(where:)` or `purge()` throws half way, the changes that stay in the database are announced ([#626](https://github.com/Mikedan37/BlazeDB/issues/626)).
- After `rollbackTransaction()`, `rollbackToSavepoint` and a failed `upsertMany` that took records back, `BlazeLiveQuery` and the SwiftUI queries that can show the rows taken back refresh once more. A live query that was refreshed while a transaction was open kept showing the rows after the rollback. `observe` closures are not called for it ([#625](https://github.com/Mikedan37/BlazeDB/issues/625)).
- After a write that threw half way inside a transaction, such as `updateMany(where:set:)`, `execute(withCache:)` no longer misses the changes that it had already made and that stay.
- Two threads that call `health()`, `stats()` or the MVCC garbage collection functions for the first time at once no longer race to create the same object.
- Switching MVCC (experimental) on while other threads use the database no longer gives incomplete answers. `fetchAll()`, queries and `export(to:)` could return only a part of the records, without an error, a unique index could accept a value that was already there, and that duplicate stayed, and a record that was inserted at that moment could stay hidden until MVCC was switched off or the database was opened again. With MVCC on, `fetchAll()` and queries now wait for the write that is running, as `fetch(id:)` already did. Before, they could return half of a batch.
- `vacuum()` no longer turns MVCC off ([#456](https://github.com/Mikedan37/BlazeDB/issues/456)).
- `rawDump()` no longer crashes when another thread writes at the same time ([#299](https://github.com/Mikedan37/BlazeDB/issues/299)).
- **`whereRange` on a field with an index returns the right records.** It found nothing for dates, and after a reopen it missed text that looks like a UUID and returned records under old whole-number `Double` values ([#658](https://github.com/Mikedan37/BlazeDB/issues/658), [#659](https://github.com/Mikedan37/BlazeDB/issues/659)). It could crash while another thread wrote ([#660](https://github.com/Mikedan37/BlazeDB/issues/660)), miss records that were added after the query was built, and return the cached result of another range. It compares the values in the records now, as it does without an index.
- `executeOptimized()` returns the same records as `execute()`. With `offset` it returned too few, and with `orderBy` and `limit` the wrong ones ([#349](https://github.com/Mikedan37/BlazeDB/issues/349)).
- `page(_:size:)` no longer changes the query for a moment, so several threads can read pages of one query ([#354](https://github.com/Mikedan37/BlazeDB/issues/354)).
- In live queries and the SwiftUI lists, a `contains` filter with a value that is not text matches nothing. It was ignored, and every row came back ([#366](https://github.com/Mikedan37/BlazeDB/issues/366)).
- `vacuum()` and `close()` free the copy of the records that `fetchAll()` had kept ([#355](https://github.com/Mikedan37/BlazeDB/issues/355)), and `fetchAll()` right after turning MVCC off sees what was written while it was on ([#280](https://github.com/Mikedan37/BlazeDB/issues/280)).
- `blazedb`: a command that fails no longer ends the shell ([#372](https://github.com/Mikedan37/BlazeDB/issues/372)), the up and down keys walk through the history ([#371](https://github.com/Mikedan37/BlazeDB/issues/371)), and in the manager `mount` works and `use` reports an unknown name ([#374](https://github.com/Mikedan37/BlazeDB/issues/374)).
- `install-blazedb.sh` copies the tool instead of linking into `.build`, so it still works after a clean build ([#373](https://github.com/Mikedan37/BlazeDB/issues/373)).

## [2.8.2] - 2026-08-31

Patch release with a lot of contributor work since 2.8.1: cache isolation, RLS holes closed, CLI password handling, docs that match what the code actually does, and CI that stops flaking on shared runners.

### Fixed

- Async `queryAsync` cache now clears on every client write (insert/update/delete), so stale rows cannot stick around after `updateAsync`.
- `BlazeDoctor` probe row (`_doctor_test`) is deleted, persisted, and closed before exit so dump/restore counts stay honest when `BLAZEDB_PASSWORD` opens the DB.
- LazyField / RecordCache isolation across database instances ([#307](https://github.com/Mikedan37/BlazeDB/issues/307), [#473](https://github.com/Mikedan37/BlazeDB/pull/473)).
- JOIN and query cache keys scoped so one collection cannot steal another’s hits ([#450](https://github.com/Mikedan37/BlazeDB/issues/450), [#452](https://github.com/Mikedan37/BlazeDB/issues/452)).
- SQL `RANK()` tie handling corrected ([#376](https://github.com/Mikedan37/BlazeDB/issues/376), [#472](https://github.com/Mikedan37/BlazeDB/pull/472)).
- RLS enforcement gaps closed in graph queries, updates, stats, and observers ([#334](https://github.com/Mikedan37/BlazeDB/issues/334)–[#337](https://github.com/Mikedan37/BlazeDB/issues/337)).
- Legacy NDJSON `txn_log` recovery fails closed instead of pretending everything is fine ([#365](https://github.com/Mikedan37/BlazeDB/issues/365)).
- Graph moving windows aggregate X-ordered neighbours ([#377](https://github.com/Mikedan37/BlazeDB/issues/377)).
- Missing-field `notEquals` semantics aligned across sync, async, and KeyPath paths.

### Security / ops

- Prefer `BLAZEDB_PASSWORD` over argv for CLI tools so passwords are less likely to show up in process listings ([#310](https://github.com/Mikedan37/BlazeDB/issues/310), [#313](https://github.com/Mikedan37/BlazeDB/issues/313)).
- Harder defaults for sensitive file creation and less secret leakage in logs ([#324](https://github.com/Mikedan37/BlazeDB/issues/324), [#357](https://github.com/Mikedan37/BlazeDB/issues/357), [#358](https://github.com/Mikedan37/BlazeDB/issues/358)).

### Documentation

- KDF naming and security docs match production PBKDF2 behavior (no more Argon2 overclaim) ([#273](https://github.com/Mikedan37/BlazeDB/issues/273), [#317](https://github.com/Mikedan37/BlazeDB/issues/317)).
- README / getting-started / architecture docs cleaned up so the product story is clearer.

### CI / tests

- Absolute timing gates skipped or relaxed on shared CI hosts so Nightly/Deep Validation stop failing on noisy runners.
- Memory growth caps skipped under Thread Sanitizer (instrumentation is not a fair memory budget).
- Tier0 regressions for RANK ties, RLS gaps, secure file perms, and LazyField cache lifecycle.

### Thanks

**Nitjsefnie**, **Vedant Madane**, **yu010101**, **jlonsdalen**, and **finagolfin** (Android portability, [#21](https://github.com/Mikedan37/BlazeDB/pull/21)) for fixes, tests, docs, and platform work in this window and earlier merged PRs that shipped in 2.8.x. See [Docs/Release/CONTRIBUTORS.md](Docs/Release/CONTRIBUTORS.md) for the roster.

ABI (`blazedb.h`) is unchanged. See [RELEASE.md](RELEASE.md).

---

## [2.8.1] - 2026-07-24

### Fixed

- **`BlazeDBC` is now a dynamic library** (`.dylib` / `.so`) so FFI hosts (Go/cgo, etc.) link `-lBlazeDBC` and resolve Swift runtime symbols via the dynamic loader instead of undefined `swift_retain` / `swift_release` from a static archive.
- Added optional **`BlazeDBCStatic`** product for consumers that still want `libBlazeDBC.a`.

ABI (`blazedb.h`) is unchanged. See [RELEASE.md](RELEASE.md).

---

## [2.8.0] - 2026-07-24

First embeddable C ABI release. See [RELEASE.md](RELEASE.md).

### Added

- **Stable byte-oriented C ABI** (`BlazeDBC/include/blazedb.h`): `blazedb_open`, `blazedb_close`, `blazedb_put`, `blazedb_get`, `blazedb_delete`, `blazedb_free`
- **`BlazeDBResult`** enum and opaque `BlazeDB*` (reserved `BlazeDBIterator`)
- **Swift byte KV API**: `BlazeDBClient.put(key:value:)`, `get(key:)`, `delete(key:)`
- **SwiftPM product** `BlazeDBC` (static `libBlazeDBC.a`)
- **Design documentation**: [Docs/Architecture/C_ABI_BYTE_KV.md](Docs/Architecture/C_ABI_BYTE_KV.md)
- **Smoke tests**: `ByteKVAPITests`, `BlazeDBCSmokeTests` (ownership + delete → NOT_FOUND)
- **Examples**: [Examples/C](Examples/C), Go wrapper preview [Examples/Go](Examples/Go)

### Guarantees

- Published C signatures and behavior will not change; evolve via new APIs only
- `NULL` / empty password remains invalid (plaintext later via `blazedb_open_ex`, not by redefining `NULL`)

---

## [2.7.6] - 2026-04-23

### CI

- **Nightly (Linux Tier2 core):** Set `XCTEST_MEASURE_MAX_STDDEV` so XCTest `measure()` tolerates noisy shared runners; `DataSeedingTests.testSeedPerformance` uses explicit `XCTClockMetric` with multiple iterations instead of bare `measure { }`, avoiding false failures when relative timing σ exceeded the default 10% cap.

### Tests

- **Tier0:** `BlazeBinaryMisalignedSliceTests` decodes BlazeBinary from a `subdata` slice with a 1-byte prefix so the payload base is byte-offset from allocation alignment — regression guard for Linux misaligned-load crashes tracked in [#30](https://github.com/Mikedan37/BlazeDB/issues/30).

### Documentation

- **SwiftUI:** [SWIFTUI_INTEGRATION.md](Docs/Guides/SWIFTUI_INTEGRATION.md) and [SWIFTUI_DATABASE_PATTERNS.md](Docs/GettingStarted/SWIFTUI_DATABASE_PATTERNS.md) now show **macOS** vs **iOS** minimal examples (list + toolbar vs **`NavigationStack`** + **`ToolbarItem(placement: .topBarTrailing)`**), plus a **wrong vs right** toolbar snippet and placement table so iOS navigation hierarchy issues are not mistaken for BlazeDB bugs.

### Changed

- **Apple platforms (iOS fix):** `PathResolver.defaultDatabaseDirectory()` no longer uses `FileManager.homeDirectoryForCurrentUser` (unavailable on iOS). macOS and iOS now both use **`FileManager.url(for: .applicationSupportDirectory, …)`** + `BlazeDB/` — same relative layout as before on macOS (`~/Library/Application Support/BlazeDB/`).
- **Telemetry default path:** when using default `TelemetryConfiguration()`, metrics now resolve under **`<Application Support>/BlazeDB/metrics/telemetry.blazedb`** instead of **`~/.blazedb/metrics/telemetry.blazedb`**. Documented in [Docs/GettingStarted/DEFAULT_STORAGE_PATHS.md](Docs/GettingStarted/DEFAULT_STORAGE_PATHS.md).
- **Documentation:** Getting Started, HOW_TO_USE, USABILITY_PORTABILITY, API Reference, Developer Guide, and `Docs/README.md` now describe **iOS sandbox** default paths and link to **DEFAULT_STORAGE_PATHS**. Source doc comments updated on `PathResolver`, `TelemetryConfiguration`, `BlazeDBClient+EasyOpen`, and `BlazeDBClient+Convenience`.
- **Tests:** telemetry unit/integration teardown removes the default Application Support metrics file (and legacy `~/.blazedb/...` on **macOS** only) so cleanup matches production and avoids `homeDirectoryForCurrentUser` on iOS.
- **GitHub Actions:** workflow display names now include cadence/trigger (for example **PR Gate (push / pull request)**, **Nightly Confidence (daily)**, **Deep Validation (weekly)**) so the Actions tab matches `Docs/Testing/CI_AND_TEST_TIERS.md`.
- **CI:** Retired redundant legacy weekly macOS-only companion workflow; scheduled Tier2/Tier3 companion coverage lives in `deep-validation.yml`.
- **Package surface simplified:** Published SwiftPM products reduced to `BlazeDB` (umbrella), `BlazeDBCore` (advanced), and **`blazedb`** (CLI). Tool, example, and benchmark executables (HelloBlazeDB, BlazeDoctor, BlazeDump, BlazeInfo, BlazeDBBenchmarks, BasicExample, ReferenceConsumer) are still buildable locally via `swift run <name>` but no longer appear in Xcode's "Add Package Dependencies" picker. If you previously depended on one of these executable products from another package, reference the target directly instead.
- **Direct CRUD is now the documented primary API.** `db.insert(model)`, `db.fetch(T.self, id:)`, `db.fetchAll(T.self)`, `db.update(model)`, `db.upsert(model)`, `db.delete(model)`, and `db.query(T.self)` are the recommended path. `TypedStore` (`db.typed(T.self)`) remains available as an optional scoped handle for view models and service layers.

### Added

- **`DetailedQueryPlan`:** `filterPredicateCount` and `referencedFilterFields` mirror filter metadata previously only available via deprecated `explainCost()` ([#84](https://github.com/Mikedan37/BlazeDB/issues/84)).
- `BlazeDBClient.delete(_:)` typed convenience for `BlazeStorable` models (sync + async).
- **Tier0 regression tests** (`PathResolverDefaultLocationTests`): on Apple platforms, default DB directory and the default telemetry metrics URL layout both resolve under **Application Support/BlazeDB/** (and Linux under **~/.local/share/blazedb**), guarding against `homeDirectoryForCurrentUser` regressions on iOS.

---

## [2.7.4] - 2026-04-08

### Added

- **Android core-path support:** Swift Android imports and `BLAZEDB_LINUX_CORE` wiring so the package builds on Android targets ([#21](https://github.com/Mikedan37/BlazeDB/pull/21)).
- README and **COMPATIBILITY** updates documenting Android core-path expectations ([#25](https://github.com/Mikedan37/BlazeDB/pull/25)).
- **Nightly confidence** and **deep validation** CI workflows; Tier2 failures enforced in nightly; Tier0 graph isolation for filtered test runs; Actions migrated to Node 24 runtimes.
- **README** rewrite and canonical **SYSTEM_MAP** for maintainers.

### Fixed

- **Linux CI:** baseline lane re-enabled; portability for alignment, Darwin-only APIs, and tests across Tier0/Tier1 ([#28](https://github.com/Mikedan37/BlazeDB/pull/28), [#29](https://github.com/Mikedan37/BlazeDB/pull/29)).
- **Linux tests:** `arc4random_buf` replaced with `UInt8.random(in:)` in encryption round-trip tests so all SwiftPM test targets compile on Linux (SwiftPM still builds every test target when filtering — [swiftlang/swift-package-manager#9272](https://github.com/swiftlang/swift-package-manager/issues/9272)).
- **Compression:** explicit v0x03 page reads, WAL-backed compressed writes, per-instance PageStore compression state, availability surfaced in API/docs ([#44](https://github.com/Mikedan37/BlazeDB/pull/44), [#50](https://github.com/Mikedan37/BlazeDB/pull/50), [#52](https://github.com/Mikedan37/BlazeDB/pull/52), [#70](https://github.com/Mikedan37/BlazeDB/pull/70)).
- **Durability / storage:** legacy overflow heuristic gated behind compatibility mode; WAL page index UInt32 conversion guarded; page index allocation stat failures propagated ([#65](https://github.com/Mikedan37/BlazeDB/pull/65)–[#67](https://github.com/Mikedan37/BlazeDB/pull/67)).
- **Query:** planner strategy output aligned with execution; **GROUP BY** validation no longer rejects keys missing from every sampled document (SQL-style single “missing” bucket) ([#68](https://github.com/Mikedan37/BlazeDB/pull/68), [#86](https://github.com/Mikedan37/BlazeDB/pull/86)).
- **Security:** constant-time signature compare overflow trap ([#41](https://github.com/Mikedan37/BlazeDB/pull/41)).
- **Tests:** Swift 6 Sendable in observation flow; pagination portable off Darwin; Tier1Fast Linux signals, explain/corruption assertions, migration reopen threshold, CompleteGC nightly scale ([#23](https://github.com/Mikedan37/BlazeDB/pull/23), [#60](https://github.com/Mikedan37/BlazeDB/pull/60)–[#62](https://github.com/Mikedan37/BlazeDB/pull/62), [#69](https://github.com/Mikedan37/BlazeDB/pull/69), [#85](https://github.com/Mikedan37/BlazeDB/pull/85)); Tier1Fast exclusion list reduced ([#72](https://github.com/Mikedan37/BlazeDB/pull/72)).
- **Tooling:** Swift warning cleanup (nightly noise, vacuum) ([#83](https://github.com/Mikedan37/BlazeDB/pull/83)).

### Changed

- **CI:** PR lane build caching and trim; reduced Tier1 scope on PR with full deterministic lane; CI lane documentation ([#40](https://github.com/Mikedan37/BlazeDB/pull/40), [#42](https://github.com/Mikedan37/BlazeDB/pull/42), [#48](https://github.com/Mikedan37/BlazeDB/pull/48)).
- RLS documentation aligned with current enforcement; OSS check stabilization.

**Full changelog:** https://github.com/Mikedan37/BlazeDB/compare/v2.7.3...v2.7.4

---

## [2.7.3] - 2026-04-03

Tag `v2.7.3` is a narrow snapshot (TypedStore + OSS docs below). **Android, Linux CI parity, compression/WAL work, and later fixes ship in v2.7.4** (changelog section above); prefer `from: "2.7.4"` in SwiftPM.

### Added

- **TypedStore** ergonomic API and tests — typed document storage helpers on top of the dynamic collection surface.

### Changed

- Documentation: finalize OSS-facing surface, remove internal analysis artifacts, align public narrative.
- OSS hygiene: remove maintainer leaks, align CI/Linux docs, OSS-safe Xcode settings.

---

## [2.7.2] - 2026-04-03

### Deprecated

- `BlazeDBClient.replayTransactionLogIfNeeded()` — use `removeLegacyNDJSONTransactionLogFilesIfPresent()` instead (same behavior: removes legacy NDJSON sidecar files only; does not replay binary WAL). The old symbol remains as a forwarding shim with a `renamed:` deprecation fix-it.

### Added

- `BlazeDBClient.removeLegacyNDJSONTransactionLogFilesIfPresent()` — public name for legacy NDJSON sidecar cleanup (replaces misleading `replayTransactionLogIfNeeded()` name; old method deprecated).
- OSS readiness documentation:
  - `Docs/Status/OPEN_SOURCE_READINESS_CHECKLIST.md`
  - `Docs/Status/RELEASE_ROLLBACK.md`
  - `Docs/Status/KEY_MANAGEMENT_AND_COMPATIBILITY.md`
- One-command local OSS verification script: `Scripts/oss-readiness-local.sh`.
- Clean-checkout verification script: `Scripts/verify-clean-checkout.sh`.
- Release-tag buildability probe script: `Scripts/check-release-tag-builds.sh`.
- Cross-version compatibility harness docs and fixture contract:
  - `Docs/Status/COMPATIBILITY_HARNESS.md`
  - `Tests/CompatibilityFixtures/README.md`
  - `BlazeDB_Tier2.CrossVersionExportRestoreHarnessTests`
- Released compatibility fixtures:
  - `Tests/CompatibilityFixtures/v0.1.3/dump.blazedump`
  - `Tests/CompatibilityFixtures/v2.7.0/dump.blazedump`
- External security-review planning and tracking:
  - `Docs/Status/EXTERNAL_SECURITY_REVIEW_PLAN.md`
  - `.github/ISSUE_TEMPLATE/security_review_tracking.md`
- README quickstart verification script:
  - `Scripts/verify-readme-quickstart.sh`
- Weekly macOS Tier2/Tier3 companion CI lane and release-validation workflow updates (companion lane later consolidated into `deep-validation.yml`):
  - `.github/workflows/release.yml`

### Changed

- Golden-path gate coverage:
  - Tier0 golden-path test is enabled (no explicit skip).
  - Tier0/Tier1 golden-path tests now use deterministic restore verification on the restored handle.
  - Health assertion accepts `ok` or `warn` (e.g., post-restore vacuum suggestion).
- `README.md` now links OSS readiness docs and includes explicit non-production warning for `BLAZEDB_BENCHMARK_NO_ENCRYPTION`.
- `CONTRIBUTING.md` now includes `./Scripts/oss-readiness-local.sh` and `./Scripts/verify-clean-checkout.sh` in contributor workflow.
- `Docs/README.md` now distinguishes canonical docs, forward-looking design docs, and archived material; `Docs/Archive/README.md` marks historical content as non-authoritative.
- Hosted CI expectations are now documented as conditional on repository configuration, with local verification commands called out as the fallback source of truth.
- Tier1 naming is now consistently split as `BlazeDB_Tier1Fast`, `BlazeDB_Tier1Extended`, and `BlazeDB_Tier1Perf` in active scripts and maintainer docs.
- `Scripts/verify-clean-checkout.sh` now validates a clean worktree snapshot synced from local branch changes.
- `Examples/HelloBlazeDB/main.swift` now uses a password that satisfies the current password policy, so quickstart succeeds from a clean snapshot.
- `ci.yml` now runs Tier0 and `BlazeDB_Tier1Fast` on push and pull_request clean runners; deeper Tier1 lanes moved to depth/release workflows.
- OSS scripts now summarize warning counts and keep full logs in files to reduce terminal noise.
- Dump verification now includes a legacy hash compatibility path behind explicit opt-in (`allowLegacyHashMismatch`) for cross-version restore validation.
- `SECURITY.md` now includes explicit disclosure/response SLA targets.

### Upgrade Notes

- If your CI expected Tier0 golden-path to be skipped, update it; the test now executes.
- If your automation expected health status to be strictly `ok`, allow `warn` where suggested actions are non-fatal.
- Prefer running `./Scripts/oss-readiness-local.sh` before PR or release tagging.

### Planned

- Distributed modules Swift 6 compliance
- Additional platform support
- Performance optimizations based on real-world usage

---

## [2.7.0] - 2026-03-13

### Changed

- Platform requirements: macOS 15+, iOS 15+ (updated from macOS 14+)
- Always-on AES-256-GCM encryption (cannot be disabled)
- Package cleanup: removed commented-out distributed module references from `Package.swift`
- API behavior: `softDelete` records are hidden from `fetch(id:)`, `fetchAll()`, and queries
- Bug fix: `insertMany` records are immediately visible to queries/fetches
- Bug fix: `deleteMany` returns count of actually deleted records
- New API: `mvccStatusDescription()` (replaces stdout-printing status helper)
- Library hygiene: removed `print()` calls from library code

### Added

- `CODE_OF_CONDUCT.md` (Contributor Covenant v2.1)
- `SECURITY.md` (vulnerability disclosure policy)
- `PublicAPIVerificationTests` (47 tests)

### Removed

- Distributed module stubs from `Package.swift` (code still in repo, excluded from build)
- `README_NEW.md` (outdated)

### Notes

- BlazeDB moved from the early `0.1.x` line to the current `2.x` release line.

---

## [0.1.2] - 2026-01-23

### Fixed

- SwiftPM dependency stability issue by pinning SwiftCBOR to stable `0.6.0`.

## [0.1.1] - 2026-01-23

### Fixed

- Initial SwiftPM dependency stability fix for SwiftCBOR.

## [0.1.0] - 2025-01-23

### Added

- Initial stable embedded database release (ACID, WAL, AES-256-GCM, query builder, migration, import/export).

---

**For detailed information:**
- Usage: `Docs/GettingStarted/HOW_TO_USE_BLAZEDB.md`
- Safety: `Docs/Guarantees/SAFETY_MODEL.md`
- Compatibility: `Docs/COMPATIBILITY.md`
- API Stability: `Docs/API_STABILITY.md`
- Support: `Docs/SUPPORT_POLICY.md`
