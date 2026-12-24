#ifndef BLAZEDB_H
#define BLAZEDB_H

/*
 * BlazeDB stable C ABI (v1)
 *
 * Compatibility rule: once published, function signatures and behavior never
 * change. Evolve only by adding functions, enum values, flags, or versioned
 * option structs (e.g. blazedb_open_ex). Never redefine what an argument means.
 *
 * Byte semantics:
 *   - Keys are UTF-8 C strings (NUL-terminated).
 *   - Values are arbitrary binary blobs; the library never interprets them.
 *   - get returns exactly the bytes put stored.
 *
 * Password (v1):
 *   - password == NULL or password == "" → open fails (NULL). Do not overload
 *     NULL later for plaintext; use blazedb_open_ex when that exists.
 *
 * Memory:
 *   - On BLAZEDB_OK, blazedb_get allocates; caller must blazedb_free the buffer.
 *   - blazedb_free(NULL) is a no-op.
 *
 * Handles:
 *   - A handle is valid from blazedb_open until blazedb_close. It is not an
 *     address: never dereference it. Handle values are never reused within a
 *     process.
 *   - blazedb_close is idempotent: NULL, closed and never-issued handles are
 *     ignored. put/get/delete on them return BLAZEDB_INVALID_ARGUMENT.
 *   - blazedb_close may run concurrently with other calls on the handle. It
 *     first invalidates the handle, so new calls return
 *     BLAZEDB_INVALID_ARGUMENT. It then waits for the calls in progress, which
 *     complete normally, and closes the database.
 *   - A repeated blazedb_close does not wait: it may return before the first has
 *     finished closing the database.
 *   - Buffers from blazedb_get stay valid after blazedb_close and still need
 *     blazedb_free.
 *
 * Open errors:
 *   - blazedb_last_error and blazedb_last_error_message describe the most recent
 *     blazedb_open on the calling thread. No other function changes them.
 *   - Both are per thread: call them on the thread that called blazedb_open. A
 *     Go program needs runtime.LockOSThread around the calls.
 *   - The library owns the message. Do not free it. It is valid until the next
 *     blazedb_open on the same thread or until that thread ends.
 *   - Branch on the code. The text may change between releases.
 */

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct BlazeDB BlazeDB;
typedef struct BlazeDBIterator BlazeDBIterator; /* reserved; no functions in v1 */

typedef enum {
    BLAZEDB_OK = 0,
    BLAZEDB_NOT_FOUND = 1,
    BLAZEDB_IO_ERROR = 2,
    BLAZEDB_CORRUPT = 3,
    BLAZEDB_INVALID_ARGUMENT = 4,
    BLAZEDB_AUTH_FAILED = 5,
    BLAZEDB_INTERNAL_ERROR = 6,
    BLAZEDB_UNSUPPORTED_VERSION = 7 /* only from blazedb_last_error */
} BlazeDBResult;

/**
 * Open or create an encrypted database at path. Returns NULL on failure;
 * blazedb_last_error then says why.
 */
BlazeDB *blazedb_open(const char *path, const char *password);

/**
 * Result of the most recent blazedb_open on the calling thread. BLAZEDB_OK after
 * a success, or when this thread has not called blazedb_open.
 *
 *   BLAZEDB_AUTH_FAILED          Wrong password. An altered catalog (.meta), or an
 *                                altered or lost salt (.salt), can look the same.
 *   BLAZEDB_CORRUPT              A database file is damaged or missing, or the
 *                                file is not a BlazeDB database. Also a wrong
 *                                password for a database whose catalog is not
 *                                signed, which 2.8.2 could leave after a restore.
 *   BLAZEDB_UNSUPPORTED_VERSION  The format version is not supported or cannot be
 *                                read.
 *   BLAZEDB_IO_ERROR             Permission or I/O error, or the database is
 *                                already open.
 *   BLAZEDB_INVALID_ARGUMENT     NULL or empty argument, weak password, or a path
 *                                that cannot be used: its parent directory is
 *                                missing or cannot be reached, or it contains
 *                                ".." after a relative path was made absolute.
 *   BLAZEDB_INTERNAL_ERROR       Any other failure; see the message. A later
 *                                release may give such a failure a more specific
 *                                code, so treat an unknown code as a failure.
 */
BlazeDBResult blazedb_last_error(void);

/**
 * UTF-8 detail for blazedb_last_error. Never NULL; "" when the code is
 * BLAZEDB_OK. The library never puts the password in it. It can contain file
 * paths and line breaks.
 */
const char *blazedb_last_error_message(void);

/** Close a database opened with blazedb_open. NULL, closed and never-issued handles are ignored. */
void blazedb_close(BlazeDB *db);

/** Store opaque bytes under key. Overwrites any previous value. */
BlazeDBResult blazedb_put(
    BlazeDB *db,
    const char *key,
    const void *data,
    size_t length
);

/**
 * Fetch opaque bytes for key.
 * On BLAZEDB_OK: *data is malloc'd; caller must blazedb_free(*data).
 * On error: if data/length non-NULL, sets *data = NULL and *length = 0.
 */
BlazeDBResult blazedb_get(
    BlazeDB *db,
    const char *key,
    void **data,
    size_t *length
);

/** Delete key. Returns BLAZEDB_OK even if the key was already absent. */
BlazeDBResult blazedb_delete(BlazeDB *db, const char *key);

/** Free a buffer returned by blazedb_get. NULL is ignored. */
void blazedb_free(void *ptr);

#ifdef __cplusplus
}
#endif

#endif /* BLAZEDB_H */
