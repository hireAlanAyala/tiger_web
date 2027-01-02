//! What the build holds the SQL of a Zig and a Rust action to, call by
//! call, as it holds a TypeScript one's (`annotation_sql.calls_check`,
//! `annotation_query_limit.zig`):
//!
//! - a lifecycle runs what it may, and no REPLACE;
//! - a statement is no longer than the server runs;
//! - SQL is text. A file is UTF-8, but a string of Zig may say
//!   other bytes with an escape (`\xff`). Rust has no such escape in a
//!   string, and one of TypeScript's that is no character is U+FFFD;
//! - a list's SQL ends with a `LIMIT` whose value is a number.
//!
//! Each language's reader gives its calls (`annotation_zig_phases.zig`,
//! `annotation_rust.zig`); what they are held to is here, once. In Zig a
//! helper's calls are held to it too (`annotation_zig_helpers.zig`). A call
//! whose SQL is not written out in the file is passed over.

const std = @import("std");
const assert = std.debug.assert;

const annotation_query_limit = @import("annotation_query_limit.zig");
const diagnostic = @import("build_diagnostic.zig");
const rust = @import("annotation_rust.zig");
const scanner = @import("annotation_scanner.zig");
const sql_calls = @import("annotation_sql.zig");
const zig_helpers = @import("annotation_zig_helpers.zig");
const zig_phases = @import("annotation_zig_phases.zig");

const Annotation = scanner.Annotation;
const Span = diagnostic.Span;

/// A call that runs SQL, in any language whose compiler reads it after the
/// build does.
pub const Call = struct {
    /// Its SQL, whole, and the argument that gives it.
    sql: []const u8,
    argument: Span,
    /// That argument is one string, and nothing else.
    plain: bool,
    /// The call reads a list: `query_all`.
    list: bool,
    /// The values given for its parameters, when they are written out.
    values: ?u32,

    /// In the order they are written: a parser's is another.
    pub fn before(_: void, a: Call, b: Call) bool {
        return a.argument.start < b.argument.start;
    }
};

/// The calls `ann`'s own function makes on the database it is given.
pub fn calls_read(
    arena: std.mem.Allocator,
    ann: *const Annotation,
    code: []const u8,
) error{OutOfMemory}![]const Call {
    assert(ann.binding == .function);
    if (rust.rust_file(ann.file)) return rust.calls_read(arena, ann, code);
    return zig_phases.calls_read(arena, ann, code);
}

/// Every [prefetch], [handle] and [worker] that runs beside the server and
/// is not in TypeScript, and the helpers of those in Zig.
pub fn check(
    arena: std.mem.Allocator,
    diagnostics: *diagnostic.List,
    annotations: []const Annotation,
    files: []const scanner.CodeRecord,
) error{OutOfMemory}!void {
    for (annotations) |*ann| {
        if (!ann.zig_in_process or ann.binding != .function) continue;
        switch (ann.phase) {
            .prefetch, .execute, .worker => {},
            .translate, .render, .cron => continue,
        }
        const code = files[ann.file_index].code;
        for (try calls_read(arena, ann, code)) |*call| {
            call_check(diagnostics, ann, call, switch (ann.phase) {
                .worker => .lifecycle_reader,
                else => if (string_read(code, call)) .scanner else .nobody,
            });
        }
    }
    for (try zig_helpers.helpers_read(arena, annotations, files)) |*helper| {
        for (helper.calls) |*call| call_check(diagnostics, &helper.as, call, .nobody);
    }
}

/// Who has said already that a lifecycle may not run a statement, so that it
/// is not said twice.
const Said = enum {
    /// The reader of a worker (`annotation_zig_phases.zig`).
    lifecycle_reader,
    /// The scanner's `sql_check`, where the string stands. It does not see a
    /// REPLACE after another word.
    scanner,
    nobody,
};

/// Whether the scanner reads this call's SQL where it stands: its first
/// string begins as SQL, and is no text that begins in a constant or on a
/// line of its own. One that goes on with another it does not read.
fn string_read(code: []const u8, call: *const Call) bool {
    if (code[call.argument.start] != '"') return false;
    var strings = scanner.SqlStringIterator.init(code, call.argument, '"');
    const first = strings.next() orelse return false;
    return Span.of(code, first).start == call.argument.start + 1;
}

fn call_check(
    diagnostics: *diagnostic.List,
    ann: *const Annotation,
    call: *const Call,
    said: Said,
) void {
    const refused = sql_calls.statement_refused(ann.phase, call.sql);
    switch (said) {
        .lifecycle_reader => if (refused != null) return,
        .scanner => if (refused == .write_replace) say(diagnostics, .write_replace, ann, call),
        .nobody => sql_calls.statement_check(diagnostics, ann.*, call.argument, call.sql),
    }
    if (call.sql.len > sql_calls.text_max) say(diagnostics, .sql_too_long, ann, call);
    // And the facts keep a prefetch's, in JSON, which holds no other bytes
    // (`compile_facts_scan.round`).
    if (!std.unicode.utf8ValidateSlice(call.sql)) say(diagnostics, .sql_not_utf8, ann, call);
    if (refused != null or !call.list) return;
    switch (annotation_query_limit.limit_read(call.sql)) {
        .fixed => {},
        .missing => say(diagnostics, .query_all_without_limit, ann, call),
        .computed => say(diagnostics, .query_all_limit_not_number, ann, call),
    }
}

fn say(
    diagnostics: *diagnostic.List,
    kind: diagnostic.Kind,
    ann: *const Annotation,
    call: *const Call,
) void {
    diagnostics.add(diagnostic.make(kind, ann.file_index, call.argument, .{
        .annotation = ann.span,
    }));
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;
const Refused = struct { diagnostic.Kind, []const u8 };

fn refusals_expect(
    path: []const u8,
    source: []const u8,
    expected: []const Refused,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var diagnostics: diagnostic.List = .{};
    var annotations = std.ArrayList(Annotation).init(arena);
    _ = try scanner.file_scan(arena, &diagnostics, 0, source, path, &annotations);
    for (annotations.items) |*ann| ann.zig_in_process = true;
    const file: scanner.CodeRecord = .{ .path = path, .code = source };
    try check(arena, &diagnostics, annotations.items, &.{file});
    errdefer std.debug.print("{s}\n", .{source});
    try testing.expectEqual(expected.len, diagnostics.errors_total);
    for (expected, diagnostics.errors[0..expected.len]) |wanted, found| {
        const kind, const at = wanted;
        try testing.expectEqual(kind, found.kind);
        try testing.expectEqualStrings(at, found.span.text(source));
    }
}

const zig_prefetch = "// [prefetch] .a\n" ++
    "pub fn prefetch(ctx: R, db: *t.Storage) t.Queries(P) {\n";
const zig_handle = "// [handle] .a\npub fn handle(ctx: C, db: *t.Db) t.HandleResult {\n";

test "native sql: a list in Zig has its most rows in its SQL" {
    const head = zig_prefetch ++ "    return .{ .rows = db.query_all(Row, 9, ";
    const tail = ", .{}) };\n}\n";
    const none = "\"SELECT id FROM a\"";
    try refusals_expect("src/a.zig", head ++ none ++ tail, &.{
        .{ .query_all_without_limit, none },
    });
    const computed = "\"SELECT id FROM a LIMIT ?1\"";
    try refusals_expect("src/a.zig", head ++ computed ++ tail, &.{
        .{ .query_all_limit_not_number, computed },
    });
    try refusals_expect("src/a.zig", head ++ "\"SELECT id FROM a LIMIT 9\"" ++ tail, &.{});
    // In pieces, and in a constant: read whole.
    const pieces = "\"SELECT id \" ++ \"FROM a\"";
    try refusals_expect("src/a.zig", head ++ pieces ++ tail, &.{
        .{ .query_all_without_limit, pieces },
    });
    const constant = "const all = \"SELECT id FROM a LIMIT 9\";\n";
    try refusals_expect("src/a.zig", constant ++ head ++ "all" ++ tail, &.{});
    // One row asks for none.
    const one = zig_prefetch ++ "    return .{ .row = db.query(Row, " ++ none ++ tail;
    try refusals_expect("src/a.zig", one, &.{});
    // A worker's, too.
    const worker = "// [worker] .w\n// timeout 5s\n// failed .f\n" ++
        "pub fn w(ctx: t.WorkerContext(D), db: *t.ReadDb) !void {\n" ++
        "    _ = db.query_all(Row, 9, " ++ none ++ ", .{});\n}\n";
    try refusals_expect("src/a.zig", worker, &.{.{ .query_all_without_limit, none }});
}

test "native sql: SQL in Zig is UTF-8, whatever its escapes" {
    const head = zig_prefetch ++ "    return .{ .row = db.query(Row, ";
    const byte = "\"SELECT '\\xff'\"";
    // Half of a letter, and one whose halves are in two strings.
    const half = "\"SELECT '\\xc3'\"";
    const halves = "\"SELECT '\\xc3\" ++ \"\\xa9'\"";
    // One trip, and two: the server does not know `mark`.
    for ([_][]const u8{ ", .{}) };\n}\n", ", .{mark}) };\n}\n" }) |tail| {
        for ([_][]const u8{ byte, half }) |refused| {
            const source = try std.mem.concat(testing.allocator, u8, &.{ head, refused, tail });
            defer testing.allocator.free(source);

            try refusals_expect("src/a.zig", source, &.{.{ .sql_not_utf8, refused }});
        }
        for ([_][]const u8{ "\"SELECT '\\xc3\\xa9'\"", halves, "\"SELECT x'ff'\"" }) |taken| {
            const source = try std.mem.concat(testing.allocator, u8, &.{ head, taken, tail });
            defer testing.allocator.free(source);

            try refusals_expect("src/a.zig", source, &.{});
        }
    }
    // A write, and what a worker reads.
    const write = "\"DELETE FROM a WHERE b = '\\xff'\"";
    const handle = zig_handle ++ "    db.execute(" ++ write ++
        ", .{}, .{});\n    return .{ .status = .ok };\n}\n";
    try refusals_expect("src/a.zig", handle, &.{.{ .sql_not_utf8, write }});
    const worker = "// [worker] .w\n// timeout 5s\n// failed .f\n" ++
        "pub fn w(ctx: t.WorkerContext(D), db: *t.ReadDb) !void {\n" ++
        "    _ = db.query(Row, " ++ byte ++ ", .{});\n}\n";
    try refusals_expect("src/a.zig", worker, &.{.{ .sql_not_utf8, byte }});
}

test "native sql: a write in Zig replaces no rows, and is a write" {
    const head = zig_handle ++ "    db.execute(";
    const tail = ", .{}, .{});\n    return .{ .status = .ok };\n}\n";
    for ([_][]const u8{
        "\"INSERT OR REPLACE INTO a VALUES (1)\"",
        "\"REPLACE INTO a VALUES (1)\"",
        "\"UPDATE OR \" ++ \"REPLACE a SET b = 1\"",
    }) |replaces| {
        const source = try std.mem.concat(testing.allocator, u8, &.{ head, replaces, tail });
        defer testing.allocator.free(source);

        try refusals_expect("src/a.zig", source, &.{.{ .write_replace, replaces }});
    }
    // Said of the whole, when its first string does not begin as SQL: the
    // scanner says nothing of the second.
    const joined = "\"\" ++ \"SELECT 1\"";
    try refusals_expect("src/a.zig", head ++ joined ++ tail, &.{
        .{ .handle_sql_not_write, joined },
    });
    const write = "\"INSERT INTO a \" ++\n        \"SELECT id FROM b\"";
    try refusals_expect("src/a.zig", head ++ write ++ tail, &.{});
    // The handle's own name for its database.
    const named = "// [handle] .a\npub fn handle(ctx: C, storage: *t.Db) t.HandleResult {\n" ++
        "    storage.execute(";
    const replace = "\"INSERT OR REPLACE INTO a VALUES (1)\"";
    try refusals_expect("src/a.zig", named ++ replace ++ tail, &.{.{ .write_replace, replace }});
    const read = "const read = \"SELECT 1\";\n" ++ head ++ "read" ++ tail;
    try refusals_expect("src/a.zig", read, &.{.{ .handle_sql_not_write, "read" }});
    // Said where the string stands, and not here again.
    try refusals_expect("src/a.zig", head ++ "\"SELECT 1\"" ++ tail, &.{});
    const long = "\"UPDATE a SET b = '" ++ "x" ** sql_calls.text_max ++ "'\"";
    try refusals_expect("src/a.zig", head ++ long ++ tail, &.{.{ .sql_too_long, long }});
}

test "native sql: Rust's calls are held to the same" {
    const rust_handle = "// [handle] .a\n" ++
        "pub fn handle(ctx: &HandleCtx<Data, P>, db: &mut WriteDb) -> Outcome<Status> {\n";
    const replaces = "r#\"INSERT OR REPLACE INTO a VALUES (?1)\"#";
    const write = rust_handle ++ "    db.execute(" ++ replaces ++
        ", params![ctx.id], Rows::Any);\n    Outcome::of(Status::Ok)\n}\n";
    try refusals_expect("src/a.rs", write, &.{.{ .write_replace, replaces }});

    const none = "\"SELECT id FROM a\"";
    const list = "// [prefetch] .a\n" ++
        "pub fn prefetch(_: &PrefetchCtx<Data>, db: &mut PrefetchDb) -> P {\n" ++
        "    P { rows: db.query_all(" ++ none ++ ", params![]) }\n}\n";
    try refusals_expect("src/a.rs", list, &.{.{ .query_all_without_limit, none }});
}
