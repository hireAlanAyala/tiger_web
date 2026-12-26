//! Does the simulated server do what the production server does?
//!
//! One sequence of requests (`testdata/sim_production.json`) is sent
//! to the TypeScript example's own server, built and started as a user
//! builds and starts it (`sim_production_real.zig`: its sidecar and
//! worker process in shared memory, HTTP over TCP), and then to the same
//! server code on `SimIO`, whose CALLs the example's real handlers
//! answer over replay's pipes (`sim_production_simulated.zig`). What
//! each did is compared byte for byte, step by step:
//!
//!   - every response, headers included, and whether the server closed
//!     the connection after it;
//!   - every CALL and its answer, as each server's failure record keeps
//!     them (`--failures-calls`), with the record's header;
//!   - what each step appended to the log: the writes, the dispatches,
//!     how each run ended, the times and the chain of checksums;
//!   - the whole database at the end, the framework's tables included.
//!
//! The production run is recorded first, and the simulation is given
//! what that run did not take from its requests, so that these are the
//! same and are compared, not left out:
//!
//!   - the clock: each operation's time (`Draw.time_ms`);
//!   - the server's random draws: visitors, and references, from which
//!     the handlers' seeds are derived (`Draw.value`);
//!   - the log's lineage, drawn when a log is made;
//!   - how each worker's run ended, and when a cron runs.
//!
//! What is not compared as it is, each for its reason (`compare`):
//!
//!   - A request that makes a new visitor draws the visitor and its
//!     reference one after the other, and only the first can be given
//!     (`Simulated.draw_give`). Its reference stands for production's,
//!     one for one, once its seed is shown to be derived from it.
//!   - How long a CALL took (`SlotHeader.call_ticks`): real time.
//!   - The checksums of a record, which cover the two above.
//!
//! `SIM_PRODUCTION_STEPS=<file>` runs another sequence, of the same
//! form, in the place of the committed one.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

const auth = @import("framework/auth.zig");
const failure_record = @import("framework/failure_record.zig");
const handler_random = @import("framework/handler_random.zig");
const http = @import("framework/http.zig");
const pd = @import("framework/pending_dispatch.zig");
const protocol = @import("framework/protocol.zig");
const shm_process = @import("framework/shm_process.zig");
const wal_format = @import("framework/wal.zig");
const c = @import("framework/sqlite.zig").c;
const Shell = @import("shell.zig");
const Production = @import("sim_production_real.zig").Production;
const Simulated = @import("sim_production_simulated.zig").Simulated;
const Plant = @import("sim_production_simulated.zig").Plant;

/// Where the project compiled into this binary finds the framework (it
/// imports this file as `host`).
pub const tiger_web = @import("tiger_web.zig");

const EntryHeader = wal_format.EntryHeader;
const SlotHeader = failure_record.SlotHeader;
const SlotKind = failure_record.SlotKind;

pub const secret_key = @import("sim_io.zig").test_key;

/// The example, whose handlers both servers run.
pub const project_path = "examples/ecommerce-ts";

/// The slots of both servers' failure records: more than a sequence
/// has CALLs, so that none is written over before it is read
/// (`records_read`). The files are sparse.
pub const record_slots = 4_096;

/// One item of a sequence, which is a JSON array of them.
pub const Line = struct {
    /// Whose cookie jar the request uses; null sends no cookie.
    who: ?[]const u8 = null,
    method: []const u8 = "GET",
    path: []const u8 = "/",
    /// A string is sent as it is, anything else as its JSON. `$code`
    /// in it is the login code last asked for, from the database, and
    /// `$fill` is `fill`.
    body: ?std.json.Value = null,
    /// More header lines, each ending in CRLF. `$build` is the build's
    /// engine digest, without which a call reaches no handler.
    headers: []const u8 = "",
    /// Sent in place of the jar's cookie.
    cookie: ?[]const u8 = null,
    /// Kill the worker process while it has the run this request
    /// dispatches.
    kill_worker: bool = false,
    /// In place of a request: the server is stopped, this SQL is run
    /// on its database, and it is started again.
    restart: ?[]const u8 = null,
    /// What the request is here for: the status its handler answers in
    /// production, `failed` when the handler threw, or `none` when no
    /// answer is on record (`step_status`). A rule of the example's
    /// that changes what a request reaches fails there, and does not
    /// leave a step that compares less than it did.
    status: ?[]const u8 = null,
};

/// Text near the most a body holds, so that a sequence can have a body
/// past the limit, and a page past a connection's buffer.
pub const fill = "x" ** 7_900;

/// What one step gave the server.
pub const Input = union(enum) {
    /// The server started, on what the last step left.
    start: struct { sql: []const u8 },
    /// The bytes of one HTTP request.
    request: []const u8,
};

/// What one step was given, and what the server did, until it was at
/// rest: the response, and everything after it (the runs of workers it
/// dispatched, and the operations those submitted).
pub const Step = struct {
    input: Input,
    response: Response = .{},
    records: []const Record = &.{},
    /// What the step appended to the log.
    log: []const u8 = "",
    /// Which line of the sequence it is (production's run); null for a
    /// start of the driver's own.
    line: ?usize = null,
};

pub const Response = struct {
    bytes: []const u8 = "",
    /// The server closed the connection after it.
    closed: bool = false,
};

pub const Record = struct {
    header: *SlotHeader,
    call: []u8,
    answer: []u8,

    fn kind(record: *const Record) SlotKind {
        return @enumFromInt(record.header.slot_kind);
    }
};

pub const Run = struct {
    steps: []const Step,
    database: []const u8,
    /// The lineage of its log: drawn when the log was made.
    lineage: u128,
    /// When its tables were made (`tiger_web_migrations`).
    migrated_ms: i64,
};

// ----- what both sides read the same way -----

/// The length of the response that begins `bytes`, or null while it is
/// not whole. One with no Content-Length, or that says it closes, ends
/// with the connection (`closed`).
pub fn response_length(bytes: []const u8, closed: bool) ?usize {
    if (closed) return bytes.len;
    const head_len = (std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return null) + 4;
    const head = bytes[0..head_len];
    if (std.mem.indexOf(u8, head, "\r\nConnection: close\r\n") != null) return null;
    const length = header_value(head, "Content-Length") orelse return null;
    const total = head_len + (std.fmt.parseInt(usize, length, 10) catch return null);
    return if (bytes.len < total) null else total;
}

/// The value of the first header `name`.
pub fn header_value(head: []const u8, comptime name: []const u8) ?[]const u8 {
    const marker = "\r\n" ++ name ++ ": ";
    const start = (std.mem.indexOf(u8, head, marker) orelse return null) + marker.len;
    const end = std.mem.indexOfPos(u8, head, start, "\r\n") orelse return null;
    return head[start..end];
}

/// The visitor cookie a response sets, or a request sends.
pub fn cookie_value(head: []const u8, comptime header: []const u8) ?[]const u8 {
    const value = header_value(head, header) orelse return null;
    const prefix = auth.cookie_name ++ "=";
    if (!std.mem.startsWith(u8, value, prefix)) return null;
    const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    return value[prefix.len..end];
}

/// The records from number `next.*` on, which it moves past them.
pub fn records_read(arena: std.mem.Allocator, path: []const u8, next: *u64) ![]const Record {
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();

    const source: failure_record.Target = .{ .file = file.handle };
    var records = std.ArrayList(Record).init(arena);
    const frames = try arena.create([failure_record.frames_size]u8);
    while (next.* < record_slots) : (next.* += 1) {
        const index: u32 = @intCast(next.*);
        const header = try arena.create(SlotHeader);
        const read = failure_record.slot_header_read(source, record_slots, index, header);
        if (read != .valid) break;
        assert(header.sequence == next.*);
        const whole = failure_record.slot_frames_read(source, record_slots, index, header, frames);
        if (!whole) return error.RecordTorn;
        const bytes = try arena.dupe(u8, frames[0 .. header.call_len + header.answer_len]);
        try records.append(.{
            .header = header,
            .call = bytes[0..header.call_len],
            .answer = bytes[header.call_len..],
        });
    } else return error.RecordsPastTheRing;
    return records.items;
}

/// Every row of every table, and the tables themselves, as text.
pub fn database_dump(arena: std.mem.Allocator, path: [:0]const u8) ![]const u8 {
    const db = try database_open(path);
    defer _ = c.sqlite3_close(db);

    var text = std.ArrayList(u8).init(arena);
    const tables = "SELECT name, coalesce(sql, '') FROM sqlite_master ORDER BY name";
    var names = std.ArrayList([]const u8).init(arena);
    const table_rows = try rows_read(arena, db, tables);
    for (table_rows) |row| try text.writer().print("{s}: {s}\n", .{ row[0], row[1] });
    for (try rows_read(arena, db, "SELECT name FROM sqlite_master WHERE type = 'table' " ++
        "ORDER BY name")) |row| try names.append(row[0]);
    for (names.items) |name| {
        const columns = try rows_read(arena, db, try std.fmt.allocPrint(
            arena,
            "SELECT group_concat('quote(\"' || name || '\")', ' || '', '' || ') " ++
                "FROM pragma_table_info('{s}')",
            .{name},
        ));
        const select = "SELECT {s} FROM \"{s}\" ORDER BY 1";
        const rows = try std.fmt.allocPrint(arena, select, .{ columns[0][0], name });
        for (try rows_read(arena, db, rows)) |row| {
            try text.writer().print("{s}: {s}\n", .{ name, row[0] });
        }
    }
    return text.items;
}

pub fn database_open(path: [:0]const u8) !*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    const flags = c.SQLITE_OPEN_READWRITE;
    if (c.sqlite3_open_v2(path, &db, flags, null) != c.SQLITE_OK) return error.DatabaseOpen;
    return db.?;
}

pub fn rows_read(
    arena: std.mem.Allocator,
    db: *c.sqlite3,
    sql: []const u8,
) ![]const []const []const u8 {
    var statement: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &statement, null) != c.SQLITE_OK) {
        std.debug.print("{s}: {s}\n", .{ sql, c.sqlite3_errmsg(db) });
        return error.DatabaseSql;
    }
    defer _ = c.sqlite3_finalize(statement);

    var rows = std.ArrayList([]const []const u8).init(arena);
    while (true) {
        switch (c.sqlite3_step(statement)) {
            c.SQLITE_ROW => {},
            c.SQLITE_DONE => return rows.items,
            else => return error.DatabaseSql,
        }
        const row = try arena.alloc([]const u8, @intCast(c.sqlite3_column_count(statement)));
        for (row, 0..) |*cell, column| {
            const text = c.sqlite3_column_text(statement, @intCast(column));
            cell.* = if (text == null) "" else try arena.dupe(u8, std.mem.span(text));
        }
        try rows.append(row);
    }
}

/// Run `sql` on the database of a server that is stopped.
pub fn database_change(arena: std.mem.Allocator, path: [:0]const u8, sql: []const u8) !void {
    if (sql.len == 0) return;
    const db = try database_open(path);
    defer _ = c.sqlite3_close(db);

    _ = try rows_read(arena, db, sql);
}

// ----- what the simulation is given -----

/// One draw of the server's random source, and the time it is made at.
pub const Draw = struct {
    value: u128,
    time_ms: i64,
    /// An operation of the crons: the one draw nothing outside the
    /// server causes, so the simulation makes the cron due.
    cron: bool = false,
};

/// How a worker's run ended in production.
pub const Outcome = struct {
    end: pd.PendingDispatch.End,
    data: []const u8,
    /// The failure record of a run that did not return: its time, and
    /// why it threw, in its own words.
    failed: ?*const SlotHeader,
};

/// What the simulation is given for one step, from what production did.
pub const Script = struct {
    draws: []const Draw,
    outcomes: []const Outcome,
    /// The step's own time, for one that takes no slot.
    time_ms: ?i64,

    /// The draws in the order a server at rest makes them: a request's
    /// (or a cron's), then, for each run in turn, the run's and that of
    /// the operation its end submitted.
    pub fn init(arena: std.mem.Allocator, step: *const Step) !Script {
        var draws = std.ArrayList(Draw).init(arena);
        const visitor_new = step_visitor_new(step);
        for (step.records, 0..) |*record, index| {
            switch (record.kind()) {
                .request, .cron => {},
                .submitted, .worker_run, .stream => continue,
            }
            if (reference_seen(step.records[0..index], record.header.reference)) continue;
            try draws.append(.{
                .value = record.header.reference,
                .time_ms = record.header.time_ms,
                .cron = record.kind() == .cron,
            });
        }
        const time_ms = step_time(step);
        if (visitor_new) |visitor| {
            // Of the two draws the first is given (`Simulated.draw_give`).
            if (draws.items.len == 0) {
                try draws.append(.{ .value = visitor, .time_ms = time_ms.? });
            } else draws.items[0].value = visitor;
        }

        var outcomes = std.ArrayList(Outcome).init(arena);
        var submitted: usize = 0;
        var entries = Entries{ .bytes = step.log };
        while (entries.next()) |entry| {
            if (entry.header.entry_flags != .run_ended) continue;
            const run = wal_format.RunEnded.read(entry.body).?;
            const next = submitted_next(step.records, &submitted) orelse
                return error.RunSubmittedNothing;
            try draws.append(.{ .value = run.reference, .time_ms = next.time_ms });
            try draws.append(.{ .value = next.reference, .time_ms = next.time_ms });
            try outcomes.append(.{
                .end = run.end,
                .data = run.data,
                .failed = run_failed(step.records, run.reference),
            });
        }
        return .{ .draws = draws.items, .outcomes = outcomes.items, .time_ms = time_ms };
    }

    fn reference_seen(records: []const Record, reference: u128) bool {
        for (records) |*record| if (record.header.reference == reference) return true;
        return false;
    }

    /// The next submitted operation from record `at.*` on.
    fn submitted_next(records: []const Record, at: *usize) ?*const SlotHeader {
        while (at.* < records.len) {
            const record = &records[at.*];
            const seen = reference_seen(records[0..at.*], record.header.reference);
            at.* += 1;
            if (record.kind() == .submitted and !seen) return record.header;
        }
        return null;
    }

    fn run_failed(records: []const Record, reference: u128) ?*const SlotHeader {
        for (records) |*record| {
            if (record.kind() != .worker_run) continue;
            if (record.header.reference == reference) return record.header;
        }
        return null;
    }
};

/// When the step ran: its first operation's time, or that of the cookie
/// it set.
fn step_time(step: *const Step) ?i64 {
    if (step.records.len > 0) return step.records[0].header.time_ms;
    const cookie = cookie_value(step.response.bytes, "Set-Cookie") orelse return null;
    return auth.verify_cookie(cookie, secret_key).?.issued_ms;
}

/// The visitor the server made for this request, or null when the
/// request named one.
fn step_visitor_new(step: *const Step) ?u128 {
    const request = switch (step.input) {
        .start => return null,
        .request => |bytes| bytes,
    };
    const sent = if (cookie_value(request, "Cookie")) |cookie|
        auth.verify_cookie(cookie, secret_key)
    else
        null;
    if (sent != null) return null;
    for (step.records) |*record| {
        if (record.kind() != .request or record.call.len == 0) continue;
        return call_context(record.call).visitor;
    }
    const set = cookie_value(step.response.bytes, "Set-Cookie") orelse return null;
    return auth.verify_cookie(set, secret_key).?.visitor;
}

fn call_context(call: []const u8) protocol.OperationContext {
    return protocol.operation_context_read(shm_process.call_parse(call).?.args).?;
}

/// The entries of a piece of a log, the root entry too.
pub const Entries = struct {
    bytes: []const u8,
    at: usize = 0,

    pub const Entry = struct { header: EntryHeader, body: []const u8 };

    pub fn next(entries: *Entries) ?Entry {
        if (entries.at == entries.bytes.len) return null;
        const bytes = entries.bytes[entries.at..];
        const header = std.mem.bytesToValue(EntryHeader, bytes[0..@sizeOf(EntryHeader)]);
        assert(header.entry_len >= @sizeOf(EntryHeader));
        entries.at += header.entry_len;
        return .{ .header = header, .body = bytes[@sizeOf(EntryHeader)..header.entry_len] };
    }
};

// ----- the comparison -----

pub const Part = enum { response, record, log, database };

pub const Difference = struct { part: Part, step: usize, text: []const u8 };

/// Every difference between the two runs: of each step, the first of
/// each part.
pub fn compare(arena: std.mem.Allocator, production: Run, simulated: Run) ![]const Difference {
    var found = std.ArrayList(Difference).init(arena);
    assert(production.steps.len == simulated.steps.len);
    for (production.steps, simulated.steps, 0..) |*real, *sim, index| {
        if (try bytes_compare(arena, real.response.bytes, sim.response.bytes)) |text| {
            try found.append(.{ .part = .response, .step = index, .text = text });
        } else if (real.response.closed != sim.response.closed) {
            const text = "one closed the connection, the other did not";
            try found.append(.{ .part = .response, .step = index, .text = text });
        }
        if (try records_compare(arena, real, sim)) |text| {
            try found.append(.{ .part = .record, .step = index, .text = text });
        }
        if (try log_compare(arena, real.log, sim.log)) |text| {
            try found.append(.{ .part = .log, .step = index, .text = text });
        }
    }
    if (try bytes_compare(arena, production.database, simulated.database)) |text| {
        const step = production.steps.len - 1;
        try found.append(.{ .part = .database, .step = step, .text = text });
    }
    return found.items;
}

/// The first difference of two texts, with what is around it.
fn bytes_compare(arena: std.mem.Allocator, real: []const u8, sim: []const u8) !?[]const u8 {
    const at = std.mem.indexOfDiff(u8, real, sim) orelse return null;
    const from = at -| 60;
    return try std.fmt.allocPrint(
        arena,
        "{d} and {d} bytes, different at {d}\n    production \"{s}\"\n    simulated  \"{s}\"",
        .{
            real.len, sim.len, at,
            std.fmt.fmtSliceEscapeLower(real[from..@min(real.len, at + 60)]), //
            std.fmt.fmtSliceEscapeLower(sim[from..@min(sim.len, at + 60)]),
        },
    );
}

fn log_compare(arena: std.mem.Allocator, real: []const u8, sim: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, real, sim)) return null;
    var real_entries = Entries{ .bytes = real };
    var sim_entries = Entries{ .bytes = sim };
    var number: usize = 0;
    while (true) : (number += 1) {
        const from = real_entries.at;
        const a = real_entries.next() orelse break;
        const b = sim_entries.next() orelse break;
        const eql = a.header.entry_len == b.header.entry_len and
            std.mem.eql(u8, real[from..real_entries.at], sim[from..sim_entries.at]);
        if (eql) continue;
        inline for (std.meta.fields(EntryHeader)) |field| {
            // The two checksums follow from the rest: said last.
            if (comptime std.mem.eql(u8, field.name, "checksum")) continue;
            const x = @field(a.header, field.name);
            const y = @field(b.header, field.name);
            if (!std.meta.eql(x, y)) return try std.fmt.allocPrint(
                arena,
                "entry {d}: {s}: production {any}, simulated {any}",
                .{ number, field.name, x, y },
            );
        }
        return try std.fmt.allocPrint(arena, "entry {d}: {s}", .{
            number,
            try bytes_compare(arena, a.body, b.body) orelse "its checksum",
        });
    }
    return try std.fmt.allocPrint(arena, "{d} and {d} bytes of entries", .{ real.len, sim.len });
}

fn records_compare(arena: std.mem.Allocator, real: *const Step, sim: *const Step) !?[]const u8 {
    const visitor_new = step_visitor_new(real) != null;
    const count = @min(real.records.len, sim.records.len);
    for (real.records[0..count], sim.records[0..count], 0..) |*a, *b, index| {
        if (visitor_new and a.kind() == .request and b.kind() == .request) {
            if (!reference_map(a, b)) return try std.fmt.allocPrint(
                arena,
                "CALL {d}: a seed that is not its reference's",
                .{index},
            );
        }
        const text = try record_compare(arena, a, b) orelse continue;
        return try std.fmt.allocPrint(arena, "CALL {d}: {s}", .{ index, text });
    }
    if (real.records.len == sim.records.len) return null;
    return try std.fmt.allocPrint(arena, "production recorded {d} CALLs, the simulation {d}", .{
        real.records.len,
        sim.records.len,
    });
}

/// Give the simulation's record of a new visitor's request production's
/// reference and seed in the place of its own, after both seeds are
/// shown to be derived from their references. False when one is not.
fn reference_map(real: *const Record, sim: *const Record) bool {
    for ([_]*const Record{ real, sim }) |record| {
        if (record.call.len == 0) continue;
        const seed = handler_random.seed_derive(secret_key, record.header.reference);
        if (!std.mem.eql(u8, &seed, seed_of(record.call))) return false;
    }
    sim.header.reference = real.header.reference;
    if (real.call.len > 0 and sim.call.len > 0) seed_of(sim.call).* = seed_of(real.call).*;
    return true;
}

/// Where a CALL carries its seed: after the time, the visitor and the
/// user (`protocol.operation_context_write`).
fn seed_of(call: []u8) *[handler_random.seed_size]u8 {
    const args = shm_process.call_parse(call).?.args;
    const at = @intFromPtr(args.ptr) - @intFromPtr(call.ptr) + 8 + 16 + 16;
    assert(std.mem.eql(u8, &call_context(call).seed, call[at..][0..handler_random.seed_size]));
    return call[at..][0..handler_random.seed_size];
}

fn record_compare(arena: std.mem.Allocator, real: *const Record, sim: *const Record) !?[]const u8 {
    inline for (std.meta.fields(SlotHeader)) |field| {
        const skipped = comptime for ([_][]const u8{
            // Of the bytes compared here, with the ticks below.
            "checksum",   "checksum_frames",
            // How long the CALL took, in real time.
            "call_ticks",
            // Compared as text, for a message that can be read.
            "failure_text",
        }) |name| {
            if (std.mem.eql(u8, field.name, name)) break true;
        } else false;
        if (skipped) continue;
        const a = @field(real.header, field.name);
        const b = @field(sim.header, field.name);
        if (!std.meta.eql(a, b)) return try std.fmt.allocPrint(
            arena,
            "{s}: production {any}, simulated {any}",
            .{ field.name, a, b },
        );
    }
    for (
        [_][]const u8{ "failure text", "CALL", "answer" },
        [_][]const u8{ real.header.text(), real.call, real.answer },
        [_][]const u8{ sim.header.text(), sim.call, sim.answer },
    ) |what, a, b| {
        const text = try bytes_compare(arena, a, b) orelse continue;
        return try std.fmt.allocPrint(arena, "its {s}: {s}", .{ what, text });
    }
    return null;
}

// ----- the tests -----

const steps_committed = @embedFile("testdata/sim_production.json");
const steps_variable = "SIM_PRODUCTION_STEPS";

/// A new directory for both sides' files, removed at the end.
const Directory = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,

    fn init(arena: std.mem.Allocator) !Directory {
        var tmp = std.testing.tmpDir(.{});
        return .{ .tmp = tmp, .path = try tmp.dir.realpathAlloc(arena, ".") };
    }

    fn file(directory: *const Directory, arena: std.mem.Allocator, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintZ(arena, "{s}/{s}.db", .{ directory.path, name });
    }
};

fn differences_print(production: *const Run, differences: []const Difference) void {
    for (differences) |*difference| {
        const input: []const u8 = switch (production.steps[difference.step].input) {
            .start => "a start",
            .request => |bytes| bytes[0..std.mem.indexOf(u8, bytes, "\r\n").?],
        };
        std.debug.print("step {d} ({s}): {s}: {s}\n", .{
            difference.step,
            input,
            @tagName(difference.part),
            difference.text,
        });
    }
}

/// What the handler answered the step's request: its status, `failed`,
/// or `none` when neither server keeps a record of an answer (refused
/// before a CALL, or declined by `route`).
fn step_status(step: *const Step) []const u8 {
    var status: []const u8 = "none";
    for (step.records) |*record| {
        if (record.kind() != .request or record.answer.len < result_header_size) continue;
        status = switch (result_flag(record.answer)) {
            .success => if (handle_answer(record)) |answer| answer.status else continue,
            .failure => "failed",
            .route_declined, .rerouted => continue,
        };
    }
    return status;
}

/// RESULT: [tag][request_id: u64][flag].
const result_header_size = 1 + 8 + 1;

fn result_flag(answer: []const u8) protocol.ResultFlag {
    return @enumFromInt(answer[result_header_size - 1]);
}

/// The status of a handle's answer, and whether it is a refusal that
/// keeps its writes (`keep: true`): the beginning of the layout beside
/// `protocol.handle_result_status_offset`. Null for the first of two
/// trips, which answers no handle.
fn handle_answer(record: *const Record) ?struct { status: []const u8, kept: bool } {
    assert(result_flag(record.answer) == .success);
    const call = shm_process.call_parse(record.call).?;
    if (!std.mem.eql(u8, call.name, "handle_render")) return null;
    const payload = record.answer[result_header_size..];
    const status_len = std.mem.readInt(u16, payload[0..2], .big);
    const session: protocol.SessionByte = @enumFromInt(payload[2 + status_len]);
    const user_size: usize = if (session.names_user()) 16 else 0;
    return .{
        .status = payload[2..][0..status_len],
        .kept = payload[2 + status_len + 1 + user_size] == 1,
    };
}

/// Hold production's run to what each line says it is there for. The
/// server's own restarts are steps with no line (`server_life_ms`), so
/// each step names its line.
fn statuses_check(run: *const Run, lines: []const Line) !void {
    var wrong: u32 = 0;
    for (run.steps, 0..) |*step, index| {
        const line = &lines[step.line orelse continue];
        const expected = line.status orelse continue;
        const status = step_status(step);
        if (std.mem.eql(u8, status, expected)) continue;
        wrong += 1;
        std.debug.print("step {d}, line {d} ({s} {s}): answered {s}, and is there for {s}\n", .{
            index, step.line.?, line.method, line.path, status, expected,
        });
    }
    if (wrong > 0) return error.StepReachesAnother;
}

/// What a sequence reached in production: a sequence that no longer
/// reaches one of these compares less than this test says it does.
const Reached = struct {
    /// Requests with no CALL on record: refused before one, or by the
    /// handler's `route`.
    no_call: u32 = 0,
    one_trip: u32 = 0,
    two_trips: u32 = 0,
    rerouted: u32 = 0,
    /// Refusals whose writes were saved (`keep: true`).
    kept: u32 = 0,
    handler_failed: u32 = 0,
    visitor_new: u32 = 0,
    signed_in: u32 = 0,
    closed: u32 = 0,
    /// Responses past a connection's own buffer, sent from a large one.
    large: u32 = 0,
    writes: u32 = 0,
    dispatches: u32 = 0,
    runs_named: u32 = 0,
    runs_failed: u32 = 0,
    submitted: u32 = 0,
    crons: u32 = 0,
    starts: u32 = 0,

    fn init(run: *const Run) Reached {
        var reached = Reached{};
        for (run.steps) |*step| {
            switch (step.input) {
                .start => reached.starts += 1,
                .request => reached.no_call += @intFromBool(step.records.len == 0),
            }
            reached.visitor_new += @intFromBool(step_visitor_new(step) != null);
            reached.closed += @intFromBool(step.response.closed);
            reached.large += @intFromBool(step.response.bytes.len > http.send_buf_max);
            for (step.records) |*record| reached.record_count(record);
            var entries = Entries{ .bytes = step.log };
            while (entries.next()) |entry| {
                reached.writes += entry.header.write_count;
                reached.dispatches += entry.header.dispatch_count;
                if (entry.header.entry_flags != .run_ended) continue;
                switch (wal_format.RunEnded.read(entry.body).?.end) {
                    .none => unreachable,
                    .named => reached.runs_named += 1,
                    .failed => reached.runs_failed += 1,
                }
            }
        }
        return reached;
    }

    fn record_count(reached: *Reached, record: *const Record) void {
        switch (record.kind()) {
            .request => {},
            .submitted => reached.submitted += 1,
            .cron => reached.crons += 1,
            .stream, .worker_run => {},
        }
        if (record.kind() != .request or record.call.len == 0) return;
        reached.signed_in += @intFromBool(call_context(record.call).user != 0);
        const call = shm_process.call_parse(record.call).?;
        const first = record.header.call_number == 1;
        const whole = std.mem.eql(u8, call.name, "handle_render");
        if (first and whole) reached.one_trip += 1;
        if (first and !whole) reached.two_trips += 1;
        if (record.answer.len < result_header_size) return;
        switch (result_flag(record.answer)) {
            .success => if (handle_answer(record)) |answer| {
                reached.kept += @intFromBool(answer.kept);
            },
            .failure => reached.handler_failed += 1,
            // Neither server keeps a record of the CALL of a route that
            // declined: its response is compared, and nothing of its own.
            .route_declined => unreachable,
            .rerouted => reached.rerouted += 1,
        }
    }

    fn print(reached: *const Reached) void {
        inline for (std.meta.fields(Reached)) |field| {
            std.debug.print("{s} {d}, ", .{ field.name, @field(reached, field.name) });
        }
        std.debug.print("\n", .{});
    }

    fn all(reached: *const Reached) bool {
        inline for (std.meta.fields(Reached)) |field| {
            if (@field(reached, field.name) == 0) return false;
        }
        return true;
    }
};

test "production and simulation: the same requests, the same answers, log and database" {
    // As `project_tests.zig`'s: the server's shared memory and its
    // worker process are found where Linux keeps them.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    // What the simulated server warns of, it was meant to.
    std.testing.log_level = .err;
    const arena = shell.arena.allocator();
    try Production.build(shell);
    const given = shell.env_get_option(steps_variable);
    const text = if (given) |path|
        try std.fs.cwd().readFileAlloc(arena, path, 64 * 1024 * 1024)
    else
        steps_committed;
    var directory = try Directory.init(arena);
    defer directory.tmp.cleanup();

    const lines = try std.json.parseFromSliceLeaky([]const Line, arena, text, .{});
    const production = try Production.run(shell, try directory.file(arena, "production"), lines);
    try statuses_check(&production, lines);
    const reached = Reached.init(&production);
    if (given != null) reached.print();
    if (given == null and !reached.all()) {
        reached.print();
        return error.ReachedLess;
    }
    const db = try directory.file(arena, "simulated");
    const simulated = try Simulated.run(shell, db, &production, .none);
    const differences = try compare(arena, production, simulated);
    differences_print(&production, differences);
    try std.testing.expectEqual(0, differences.len);
    if (given == null) try plants_find(arena, shell, &directory, &production);
}

/// Shown on each run, not once: a comparison that finds nothing says
/// nothing unless it finds what is there. Each difference is put in the
/// simulation, one at a time, against the same recording. The committed
/// sequence ends by asking for a login code: the time and the random
/// draw of its last step are in the row it leaves.
const plants = [_]struct { name: []const u8, plant: Plant, parts: []const Part }{
    .{
        .name = "a page",
        .plant = .{ .answer = .{ .from = "No products", .to = "No Products" } },
        .parts = &.{ .response, .record },
    },
    .{
        .name = "a write",
        .plant = .{ .answer = .{ .from = "Holds 350 ml", .to = "Holds 351 ml" } },
        .parts = &.{ .record, .log },
    },
    .{
        .name = "a dispatch",
        .plant = .{ .answer = .{ .from = "\"amount\":", .to = "\"Amount\":" } },
        .parts = &.{ .record, .log },
    },
    .{
        .name = "a run's end",
        .plant = .outcome,
        .parts = &.{ .record, .log, .database },
    },
    .{
        .name = "a millisecond",
        .plant = .clock,
        .parts = &.{ .record, .database },
    },
    .{
        .name = "a random draw",
        .plant = .reference,
        .parts = &.{ .record, .log },
    },
    .{
        .name = "a row",
        .plant = .{ .database = "UPDATE products SET version = version + 1 WHERE version = 1" },
        .parts = &.{.database},
    },
};

fn plants_find(
    arena: std.mem.Allocator,
    shell: *Shell,
    directory: *const Directory,
    production: *const Run,
) !void {
    for (&plants, 0..) |*planted, index| {
        const name = try std.fmt.allocPrint(arena, "plant_{d}", .{index});
        const db = try directory.file(arena, name);
        const simulated = try Simulated.run(shell, db, production, planted.plant);
        const differences = try compare(arena, production.*, simulated);
        for (planted.parts) |part| {
            const found = for (differences) |*difference| {
                if (difference.part == part) break true;
            } else false;
            if (found) continue;
            differences_print(production, differences);
            std.debug.print("planted: {s}: not found in the {s}\n", .{
                planted.name,
                @tagName(part),
            });
            return error.PlantNotFound;
        }
    }
}
