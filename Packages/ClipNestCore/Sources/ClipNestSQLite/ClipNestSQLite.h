#pragma once
#include <stddef.h>
#include <sqlite3.h>

// Short-lived app extensions frequently hand the store back to the main app.
// Flush a small WAL before asking SQLite to retain it for the next connection.
// Larger logs and unsupported VFSes use SQLite's normal checkpoint on close.
static inline void clipnest_prepare_close(sqlite3 *db) {
    sqlite3_file *journal = NULL;
    sqlite3_int64 bytes = 0;
    if (!sqlite3_get_autocommit(db) ||
        sqlite3_file_control(db, "main", SQLITE_FCNTL_JOURNAL_POINTER, &journal) != SQLITE_OK ||
        !journal || !journal->pMethods) {
        return;
    }
    const sqlite3_io_methods *io = journal->pMethods;
    if (io->xFileSize(journal, &bytes) == SQLITE_OK && bytes > 0 && bytes < 1024 * 1024 &&
        io->xSync(journal, SQLITE_SYNC_NORMAL) == SQLITE_OK) {
        int enabled;
        sqlite3_db_config(db, SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, 1, &enabled);
    }
}
