//! Every SQL statement of every handler, prepared by SQLite against the
//! tables `schema.sql` makes (`annotation_migrations.zig`), and never
//! run: what SQLite does not prepare there, the server could not run
//! either, and it would say so only when a request came for it.
//!
//! The build and the server agree, because the same things decide in
//! both: the same SQLite with the same options (`build_project.
//! sqlite_link`), tables made of the same `schema.sql`, which a start
//! holds the database to, the same refusals (`framework/authorizer.zig`)
//! and foreign keys on. So nothing here knows SQL's rules: it asks
//! SQLite, and turns its answer into a place in the developer's file.
//!
//! What is read:
//!
//! - a sidecar's `db.query`, `db.queryAll` and `db.execute` in a
//!   [prefetch], a [handle] and a [worker], a cron's among them: all of
//!   its SQL, as `annotation_sql.zig` requires each to be written out. A
//!   sidecar's [render] has no database. A call's values are counted
//!   too, when its text says how many there are (`values_count`): the
//!   server refuses a statement given another number than it has
//!   parameters.
//! - a Zig handler's `query`, `query_all` and `execute` with the SQL
//!   written out as an argument. One that names a constant (`sql.orders.
//!   insert`) is passed over: the scanner reads the file and does not
//!   evaluate Zig. Its values are not counted.
//!
//! What preparing does not find: a value a constraint refuses, a name
//! spelt right and meant otherwise, a row's column the handler reads
//! under another name. A statement another check has refused is not
//! prepared.

const std = @import("std");
const assert = std.debug.assert;

const annotation_migrations = @import("annotation_migrations.zig");
const authorizer = @import("framework/authorizer.zig");
const body_checks = @import("annotation_body_checks.zig");
const diagnostic = @import("build_diagnostic.zig");
const migrations = @import("framework/migrations.zig");
const scanner = @import("annotation_scanner.zig");
const sql_calls = @import("annotation_sql.zig");
const sqlite = @import("framework/sqlite.zig");
const c = sqlite.c;

const Annotation = scanner.Annotation;
const Database = annotation_migrations.Database;
const Span = diagnostic.Span;
const Tables = annotation_migrations.Tables;
const Token = annotation_migrations.Token;

/// The longest name a near one is looked for, in bytes. What it bounds:
/// the three rows of `distance`. A longer name is listed, not matched.
const near_name_max = 64;

/// The names listed for a name that is not there, and the width a line of
/// them is broken at. A list is there to find a name in: a schema of
/// hundreds is read in its file.
const listed_max = 60;
const listed_width = 90;

const Checker = struct {
    arena: std.mem.Allocator,
    diagnostics: *diagnostic.List,
    files: []const diagnostic.File,
    tables: Tables,
    /// The tables before the newest migration: made when the first
    /// statement fails, and null when there are none.
    before: union(enum) { unmade, none, made: Database } = .unmade,
    /// The migration that last changed each table asked about.
    changed: std.StringHashMapUnmanaged(?usize) = .{},
    /// Whose SQL is being read.
    by: authorizer.By = .handler,
};

/// Prepare every statement of the handlers, and say each that cannot be.
pub fn check(
    arena: std.mem.Allocator,
    diagnostics: *diagnostic.List,
    annotations: []const Annotation,
    files: []const diagnostic.File,
    tables: Tables,
) !void {
    var checker: Checker = .{
        .arena = arena,
        .diagnostics = diagnostics,
        .files = files,
        .tables = tables,
    };
    defer if (checker.before == .made) checker.before.made.close();

    connection_ready(tables.made);
    for (annotations) |ann| {
        const adapter = scanner.find_adapter(ann.file) orelse unreachable;
        const function = switch (ann.binding) {
            .function => |function| function,
            .none, .skipped, .refused => continue,
        };
        const content = files[ann.file_index].content;
        const prefix = adapter.comment_prefix;
        switch (adapter.runtime) {
            .sidecar => switch (ann.phase) {
                .prefetch, .execute, .worker => {
                    checker.by = if (ann.phase == .worker) .worker else .handler;
                    var calls = sql_calls.CallIterator.init(content, function.body, prefix);
                    while (calls.next()) |call| {
                        try sidecar_call_check(&checker, ann, content, function.body, prefix, call);
                    }
                },
                .translate, .render, .cron => {},
            },
            .native => switch (ann.phase) {
                .prefetch, .execute, .render => {
                    checker.by = .handler;
                    var literals = NativeLiterals.init(content, function.body, prefix);
                    while (literals.next()) |start| {
                        try literal_check(&checker, ann, content, start, function.body.end, null);
                    }
                },
                .translate, .worker, .cron => {},
            },
        }
    }
}

/// What the server does to its connection before it runs a handler's SQL
/// (`Storage.ready`).
fn connection_ready(database: Database) void {
    migrations.foreign_keys_set(database.db, true);
    authorizer_set(database, true);
}

fn authorizer_set(database: Database, on: bool) void {
    const code = c.sqlite3_set_authorizer(database.db, if (on) authorize else null, null);
    assert(code == c.SQLITE_OK);
}

/// `Storage.authorize`, of which this is the part that refuses.
fn authorize(
    user_data: ?*anyopaque,
    action: c_int,
    argument_first: [*c]const u8,
    argument_second: [*c]const u8,
    _: [*c]const u8,
    _: [*c]const u8,
) callconv(.c) c_int {
    assert(user_data == null);
    // By nobody: the checker's own, which reads names.
    const by = authorizer.statement_by() orelse .handler;
    const refused = authorizer.denied(by, action, argument_first, argument_second);
    return if (refused) c.SQLITE_DENY else c.SQLITE_OK;
}

// =====================================================================
// The statements of a handler
// =====================================================================

/// The values a call gives, and where it is named.
const Values = struct { call: Span, count: u32 };

fn sidecar_call_check(
    checker: *Checker,
    ann: Annotation,
    content: []const u8,
    body: Span,
    line_comment: []const u8,
    call: sql_calls.Call,
) !void {
    var buffer: [sql_calls.text_max]u8 = undefined;
    // One that is not a literal is refused as that (`sql_not_literal`).
    const literal = sql_calls.argument_sql(content, call.argument, line_comment, &buffer) catch
        return;
    const count = sql_calls.values_count(content, call.argument.stop, body.end, line_comment);
    const values: ?Values = if (count) |known| .{ .call = call.name, .count = known } else null;
    try literal_check(checker, ann, content, literal.span.start, body.end, values);
}

/// The SQL a Zig handler writes out as an argument of a call that runs
/// it: where each literal starts.
const NativeLiterals = struct {
    content: []const u8,
    line_comment: []const u8,
    tokens: body_checks.CodeTokenIterator,

    fn init(content: []const u8, body: Span, line_comment: []const u8) NativeLiterals {
        const code = content[0..body.end];
        return .{
            .content = code,
            .line_comment = line_comment,
            .tokens = .{ .body = code, .pos = body.start, .line_comment = line_comment },
        };
    }

    fn next(literals: *NativeLiterals) ?usize {
        const code = literals.content;
        while (literals.tokens.next()) |token| {
            if (!token.member) continue;
            const word = code[token.start..token.end];
            const runs_sql = for ([_][]const u8{ "query", "query_all", "execute" }) |name| {
                if (std.mem.eql(u8, word, name)) break true;
            } else false;
            if (!runs_sql or token.end == code.len or code[token.end] != '(') continue;
            if (literals.argument_find(token.end + 1)) |start| return start;
        }
        return null;
    }

    /// The first argument from `from` that is a string and nothing else.
    fn argument_find(literals: *const NativeLiterals, from: usize) ?usize {
        const code = literals.content;
        var depth: u32 = 0;
        var begins = true;
        var pos = from;
        while (pos < code.len) {
            pos = sql_calls.space_skip(code, pos, code.len, literals.line_comment);
            if (pos == code.len) return null;
            const char = code[pos];
            if (char == '"' or char == '\'') {
                const start = pos;
                pos = body_checks.skip_string_literal(code, pos);
                const after = sql_calls.space_skip(code, pos, code.len, literals.line_comment);
                const ends = after < code.len and (code[after] == ',' or code[after] == ')');
                if (begins and ends and char == '"') return start;
                begins = false;
                continue;
            }
            if (char == ')' and depth == 0) return null;
            if (char == '(' or char == '[' or char == '{') depth += 1;
            if (char == ')' or char == ']' or char == '}') depth -|= 1;
            begins = char == ',' and depth == 0;
            pos += 1;
        }
        return null;
    }
};

/// A statement as the file writes it: its value, and for each byte of it
/// the place in the file it was written at.
const Statement = struct {
    ann: Annotation,
    text: []const u8,
    offsets: []const u32,
    /// Past the literal's last byte: its closing quote.
    stop: u32,

    /// The part of the file that wrote these bytes of the value.
    fn span(statement: *const Statement, part: Span) Span {
        assert(part.start < part.end);
        assert(part.end <= statement.text.len);
        const end = if (part.end < statement.text.len)
            statement.offsets[part.end]
        else
            statement.stop;
        return .{ .start = statement.offsets[part.start], .end = end };
    }
};

/// The statement of the literal whose opening quote is at `start`.
fn literal_check(
    checker: *Checker,
    ann: Annotation,
    content: []const u8,
    start: usize,
    end: usize,
    values: ?Values,
) !void {
    var buffer: [sql_calls.text_max]u8 = undefined;
    var offsets: [sql_calls.text_max]u32 = undefined;
    const quote = content[start];
    const part = sql_calls.part_decode(content, start + 1, end, quote, &buffer, &offsets) catch
        return;
    if (part.substitution) return;
    const text = buffer[0..part.len];
    // Said already, each in its own words.
    if (sql_calls.statement_refused(ann.phase, text) != null) return;
    if (scanner.sql_names_reserved(text)) return;

    const statement: Statement = .{
        .ann = ann,
        .text = text,
        .offsets = offsets[0..part.len],
        .stop = @intCast(part.stop),
    };
    switch (try prepare(checker, checker.tables.made, text)) {
        .failed => |failure| try failure_say(checker, &statement, failure),
        .parameters => |parameters| {
            const given = values orelse return;
            if (given.count == parameters) return;
            const name = try std.fmt.allocPrint(
                checker.arena,
                "its SQL has {d} parameter{s} and it gives {d} value{s}",
                .{ parameters, plural(parameters), given.count, plural(given.count) },
            );
            checker.diagnostics.add(diagnostic.make(
                .sql_values_count,
                ann.file_index,
                given.call,
                .{ .annotation = ann.span, .name = name },
            ));
        },
    }
}

fn plural(count: u32) []const u8 {
    return if (count == 1) "" else "s";
}

const Failure = struct {
    /// SQLite's words.
    message: []const u8,
    /// The byte of the statement they are about, when SQLite says.
    offset: ?usize,
    /// It is refused for what it asks for (`authorizer.refused`).
    refused: ?authorizer.SideEffect = null,
};

const Prepared = union(enum) { parameters: u32, failed: Failure };

/// Ask SQLite. The statement is finalized and never stepped.
fn prepare(checker: *const Checker, database: Database, sql: []const u8) !Prepared {
    assert(sql.len > 0);
    authorizer.statement_begin(checker.by);
    defer authorizer.statement_end();

    var stmt: ?*c.sqlite3_stmt = null;
    const code = c.sqlite3_prepare_v2(database.db, sql.ptr, @intCast(sql.len), &stmt, null);
    defer _ = c.sqlite3_finalize(stmt);

    if (code != c.SQLITE_OK) {
        const offset = c.sqlite3_error_offset(database.db);
        return .{ .failed = .{
            .message = try checker.arena.dupe(u8, sqlite.error_message(database.db)),
            .offset = if (offset < 0) null else @intCast(offset),
            .refused = authorizer.refused(),
        } };
    }
    return .{ .parameters = @intCast(c.sqlite3_bind_parameter_count(stmt)) };
}

fn prepares(checker: *const Checker, database: Database, sql: []const u8) !bool {
    return try prepare(checker, database, sql) == .parameters;
}

// =====================================================================
// What a statement that cannot be prepared is told
// =====================================================================

/// A name SQLite did not find.
const Missing = struct {
    what: enum { column, table },
    /// Without what qualifies it.
    name: []const u8,
    /// The table it was looked for in, when SQLite says.
    table: ?[]const u8,
};

fn missing_read(message: []const u8) ?Missing {
    const column = "no such column: ";
    const table = "no such table: ";
    const no_column = " has no column named ";
    if (std.mem.startsWith(u8, message, column)) {
        // A text in double quotes: SQLite's own words say what to write.
        if (message[column.len..].len == 0 or message[column.len] == '"') return null;
        return .{ .what = .column, .name = unqualified(message[column.len..]), .table = null };
    }
    if (std.mem.startsWith(u8, message, table)) {
        return .{ .what = .table, .name = unqualified(message[table.len..]), .table = null };
    }
    if (!std.mem.startsWith(u8, message, "table ")) return null;
    const at = std.mem.indexOf(u8, message, no_column) orelse return null;
    if (at < "table ".len) return null;
    return .{
        .what = .column,
        .name = message[at + no_column.len ..],
        .table = message["table ".len..at],
    };
}

fn unqualified(name: []const u8) []const u8 {
    const point = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name;
    return name[point + 1 ..];
}

fn failure_say(checker: *Checker, statement: *const Statement, failure: Failure) !void {
    const arena = checker.arena;
    const tokens = try annotation_migrations.tokens_of(arena, statement.text);
    if (failure.refused) |effect| return refused_say(checker, statement, tokens, failure, effect);
    if (try object_broken(checker, statement, tokens)) |object| {
        const words = try std.fmt.allocPrint(arena, "{s}, in {s}", .{ failure.message, object });
        return general_say(checker, statement, tokens, .{ .message = words, .offset = null }, true);
    }
    const missing = missing_read(failure.message) orelse
        return general_say(checker, statement, tokens, failure, false);
    const at = for (tokens) |token| {
        if (token.span.end <= failure.offset orelse 0) continue;
        if (token.is(statement.text, missing.name)) break token;
    } else return general_say(checker, statement, tokens, failure, false);

    const objects = if (missing.what == .table)
        try tables_all(checker)
    else
        try tables_named(checker, statement, tokens, missing.table);
    const removed = try removed_place(checker, statement, missing.name);
    const near = if (removed == null)
        try near_find(checker, statement, tokens, at, missing, objects)
    else
        null;
    const what = @tagName(missing.what);
    const name = if (near) |found|
        try std.fmt.allocPrint(arena, "no {s} `{s}`; there is `{s}`", .{
            what, missing.name, found,
        })
    else
        try std.fmt.allocPrint(arena, "no {s} `{s}`", .{ what, missing.name });
    var said = diagnostic.make(switch (missing.what) {
        .column => .sql_column_unknown,
        .table => .sql_table_unknown,
    }, statement.ann.file_index, statement.span(at.span), .{
        .annotation = statement.ann.span,
        .name = name,
        .related = removed,
    });
    said.help_code = switch (missing.what) {
        .column => try columns_listed(checker, objects),
        .table => try tables_listed(arena, objects),
    };
    checker.diagnostics.add(said);
}

/// A function the statement may not call, under its name; or under the
/// statement, when a view or a trigger it uses calls it.
fn refused_say(
    checker: *Checker,
    statement: *const Statement,
    tokens: []const Token,
    failure: Failure,
    effect: authorizer.SideEffect,
) !void {
    // SQLite's words: "not authorized to use function: random".
    const function = text_after(failure.message, ": ");
    const object = try object_broken(checker, statement, tokens);
    const name = try std.fmt.allocPrint(checker.arena, "`{s}` {s}{s}{s}", .{
        function,
        switch (effect) {
            .clock => "reads the clock",
            .randomness => "draws randomness",
        },
        if (object == null) "" else ", in ",
        object orelse "",
    });
    const part = statement_part(tokens, if (object == null) failure.offset else null);
    checker.diagnostics.add(diagnostic.make(
        switch (effect) {
            .clock => .sql_clock_read,
            .randomness => .sql_randomness_drawn,
        },
        statement.ann.file_index,
        statement.span(part),
        .{ .annotation = statement.ann.span, .name = name },
    ));
}

fn text_after(message: []const u8, mark: []const u8) []const u8 {
    const at = std.mem.lastIndexOf(u8, message, mark) orelse return message;
    return message[at + mark.len ..];
}

/// The word at `offset`, or the whole statement.
fn statement_part(tokens: []const Token, offset_maybe: ?usize) Span {
    // SQLite was given a statement, or it would have refused none.
    assert(tokens.len > 0);
    if (offset_maybe) |offset| {
        for (tokens) |token| {
            if (token.span.end > offset) return token.span;
        }
    }
    return .{ .start = tokens[0].span.start, .end = tokens[tokens.len - 1].span.end };
}

/// SQLite's words, under the word they are about, or under the statement,
/// and the tables it names. A view that is `broken` has no columns.
fn general_say(
    checker: *Checker,
    statement: *const Statement,
    tokens: []const Token,
    failure: Failure,
    broken: bool,
) !void {
    const part = statement_part(tokens, failure.offset);
    var said = diagnostic.make(
        .sql_not_prepared,
        statement.ann.file_index,
        statement.span(part),
        .{ .annotation = statement.ann.span, .name = failure.message },
    );
    if (!broken) {
        const objects = try tables_named(checker, statement, tokens, null);
        said.help_code = try columns_listed(checker, objects);
    }
    checker.diagnostics.add(said);
}

/// A view or a table's trigger that the statement uses and that is what
/// cannot be prepared: SQLite reads neither when it makes them, and names
/// neither when it refuses them here. Null when it is the statement.
fn object_broken(
    checker: *Checker,
    statement: *const Statement,
    tokens: []const Token,
) !?[]const u8 {
    const arena = checker.arena;
    const made = checker.tables.made;
    const views = try annotation_migrations.query(arena, made, "SELECT name FROM " ++
        "sqlite_master WHERE type = 'view' ORDER BY name;", &.{});
    for (views) |view| {
        if (!names(tokens, statement.text, view[0])) continue;
        const read = try std.fmt.allocPrint(arena, "SELECT * FROM {s};", .{
            try annotation_migrations.identifier(arena, view[0]),
        });
        if (try prepares(checker, made, read)) continue;
        return try std.fmt.allocPrint(arena, "the view `{s}`", .{view[0]});
    }
    if (statement.ann.phase != .execute) return null;
    const triggers = try annotation_migrations.query(arena, made, "SELECT name FROM " ++
        "sqlite_master WHERE type = 'trigger' ORDER BY name;", &.{});
    if (triggers.len == 0) return null;

    // The statement on the same tables without their triggers.
    authorizer_set(made, false);
    made.exec("BEGIN;");
    for (triggers) |trigger| {
        const drop = try std.fmt.allocPrintZ(arena, "DROP TRIGGER {s};", .{
            try annotation_migrations.identifier(arena, trigger[0]),
        });
        made.exec(drop);
    }
    authorizer_set(made, true);
    const alone = try prepares(checker, made, statement.text);
    authorizer_set(made, false);
    made.exec("ROLLBACK;");
    authorizer_set(made, true);
    return if (alone) "a trigger the write runs" else null;
}

fn names(tokens: []const Token, sql: []const u8, name: []const u8) bool {
    for (tokens) |token| {
        if (token.is(sql, name)) return true;
    }
    return false;
}

/// A table or a view of the project's, and its columns when asked for.
const Object = struct { name: []const u8, columns: []const []const u8 = &.{} };

/// Every table and view, by name.
fn tables_all(checker: *Checker) ![]const Object {
    const rows = try annotation_migrations.query(
        checker.arena,
        checker.tables.made,
        "SELECT name FROM sqlite_master WHERE type IN ('table', 'view') " ++
            "AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name;",
        &.{},
    );
    const objects = try checker.arena.alloc(Object, rows.len);
    for (rows, objects) |row, *object| object.* = .{ .name = row[0] };
    return objects;
}

/// Those the statement names, or the one SQLite looked in, with their
/// columns.
fn tables_named(
    checker: *Checker,
    statement: *const Statement,
    tokens: []const Token,
    only: ?[]const u8,
) ![]const Object {
    const arena = checker.arena;
    var objects = std.ArrayList(Object).init(arena);
    for (try tables_all(checker)) |object| {
        const wanted = if (only) |table|
            std.ascii.eqlIgnoreCase(table, object.name)
        else
            names(tokens, statement.text, object.name);
        if (!wanted) continue;
        // The checker's own, and a PRAGMA: a handler's is refused.
        authorizer_set(checker.tables.made, false);
        defer authorizer_set(checker.tables.made, true);

        const rows = try annotation_migrations.query(
            arena,
            checker.tables.made,
            "SELECT name FROM pragma_table_xinfo(?1) ORDER BY cid;",
            &.{object.name},
        );
        const columns = try arena.alloc([]const u8, rows.len);
        for (rows, columns) |row, *column| column.* = row[0];
        try objects.append(.{ .name = object.name, .columns = columns });
    }
    return objects.items;
}

fn tables_listed(arena: std.mem.Allocator, objects: []const Object) ![]const u8 {
    if (objects.len == 0) return "The project has no tables: there is no `schema.sql`.";
    const list = try arena.alloc([]const u8, objects.len);
    for (objects, list) |object, *name| name.* = object.name;
    return names_listed(arena, "The tables are: ", list);
}

/// Each table as it is: its columns, and the migration that last changed
/// it. Null when there is none.
fn columns_listed(checker: *Checker, objects: []const Object) !?[]const u8 {
    if (objects.len == 0) return null;
    const arena = checker.arena;
    const sources = checker.tables.input.migrations orelse &.{};
    var out = std.ArrayList(u8).init(arena);
    for (objects, 0..) |object, index| {
        if (index > 0) try out.append('\n');
        const changed = try checker.changed.getOrPut(arena, object.name);
        if (!changed.found_existing) {
            changed.value_ptr.* =
                try annotation_migrations.last_changed(arena, sources, object.name);
        }
        const head = if (changed.value_ptr.*) |source|
            try std.fmt.allocPrint(arena, "`{s}`, last changed by {s}, has: ", .{
                object.name, sources[source].name,
            })
        else
            try std.fmt.allocPrint(arena, "`{s}` has: ", .{object.name});
        try out.appendSlice(try names_listed(arena, head, object.columns));
    }
    return out.items;
}

/// `head`, then the names with `, ` between them, broken into lines.
fn names_listed(
    arena: std.mem.Allocator,
    head: []const u8,
    list: []const []const u8,
) ![]const u8 {
    var out = std.ArrayList(u8).init(arena);
    try out.appendSlice(head);
    var width = head.len;
    for (list, 0..) |name, index| {
        if (index == listed_max) {
            try out.writer().print("and {d} more", .{list.len - listed_max});
            break;
        }
        if (width + name.len > listed_width) {
            try out.appendSlice("\n  ");
            width = 2;
        }
        const last = index + 1 == list.len;
        try out.writer().print("{s}{s}", .{ name, if (last) "" else ", " });
        width += name.len + 2;
    }
    return std.mem.trimRight(u8, out.items, " ");
}

// =====================================================================
// The name that was meant
// =====================================================================

/// The one name near the missing one with which SQLite prepares the
/// statement, a column's after its table's. Null when there is none, or
/// two as near: a guess is not named. The statement it was tried in is
/// not shown: the developer writes the SQL.
fn near_find(
    checker: *Checker,
    statement: *const Statement,
    tokens: []const Token,
    at: Token,
    missing: Missing,
    objects: []const Object,
) !?[]const u8 {
    var best: ?[]const u8 = null;
    var best_object: []const u8 = "";
    var best_distance: usize = @max(1, missing.name.len / 3);
    var ties = false;
    for (objects) |object| {
        const own = [_][]const u8{object.name};
        const candidates: []const []const u8 = switch (missing.what) {
            .column => object.columns,
            .table => &own,
        };
        for (candidates) |candidate| {
            const away = distance(missing.name, candidate) orelse continue;
            if (away > best_distance) continue;
            if (best) |found| {
                // One name of two tables is one name.
                if (std.ascii.eqlIgnoreCase(found, candidate)) continue;
            }
            if (!try corrected(checker, statement, tokens, at, candidate)) continue;
            ties = best != null and away == best_distance;
            best = candidate;
            best_object = object.name;
            best_distance = away;
        }
    }
    const found = best orelse return null;
    if (ties) return null;
    if (missing.what == .table) return found;
    return try std.fmt.allocPrint(checker.arena, "{s}.{s}", .{ best_object, found });
}

/// Whether SQLite prepares the statement with `name` in the place of the
/// one at `at`, or of each that is spelt so.
fn corrected(
    checker: *Checker,
    statement: *const Statement,
    tokens: []const Token,
    at: Token,
    name: []const u8,
) !bool {
    const arena = checker.arena;
    const sql = statement.text;
    for ([_]bool{ false, true }) |each| {
        var out = std.ArrayList(u8).init(arena);
        var copied: usize = 0;
        for (tokens) |token| {
            const here = token.span.start == at.span.start or
                (each and token.is(sql, at.named(sql)));
            if (!here) continue;
            try out.appendSlice(sql[copied..token.span.start]);
            try out.appendSlice(switch (token.kind) {
                .name => try annotation_migrations.identifier(arena, name),
                .word, .text, .symbol => name,
            });
            copied = token.span.end;
        }
        try out.appendSlice(sql[copied..]);
        if (try prepares(checker, checker.tables.made, out.items)) return true;
    }
    return false;
}

/// The letters to add, take, change or swap with the next to make one
/// name the other, in any case. Null when a name is too long to compare.
pub fn distance(a: []const u8, b: []const u8) ?usize {
    if (a.len > near_name_max or b.len > near_name_max) return null;
    // The rows for the letter of `a` before the last, the last, and this.
    var rows: [3][near_name_max + 1]usize = undefined;
    for (rows[0][0 .. b.len + 1], 0..) |*cell, column| cell.* = column;
    for (a, 1..) |a_char, row| {
        const above = &rows[(row - 1) % 3];
        const current = &rows[row % 3];
        const a_lower = std.ascii.toLower(a_char);
        current[0] = row;
        for (b, 1..) |b_char, column| {
            const b_lower = std.ascii.toLower(b_char);
            const change = @intFromBool(a_lower != b_lower);
            current[column] = @min(
                above[column] + 1,
                current[column - 1] + 1,
                above[column - 1] + change,
            );
            if (row == 1 or column == 1) continue;
            if (a_lower != std.ascii.toLower(b[column - 2])) continue;
            if (b_lower != std.ascii.toLower(a[row - 2])) continue;
            current[column] = @min(current[column], rows[(row - 2) % 3][column - 2] + 1);
        }
    }
    return rows[a.len % 3][b.len];
}

// =====================================================================
// The newest migration
// =====================================================================

/// Where the newest migration names what the statement misses, when it is
/// the migration that took it away: SQLite prepares the statement on the
/// tables before it. Null otherwise.
fn removed_place(
    checker: *Checker,
    statement: *const Statement,
    name: []const u8,
) !?diagnostic.Related {
    if (checker.before == .unmade) {
        checker.before = if (try before_make(checker.tables.input)) |database|
            .{ .made = database }
        else
            .none;
    }
    const before = switch (checker.before) {
        .unmade => unreachable,
        .none => return null,
        .made => |database| database,
    };
    if (!try prepares(checker, before, statement.text)) return null;

    const file = checker.tables.migration_newest.?;
    const sql = checker.files[file].content;
    const tokens = try annotation_migrations.tokens_of(checker.arena, sql);
    assert(tokens.len > 0);
    const span = for (tokens) |token| {
        if (token.is(sql, name)) break token.span;
    } else tokens[0].span;
    return .{ .file = file, .span = span };
}

/// The tables all migrations but the newest make; null when there is only
/// one, or one of them does not run (said by `annotation_migrations`).
fn before_make(input: annotation_migrations.Input) !?Database {
    const sources = input.migrations orelse return null;
    if (sources.len < 2) return null;
    const database = try Database.open(.early);
    for (sources[0 .. sources.len - 1]) |source| {
        if (database.script_run(source.bytes) == null) continue;
        database.close();
        return null;
    }
    connection_ready(database);
    return database;
}

test "queries: the distance between two names" {
    const cases = [_]struct { []const u8, []const u8, ?usize }{
        .{ "nmae", "name", 1 },
        .{ "name", "NAME", 0 },
        .{ "nam", "name", 1 },
        .{ "names", "name", 1 },
        .{ "id", "name", 4 },
        .{ "", "name", 4 },
        .{ "price_cent", "price_cents", 1 },
        .{ "a" ** near_name_max, "b" ** near_name_max, near_name_max },
        .{ "a" ** (near_name_max + 1), "a", null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[2], distance(case[0], case[1]));
        try std.testing.expectEqual(case[2], distance(case[1], case[0]));
    }
}

test "queries: the server's refusals are the build's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const database = try Database.open(.early);
    defer database.close();

    database.exec("CREATE TABLE items (id); CREATE TABLE tiger_web_log (id);");
    connection_ready(database);
    var checker: Checker = .{
        .arena = arena_state.allocator(),
        .diagnostics = undefined,
        .files = &.{},
        .tables = undefined,
    };
    const denied = [_][]const u8{
        "SELECT * FROM 'tiger_web_log'",
        "DELETE FROM tiger_web_log",
        "CREATE TABLE more (id)",
        "DROP TABLE items",
        "ATTACH 'other.db' AS other",
        "PRAGMA foreign_keys = OFF",
        "PRAGMA journal_mode",
        "SELECT * FROM pragma_table_info('items')",
        "SELECT id FROM items WHERE EXISTS (SELECT 1 FROM pragma_user_version)",
    };
    for (denied) |sql| {
        errdefer std.debug.print("{s}\n", .{sql});
        const prepared = try prepare(&checker, database, sql);
        try std.testing.expect(std.mem.indexOf(u8, prepared.failed.message, "authorized") != null or
            std.mem.indexOf(u8, prepared.failed.message, "prohibited") != null);
    }
    try std.testing.expect(try prepares(&checker, database, "SELECT id FROM items"));

    // What a worker's SQL may ask for, and a handler's may not.
    const effects = [_][]const u8{
        "SELECT random()",
        "SELECT Hex(RandomBlob(8))",
        "SELECT id FROM items ORDER BY random()",
        "SELECT CURRENT_TIMESTAMP",
        "SELECT id FROM items WHERE id > current_date",
        "SELECT (SELECT current_time)",
    };
    for (effects) |sql| {
        errdefer std.debug.print("{s}\n", .{sql});
        checker.by = .handler;
        const prepared = try prepare(&checker, database, sql);
        try std.testing.expect(prepared.failed.refused != null);
        checker.by = .worker;
        try std.testing.expect(try prepares(&checker, database, sql));
    }
}
