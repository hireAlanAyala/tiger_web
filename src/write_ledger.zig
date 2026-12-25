//! The write ledger's gate (`zig build ledger`): every fill, copy and
//! move of a size fixed at compile time, over 4096 bytes, that the
//! TypeScript example's server holds when it is built for production
//! (ReleaseSafe), against `src/write_ledger.txt`, where each has a
//! reason.
//!
//! Why: a request once wrote 400 KB whatever it used, because buffers
//! were inside a struct written whole and were locals declared
//! `undefined`, and nothing showed it for three weeks
//! (docs/internal/decision-bounded-work.md). In the compiled server
//! each of those is one instruction with its size in it.
//! `src/copyhound.zig` reads them; this compares them. A write that is
//! new, gone, or of another size fails the gate, and so does a line with
//! no reason.
//!
//! What a line says: the bytes, the kind, how many times the compiled
//! server holds it, the function it is in, and the reason. The function
//! is the one the compiler left it in after inlining, so `main.server_run`
//! holds most of the startup. A number of times over 1 is often one
//! line of source whose code the compiler repeated.
//!
//! What it cannot say: whether a write is on a request's path. The
//! reason says it, and is a person's claim, read in review.
//!
//! What it cannot see: a write whose length is known only at run time,
//! a loop that stores byte by byte, SQLite, the sidecar.

const std = @import("std");
const assert = std.debug.assert;

const stdx = @import("stdx");
const MiB = stdx.MiB;

const CLIArgs = struct {
    /// What `copyhound writes` printed.
    writes: []const u8,
    /// The committed file.
    ledger: []const u8,
    /// Write the ledger from the server, keeping the reasons of the
    /// lines that did not change.
    update: bool = false,
};

const Kind = enum { memset, memcpy, memmove };

/// The first word of a reason: when the write runs.
const When = enum {
    /// Once, before the server takes a request.
    startup,
    /// In a command of the binary that is not the server.
    command,
    /// When a request is refused or fails.
    failure,
    /// When the process stops.
    crash,
    /// For a worker's run.
    worker,
    /// For a request that is served. The one a reviewer must accept.
    request,
};

const Line = struct {
    bytes: u32,
    kind: Kind,
    count: u32,
    function: []const u8,
    reason: []const u8,

    /// The same write, but for how many times the server holds it.
    fn same_write(a: Line, b: Line) bool {
        if (a.bytes != b.bytes) return false;
        if (a.kind != b.kind) return false;
        return std.mem.eql(u8, a.function, b.function);
    }

    /// The largest first; ties by kind and function, so that a ledger
    /// has one order.
    fn before(_: void, a: Line, b: Line) bool {
        if (a.bytes != b.bytes) return a.bytes > b.bytes;
        if (a.kind != b.kind) return @intFromEnum(a.kind) < @intFromEnum(b.kind);
        return std.mem.lessThan(u8, a.function, b.function);
    }

    fn reason_valid(line: Line) bool {
        const when, const why = stdx.cut(line.reason, ": ") orelse return false;
        if (std.meta.stringToEnum(When, when) == null) return false;
        return std.mem.trim(u8, why, " ").len > 0;
    }
};

/// A list longer than this is no use to the person who gives each line
/// a reason: raise `--bytes` in build.zig, and say so in the ledger's
/// head, before raising this.
const lines_max = 128;

const reason_separator = "  # ";

/// What the ledger's file begins with.
const ledger_head =
    \\# Every write of a fixed size over 4096 bytes in the example's server,
    \\# built for production: bytes, kind, how many times, function, reason.
    \\# Written by `./zig/zig build ledger -Dledger-update`; the reasons are
    \\# written by hand, and begin with when the write runs: startup, command,
    \\# failure, crash, worker or request. src/write_ledger.zig says more.
    \\
    \\
;

pub fn main() !void {
    var arena_instance = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    var args = try std.process.argsWithAllocator(arena);
    const cli_args = stdx.flags(&args, CLIArgs);

    const cwd = std.fs.cwd();
    const writes = try writes_parse(
        arena,
        try cwd.readFileAlloc(arena, cli_args.writes, MiB),
    );
    // A server that writes nothing large was not read: startup alone
    // fills its buffers.
    assert(writes.len > 0);
    const ledger_text = try cwd.readFileAlloc(arena, cli_args.ledger, MiB);

    var out = std.ArrayList(u8).init(arena);
    const ledger = try ledger_parse(arena, ledger_text, out.writer());
    if (cli_args.update) {
        reasons_keep(writes, ledger);
        try cwd.writeFile(.{ .sub_path = cli_args.ledger, .data = try render(arena, writes) });
        return;
    }
    try compare(arena, writes, ledger, ledger_text, out.writer());
    if (out.items.len == 0) return;
    const stderr = std.io.getStdErr().writer();
    try stderr.writeAll(out.items);
    try stderr.writeAll(
        \\
        \\A write of a fixed size costs all its bytes each time it runs, whatever is used of
        \\them. If a request that is served runs a new one, take the buffer out of the
        \\function or the struct: docs/internal/decision-bounded-work.md says how to find the
        \\line and what to do. Otherwise run
        \\
        \\    ./zig/zig build ledger -Dledger-update
        \\
        \\and give each new line of src/write_ledger.txt its reason.
        \\
    );
    std.process.exit(1);
}

/// The lines `copyhound writes` prints, `bytes kind function`: sorted,
/// the same write once with how many times it was there. No reasons.
fn writes_parse(arena: std.mem.Allocator, text: []const u8) ![]Line {
    var lines = std.ArrayList(Line).init(arena);
    var rows = std.mem.tokenizeScalar(u8, text, '\n');
    while (rows.next()) |row| {
        const bytes, const rest = stdx.cut(row, " ") orelse return error.BadWrite;
        const kind, const function = stdx.cut(rest, " ") orelse return error.BadWrite;
        if (function.len == 0) return error.BadWrite;
        const line: Line = .{
            .bytes = try std.fmt.parseInt(u32, bytes, 10),
            .kind = std.meta.stringToEnum(Kind, kind) orelse return error.BadWrite,
            .count = 1,
            .function = function,
            .reason = "",
        };
        for (lines.items) |*known| {
            if (!known.same_write(line)) continue;
            known.count += 1;
            break;
        } else {
            if (lines.items.len == lines_max) return error.TooManyWrites;
            try lines.append(line);
        }
    }
    std.mem.sort(Line, lines.items, {}, Line.before);
    return lines.items;
}

/// The lines of the committed file. One that cannot be read is said on
/// `out`, and is not in the list.
fn ledger_parse(arena: std.mem.Allocator, text: []const u8, out: anytype) ![]Line {
    var lines = std.ArrayList(Line).init(arena);
    var rows = std.mem.splitScalar(u8, text, '\n');
    var row_number: u32 = 0;
    while (rows.next()) |row| {
        row_number += 1;
        if (row.len == 0 or row[0] == '#') continue;
        if (ledger_line_parse(row)) |line| {
            try lines.append(line);
        } else {
            try out.print("src/write_ledger.txt:{}: not a line of a ledger: {s}\n", .{
                row_number,
                row,
            });
        }
    }
    return lines.items;
}

fn ledger_line_parse(row: []const u8) ?Line {
    const write, const reason = stdx.cut(row, reason_separator) orelse .{ row, "" };
    var columns = std.mem.tokenizeScalar(u8, write, ' ');
    const bytes = std.fmt.parseInt(u32, columns.next() orelse return null, 10) catch return null;
    const kind = std.meta.stringToEnum(Kind, columns.next() orelse return null) orelse
        return null;
    const count_text = stdx.cut_prefix(columns.next() orelse return null, "x") orelse return null;
    const count = std.fmt.parseInt(u32, count_text, 10) catch return null;
    const function = columns.next() orelse return null;
    if (columns.next() != null) return null;
    return .{
        .bytes = bytes,
        .kind = kind,
        .count = count,
        .function = function,
        .reason = std.mem.trim(u8, reason, " "),
    };
}

/// Give each write the reason the ledger has for it. A write held
/// another number of times is another line: its reason was not said of
/// what was added.
fn reasons_keep(writes: []Line, ledger: []const Line) void {
    for (writes) |*write| {
        assert(write.reason.len == 0);
        for (ledger) |line| {
            if (!line.same_write(write.*) or line.count != write.count) continue;
            write.reason = line.reason;
            break;
        }
    }
}

fn render(arena: std.mem.Allocator, lines: []const Line) ![]const u8 {
    var text = std.ArrayList(u8).init(arena);
    try text.appendSlice(ledger_head);
    for (lines) |line| {
        try line_print(line, text.writer());
        if (line.reason.len > 0) try text.writer().print("{s}{s}", .{
            reason_separator,
            line.reason,
        });
        try text.append('\n');
    }
    return text.items;
}

fn line_print(line: Line, out: anytype) !void {
    try out.print("{} {s} x{} {s}", .{
        line.bytes,
        @tagName(line.kind),
        line.count,
        line.function,
    });
}

/// Say on `out` what of the ledger is not so: a line `+` is in the
/// server and not in the ledger, a line `-` the other way round, a line
/// `?` has no reason. Nothing said: the ledger is the server's.
fn compare(
    arena: std.mem.Allocator,
    writes: []Line,
    ledger: []const Line,
    ledger_text: []const u8,
    out: anytype,
) !void {
    var different: u32 = 0;
    for (writes) |write| {
        if (find(ledger, write)) continue;
        different += 1;
        try out.writeAll("+ ");
        try line_print(write, out);
        try out.writeByte('\n');
    }
    for (ledger) |line| {
        if (!find(writes, line)) {
            different += 1;
            try out.writeAll("- ");
            try line_print(line, out);
            try out.writeByte('\n');
        } else if (!line.reason_valid()) {
            different += 1;
            try out.writeAll("? ");
            try line_print(line, out);
            try out.writeAll(": no reason, or it does not begin with startup:, command:, " ++
                "failure:, crash:, worker: or request:\n");
        }
    }
    if (different > 0) return;
    // The same lines, so the same file: one order, no line twice.
    reasons_keep(writes, ledger);
    if (!std.mem.eql(u8, ledger_text, try render(arena, writes))) {
        try out.writeAll("src/write_ledger.txt is not as `-Dledger-update` writes it\n");
    }
}

fn find(lines: []const Line, wanted: Line) bool {
    for (lines) |line| {
        if (line.same_write(wanted) and line.count == wanted.count) return true;
    }
    return false;
}

const writes_test =
    \\8416 memcpy server.commit
    \\262144 memset main.run
    \\8416 memcpy server.commit
    \\
;

/// What `compare` says of `writes_test` and the ledger's `lines`.
fn check(lines: []const u8, want: []const u8) !void {
    var arena_instance = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    const text = try std.mem.concat(arena, u8, &.{ ledger_head, lines });
    var out = std.ArrayList(u8).init(arena);
    const ledger = try ledger_parse(arena, text, out.writer());
    try compare(arena, try writes_parse(arena, writes_test), ledger, text, out.writer());
    try std.testing.expectEqualStrings(want, out.items);
}

test "a ledger that is the server's" {
    try check(
        \\262144 memset x1 main.run  # startup: the pool
        \\8416 memcpy x2 server.commit  # request: a dispatch
        \\
    , "");
}

test "a write new, gone, of another size, or held more times" {
    try check(
        \\262144 memset x1 main.run  # startup: the pool
        \\
    , "+ 8416 memcpy x2 server.commit\n");
    try check(
        \\262144 memset x1 main.run  # startup: the pool
        \\9000 memset x1 main.gone  # startup: gone
        \\8416 memcpy x1 server.commit  # request: a dispatch
        \\
    ,
        \\+ 8416 memcpy x2 server.commit
        \\- 9000 memset x1 main.gone
        \\- 8416 memcpy x1 server.commit
        \\
    );
}

test "a line with no reason, or one that does not say when" {
    const said = ": no reason, or it does not begin with startup:, command:, " ++
        "failure:, crash:, worker: or request:\n";
    try check(
        \\262144 memset x1 main.run
        \\8416 memcpy x2 server.commit  # it is fine
        \\
    , "? 262144 memset x1 main.run" ++ said ++ "? 8416 memcpy x2 server.commit" ++ said);
}

test "a ledger edited by hand into another order, or not a ledger" {
    try check(
        \\8416 memcpy x2 server.commit  # request: a dispatch
        \\262144 memset x1 main.run  # startup: the pool
        \\
    , "src/write_ledger.txt is not as `-Dledger-update` writes it\n");
    try check(
        \\262144 memset main.run
        \\262144 memset x1 main.run  # startup: the pool
        \\8416 memcpy x2 server.commit  # request: a dispatch
        \\
    , "src/write_ledger.txt:7: not a line of a ledger: 262144 memset main.run\n" ++
        "src/write_ledger.txt is not as `-Dledger-update` writes it\n");
}

test "an update keeps the reasons of the lines that did not change" {
    var arena_instance = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    const ledger = try ledger_parse(arena,
        \\262144 memset x1 main.run  # startup: the pool
        \\8416 memcpy x1 server.commit  # request: a dispatch
        \\
    , std.io.null_writer);
    const writes = try writes_parse(arena, writes_test);
    reasons_keep(writes, ledger);
    try std.testing.expectEqualStrings(ledger_head ++
        \\262144 memset x1 main.run  # startup: the pool
        \\8416 memcpy x2 server.commit
        \\
    , try render(arena, writes));
}
