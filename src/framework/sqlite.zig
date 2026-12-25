//! SQLite's C interface, for every file that calls it: `storage.zig`
//! (the server's connection), `migrations.zig` (what may change the
//! database's tables) and the build's check of a project's migrations.
//! One `@cImport`, so that a `*c.sqlite3` is one type in all of them.

const std = @import("std");
const builtin = @import("builtin");

pub const c = @cImport({
    @cInclude("sqlite3.h");
    // Zig shim: wraps SQLITE_TRANSIENT calls in C inline functions.
    // Zig's c_translation can't cast -1 to a function pointer on macOS
    // (alignment enforced). See vendor/sqlite3/sqlite3_zig.h.
    @cInclude("sqlite3_zig.h");
});

/// What only a test does to the database's code (a death at COMMIT,
/// `test_die_at_commit` in `storage.zig`; a copy of the files between
/// two steps of a migration, `test_stop` in `migrations.zig`): on in
/// test builds, and in an executable whose root file asks for it (`pub
/// const storage_test_hooks = true;`, `fuzz_tests.zig`), as
/// `marks.enabled` is: its fuzzers drive a server through it. Off in
/// every server a user runs.
pub const test_hooks = builtin.is_test or
    (if (@hasDecl(@import("root"), "storage_test_hooks"))
        @import("root").storage_test_hooks
    else
        false);

/// The text SQLite has for the connection's last error, until the next
/// call on it.
pub fn error_message(db: *c.sqlite3) []const u8 {
    return std.mem.span(c.sqlite3_errmsg(db));
}
