//! What a handler's SQL may not do: the refusals SQLite's authorizer
//! makes while it prepares a statement of a project's. One function for
//! the two that ask: the server, for every statement it runs
//! (`authorize` in `storage.zig`), and the build, for every statement it
//! reads in a handler file (`annotation_queries.zig`), so that what the
//! build lets through is what the server takes. A migration is held to
//! refusals of its own (`migrations.authorize`).

const std = @import("std");
const protocol = @import("protocol.zig");
const c = @import("sqlite.zig").c;

/// Whose statement it is: a handler's, or a script of the process's own
/// that makes its tables (`Storage.script_execute`: a test, a benchmark
/// or a simulation), which may make and drop tables and is otherwise
/// held to the same.
pub const By = enum { handler, script };

/// Whether the action is denied, so that the statement is not prepared:
///
/// - any action on a table, index, trigger or view whose name begins
///   with `protocol.table_name_reserved_prefix`: reading or writing it,
///   creating, dropping or altering it, a trigger on it, an index of it,
///   a PRAGMA that names it (`table_info`). A trigger or view of the
///   project's that reads or writes it is denied too: SQLite asks about
///   the actions of the trigger and view bodies a statement runs, when
///   it prepares that statement;
/// - ATTACH and DETACH: another connection's file, or this one's under
///   another name, would reach the table as a table of another schema;
/// - `PRAGMA writable_schema`: with it, a write to `sqlite_master` could
///   redefine the table. Without it SQLite refuses such writes itself;
/// - a table, index, trigger or view made, changed or dropped: tables
///   change in a migration only, which the record knows of
///   (`migrations.zig`). A server whose tables a handler had changed
///   would not start again;
/// - the PRAGMAs that turn a check of the rows off, for every statement
///   after them on the server's one connection: `foreign_keys`,
///   `defer_foreign_keys` (a violation would then fail the COMMIT, which
///   stops the server, and not its statement), `ignore_check_constraints`.
///
/// Everything else is allowed: the authorizer adds refusals, it gives no
/// statement anything SQLite would not.
pub fn denied(
    by: By,
    action: c_int,
    argument_first: [*c]const u8,
    argument_second: [*c]const u8,
) bool {
    return switch (action) {
        c.SQLITE_ATTACH, c.SQLITE_DETACH => true,
        c.SQLITE_PRAGMA => pragma_denied(argument_first) or name_reserved(argument_second),
        // An object's name, and for an index or a trigger its table's.
        c.SQLITE_CREATE_INDEX,
        c.SQLITE_CREATE_TABLE,
        c.SQLITE_CREATE_TEMP_INDEX,
        c.SQLITE_CREATE_TEMP_TABLE,
        c.SQLITE_CREATE_TEMP_TRIGGER,
        c.SQLITE_CREATE_TEMP_VIEW,
        c.SQLITE_CREATE_TRIGGER,
        c.SQLITE_CREATE_VIEW,
        c.SQLITE_DROP_INDEX,
        c.SQLITE_DROP_TABLE,
        c.SQLITE_DROP_TEMP_INDEX,
        c.SQLITE_DROP_TEMP_TABLE,
        c.SQLITE_DROP_TEMP_TRIGGER,
        c.SQLITE_DROP_TEMP_VIEW,
        c.SQLITE_DROP_TRIGGER,
        c.SQLITE_DROP_VIEW,
        => by == .handler or name_reserved(argument_first) or name_reserved(argument_second),
        // The table (or index) first; for READ and UPDATE a column next.
        c.SQLITE_INSERT,
        c.SQLITE_DELETE,
        c.SQLITE_READ,
        c.SQLITE_UPDATE,
        c.SQLITE_ANALYZE,
        c.SQLITE_REINDEX,
        => name_reserved(argument_first),
        c.SQLITE_CREATE_VTABLE,
        c.SQLITE_DROP_VTABLE,
        => by == .handler or name_reserved(argument_first),
        // The database's name first, the table's next.
        c.SQLITE_ALTER_TABLE => by == .handler or name_reserved(argument_second),
        else => false,
    };
}

/// The name begins with the reserved prefix, in any case. Null (an
/// argument the action does not have) is no name.
fn name_reserved(name: [*c]const u8) bool {
    if (name == null) return false;
    return std.ascii.startsWithIgnoreCase(
        std.mem.span(name),
        protocol.table_name_reserved_prefix,
    );
}

fn pragma_denied(name: [*c]const u8) bool {
    if (name == null) return true;
    const pragmas = [_][]const u8{
        "writable_schema",
        "foreign_keys",
        "defer_foreign_keys",
        "ignore_check_constraints",
    };
    for (pragmas) |pragma| {
        if (std.ascii.eqlIgnoreCase(std.mem.span(name), pragma)) return true;
    }
    return false;
}
