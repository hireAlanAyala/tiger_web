//! `tiger-web replay [--call=<n>] <db or record file> [<reference>]`:
//! the project's handlers, as they are now, given a recorded CALL again
//! (`docs/internal/decision-failure-record.md`, "Replay").
//!
//! Not the log's replay tool (`replay.zig`, `tiger-replay`), which
//! applies a log of writes to a database. This one opens no database,
//! applies nothing and runs no worker: it gives the CALLs a record kept
//! (`--failures-calls`, which `tiger-web dev` passes, or
//! `--failures-inputs`) to the project's handlers in a process of the
//! SDK's (`tigerweb-replay`), shows what they print, and compares what
//! they answer now with what they answered then, byte for byte. A
//! debugging tool first: the record finds the input, the developer adds
//! a log line or an assertion, or attaches a debugger, and runs it
//! again. A determinism check second: an answer that differs from the
//! recorded one comes from changed handlers, or from something a
//! handler read that it was not given. Which of the two is said by the
//! fingerprints of the handlers' code (`Code`): the record's, stated by
//! the live sidecar's READY, and the replay process's, stated by its.
//!
//! Every record is checked before anything runs: a record without its
//! frames (production without `--failures-inputs`, a worker's run, a
//! native Zig handler's operation, which sends no CALL), one of another
//! protocol version or registry, or one whose frames do not check, is
//! refused, with the reason.
//!
//! The handlers' process is started with `sh -c <handlers>`, from the
//! current directory: the CLI gives the TypeScript SDK's command
//! (`cli.zig`). It is given the CALLs on its standard input and writes
//! its answers to the descriptor `TIGER_WEB_REPLAY_FD` names, each frame
//! `[len: u32 LE][frame]`, a READY first (`packages/ts/src/replay.ts`).
//! Its standard output and error are this process's: what the handlers
//! print appears between the lines this command writes. Nothing bounds
//! how long a handler takes: a debugger may hold it.
//!
//! Exit code: 0 when every CALL replayed gave its recorded answer, 1
//! when one did not (or its record holds no answer to compare with), 2
//! when the replay was refused or the handlers' process could not
//! answer.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const failure_record = @import("framework/failure_record.zig");
const protocol = @import("framework/protocol.zig");
const command = @import("failures_command.zig");

const SlotHeader = failure_record.SlotHeader;
const Target = failure_record.Target;

/// The environment variable that names the descriptor answers come back
/// on (`replay_fd_variable` in `packages/ts/src/replay.ts`).
pub const fd_variable = "TIGER_WEB_REPLAY_FD";

pub const Exit = enum(u8) {
    /// Every CALL gave the recorded answer.
    same = 0,
    /// A CALL gave another answer, or its record has none.
    different = 1,
    /// Nothing was replayed, or the handlers' process could not answer.
    refused = 2,
};

/// What the server binary knows of its project.
pub const Project = struct {
    names: command.Names,
    /// The operation's handler is native Zig: the server calls it with
    /// no CALL, so its record has nothing to replay.
    native: *const fn (operation: u16) bool,
};

/// A record to replay: its header, and its frames, checked.
const Replayed = struct {
    header: SlotHeader,
    call: []const u8,
    answer: []const u8,
};

/// The reference the file's records all have, when they have one: an
/// export (`failures --export`) holds one reference's. Null, said on
/// `err`, when the file has none or several.
pub fn sole_reference(source: Target, slot_count: u32, err: anytype) !?u128 {
    var header: SlotHeader = undefined;
    var reference: ?u128 = null;
    for (0..slot_count) |index| {
        const read = failure_record.slot_header_read(source, slot_count, @intCast(index), &header);
        if (read != .valid) continue;
        if (reference) |found| {
            if (found != header.reference) {
                try err.writeAll("error: the file holds records of more than one reference: " ++
                    "give the one to replay\n");
                return null;
            }
        }
        reference = header.reference;
    }
    if (reference == null) try err.writeAll("error: the file holds no record\n");
    return reference;
}

/// Replay the records of `reference` (or of its CALL `call_number`),
/// oldest first.
pub fn run(
    allocator: std.mem.Allocator,
    out: anytype,
    source: Target,
    slot_count: u32,
    reference: u128,
    call_number: ?u8,
    handlers: []const u8,
    project: Project,
) !Exit {
    assert(reference != 0);
    assert(handlers.len > 0);
    var arena_instance = std.heap.ArenaAllocator.init(allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    const records = try records_read(arena, source, slot_count, reference, call_number);
    if (records.len == 0) {
        try out.print("error: {x:0>32}: no record of CALL {?d}\n", .{ reference, call_number });
        return .refused;
    }
    var refused = false;
    for (records) |*record| {
        const unreplayable = refusal(record, project) orelse continue;
        try out.print("refused: {x:0>32} CALL {d}: {s}\n", .{
            reference,
            record.header.call_number,
            unreplayable.reason(),
        });
        refused = true;
    }
    if (refused) return .refused;

    var handlers_process = HandlersProcess.start(allocator, handlers, .shown) catch |err| {
        try out.print("error: the handlers' process could not be started ({}): {s}\n", .{
            err,
            handlers,
        });
        return .refused;
    };
    defer handlers_process.stop(out);

    const handlers_now = try ready_check(
        out,
        &handlers_process,
        records[0].header.registry_checksum,
        "its output is above",
        null,
    ) orelse return .refused;

    var exit: Exit = .same;
    for (records) |*record| {
        const outcome = try call_replay(
            arena,
            out,
            &handlers_process,
            record,
            project.names,
            handlers_now,
        );
        if (@intFromEnum(outcome) > @intFromEnum(exit)) exit = outcome;
        if (outcome == .refused) break;
    }
    return exit;
}

/// The CALL of one record of `reference` (its CALL `call_number`, named
/// when it has several), checked as one replay checks it, for
/// `failures --export=<file>.json` (`call_text.zig`): null, said on
/// `err`, when there is none, or it cannot be replayed.
pub fn call_pick(
    arena: std.mem.Allocator,
    err: anytype,
    source: Target,
    slot_count: u32,
    reference: u128,
    call_number: ?u8,
    project: Project,
) !?[]const u8 {
    assert(reference != 0);
    const records = try records_read(arena, source, slot_count, reference, call_number);
    if (records.len == 0) {
        try err.print("error: {x:0>32}: no record of CALL {?d}\n", .{ reference, call_number });
        return null;
    }
    if (records.len > 1) {
        try err.print("error: {x:0>32}: {d} records, a CALL each: name the one to write " ++
            "as text with --call=<n>\n", .{ reference, records.len });
        return null;
    }
    const record = &records[0];
    if (refusal(record, project)) |unreplayable| {
        try err.print("error: {x:0>32} CALL {d}: {s}\n", .{
            reference,
            record.header.call_number,
            unreplayable.reason(),
        });
        return null;
    }
    assert(record.call.len > 0);
    return record.call;
}

/// Give the handlers one CALL a text said (`tiger-web replay
/// <file>.json`, `call_text.zig`), already encoded by the server's
/// builders, and show what they answer: the CALL decoded, what the
/// handlers print, then their answer decoded and its page in full.
/// Nothing is compared: a CALL edited by hand has no recorded answer.
/// Exit: `same` (0) when the handlers answered, `different` (1) when
/// they refused it (a handler threw, or the SDK's limits refused its
/// answer: the SDK prints the error and its stack), `refused` (2) when
/// the handlers' process could not answer.
pub fn run_text(
    allocator: std.mem.Allocator,
    out: anytype,
    call: []const u8,
    handlers: []const u8,
    names: command.Names,
) !Exit {
    assert(call.len > 0);
    assert(handlers.len > 0);
    var arena_instance = std.heap.ArenaAllocator.init(allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    var handlers_process = HandlersProcess.start(allocator, handlers, .shown) catch |err| {
        try out.print("error: the handlers' process could not be started ({}): {s}\n", .{
            err,
            handlers,
        });
        return .refused;
    };
    defer handlers_process.stop(out);

    _ = try ready_check(
        out,
        &handlers_process,
        names.registry_checksum,
        "its output is above",
        null,
    ) orelse return .refused;
    try command.call_write(out, call, names, names.registry_checksum);
    try out.writeAll("--- the handlers' output ---\n");
    // No deadline: a debugger may hold the handlers (`all_call_timeout_ms`).
    const sent = handlers_process.call_send(call, null) catch |err| {
        try out.print("error: the CALL could not be sent ({}): the handlers' process " ++
            "ended\n", .{err});
        return .refused;
    };
    assert(sent == .sent);
    const answer = switch (try handlers_process.frame_receive(null)) {
        .frame => |frame| frame,
        .ended => {
            try out.writeAll("--- the handlers' process ended without answering ---\n");
            return .refused;
        },
        .late => unreachable,
    };
    try out.writeAll("--- end of the handlers' output ---\n");
    const decoded = try command.answer_decode(
        arena,
        command.call_function(call),
        answer,
        protocol.protocol_version,
    );
    for (decoded.fields) |field| try out.print("answer {s: <11}{s}\n", .{
        field.label,
        field.value,
    });
    if (decoded.page) |page| if (page.len > 0) {
        try out.print("--- the page ({d} bytes) ---\n{s}\n--- end of the page ---\n", .{
            page.len,
            page,
        });
    };
    if (answer.len < protocol.result_prefix_size) return .refused;
    const flag = answer[protocol.result_prefix_size - 1];
    if (flag == @intFromEnum(protocol.ResultFlag.failure)) return .different;
    return .same;
}

/// How many handlers' processes `--all` starts at once. Each CALL is
/// given to a process of its own (`run_all`), and starting one (node,
/// the TypeScript loader, the handlers' modules) takes about 350 ms,
/// against well under a millisecond to answer. Measured 2026-12-12, the
/// example's 29 handlers, Node 22, 28 cores: one after another, 350 ms
/// a CALL (a development ring of 4,096 calls in 24 minutes); 2 at once,
/// 186 ms; 4, 132 ms (9 minutes); 8, 86 ms. Each process holds about
/// 180 MB while it loads: 4 is 720 MB beside `dev` and an editor, 8
/// would be 1.4 GB for a third less time. The processes of a batch
/// start together and are then given their CALLs in recorded order, so
/// the output does not depend on this number.
const all_processes_max = 4;

/// How many differing CALLs `--all` shows in full, each a line and its
/// decoded difference (about four lines); the rest are counted. A
/// handler that keeps state makes most CALLs of its operation differ,
/// so past the first few the list repeats one cause: sixteen leave room
/// for the first differences of several operations, and keep them and
/// the summary within a screen or two. A CALL shown is replayed alone
/// to see its handlers' output and stack (`tiger-web replay <db>
/// <reference>`).
const all_differences_shown_max = 16;

/// How long `--all` gives a CALL's process, from its turn to its
/// answer: its READY, then the answer to its CALL. Live, a request's
/// CALL is given `protocol.sidecar_response_timeout_ms` (5 s), by a
/// process started long before; here the process is started for the
/// CALL, which takes about 350 ms alone (node, the TypeScript loader,
/// the handlers' modules) and longer with `all_processes_max` loading
/// at once on a machine busy with a test run. 5 s more for that, over
/// ten times what was measured: an answer given in time live is given
/// in time here. A handler that did not answer live was killed and its
/// record holds no answer, so it is skipped; one past this bound loops
/// or waits only in replay. Its process group is killed (the process
/// and anything it started), it is said as a CALL that differs, and
/// the run goes on to the next. A READY not given by then refuses the
/// run, as a process that ends before it does.
///
/// The single replay has no bound: a debugger may hold it
/// (`NODE_OPTIONS=--inspect-brk`), and its user is watching it.
const all_call_timeout_ms = protocol.sidecar_response_timeout_ms + 5_000;

comptime {
    assert(all_call_timeout_ms > protocol.sidecar_response_timeout_ms);
    assert(all_call_timeout_ms % 1_000 == 0);
    assert(all_call_timeout_ms <= std.math.maxInt(i32));
}

/// Whether the handlers that answer a CALL now are the ones that
/// answered it when it was recorded, by their fingerprints (the
/// record's, `SlotHeader.handlers_fingerprint`, and the handlers'
/// process's READY): what a different answer means. Replay never
/// refuses for changed handlers: a record run against newer code is a
/// regression check.
const Code = enum {
    /// The same fingerprint: a different answer comes from something a
    /// handler read that it was not given.
    same,
    /// Another fingerprint: the handlers, the project's lockfile or the
    /// SDK changed since; a different answer may be the edit.
    changed,
    /// The record names no code (0: no sidecar answered it, or one that
    /// did not say), or the handlers' process did not say.
    unknown,

    fn of(recorded: u128, now: u128) Code {
        if (recorded == 0 or now == 0) return .unknown;
        return if (recorded == now) .same else .changed;
    }

    /// What a CALL that differs with this code means, in a line.
    fn meaning(code: Code) []const u8 {
        return switch (code) {
            .same => "the handlers are the ones recorded: a handler depends on something " ++
                "it was not given",
            .changed => "the handlers have changed since this was recorded",
            .unknown => "the record does not say which handlers answered it",
        };
    }
};

/// What `--all` counts.
const Tally = struct {
    same: u32 = 0,
    different: u32 = 0,
    /// `different`, by whether the handlers were the recorded ones.
    different_by_code: std.EnumArray(Code, u32) = std.EnumArray(Code, u32).initFill(0),
    skipped: std.EnumArray(Unreplayable, u32) = std.EnumArray(Unreplayable, u32).initFill(0),

    fn skipped_total(tally: *const Tally) u32 {
        var total: u32 = 0;
        for (tally.skipped.values) |count| total += count;
        return total;
    }
};

/// `--all`: every record that can be replayed, oldest first, each CALL
/// in a handlers' process of its own, compared with its recorded
/// answer. Quiet for the same ones; a line and the decoded difference
/// for each that differs (the first `all_differences_shown_max`); then
/// the counts. A record that cannot be replayed is skipped and counted
/// by its reason, not refused: a file is written across builds (`dev`
/// builds the server again for a new operation and keeps the file, so
/// it holds records of two registries), and a worker's run or a record
/// without frames is no fault of the handlers.
///
/// A process of its own for each CALL, not one for all: the check is
/// that an answer depends only on its CALL. In one process, replayed in
/// recorded order, a handler that keeps state at the top of a module
/// sees the same history it saw live whenever the server ran one
/// sidecar process (the default) and was not restarted, and gives the
/// recorded answers: the check would pass the handler it exists to
/// catch. A fresh process gives every CALL the state of a module just
/// loaded, so any answer that read what an earlier CALL left differs.
/// The handlers' output is held back: a fresh process per CALL makes
/// every load line and every recorded throw's stack print again, once
/// per CALL, burying the differences; replaying one CALL shows it.
///
/// Work and memory are bounded by the file: one pass over its slots, at
/// most `all_processes_max` records' frames and processes at a time.
pub fn run_all(
    allocator: std.mem.Allocator,
    out: anytype,
    source: Target,
    slot_count: u32,
    path: []const u8,
    handlers: []const u8,
    project: Project,
) !Exit {
    assert(slot_count > 0);
    assert(handlers.len > 0);
    const found_buffer = try allocator.alloc(failure_record.Found, slot_count);
    defer allocator.free(found_buffer);

    const frames = try allocator.alloc([failure_record.frames_size]u8, all_processes_max);
    defer allocator.free(frames);

    var tally = Tally{};
    var batch: [all_processes_max]Replayed = undefined;
    var batch_count: u32 = 0;
    for (records_oldest(source, slot_count, found_buffer)) |found| {
        assert(batch_count < all_processes_max);
        const record = record_read(source, slot_count, found, &frames[batch_count]) orelse {
            tally.skipped.getPtr(.written_over).* += 1;
            continue;
        };
        const unreplayable = refusal(&record, project) orelse
            if (record.answer.len == 0) Unreplayable.answer_none else null;
        if (unreplayable) |reason| {
            tally.skipped.getPtr(reason).* += 1;
            continue;
        }
        batch[batch_count] = record;
        batch_count += 1;
        if (batch_count < all_processes_max) continue;
        const replayed = batch[0..batch_count];
        if (!try batch_replay(allocator, out, replayed, &tally, path, handlers, project)) {
            return .refused;
        }
        batch_count = 0;
    }
    if (batch_count > 0) {
        const replayed = batch[0..batch_count];
        if (!try batch_replay(allocator, out, replayed, &tally, path, handlers, project)) {
            return .refused;
        }
    }
    try summary_write(out, &tally, path);
    if (tally.different > 0) return .different;
    if (tally.same == 0) return .refused;
    return .same;
}

/// Every record whose header checks, oldest first, in `found`.
fn records_oldest(
    source: Target,
    slot_count: u32,
    found: []failure_record.Found,
) []failure_record.Found {
    assert(found.len >= slot_count);
    var header: SlotHeader = undefined;
    var count: u32 = 0;
    for (0..slot_count) |index| {
        const read = failure_record.slot_header_read(source, slot_count, @intCast(index), &header);
        if (read != .valid) continue;
        found[count] = .{ .index = @intCast(index), .sequence = header.sequence };
        count += 1;
    }
    std.mem.sort(failure_record.Found, found[0..count], {}, struct {
        fn older(_: void, a: failure_record.Found, b: failure_record.Found) bool {
            return a.sequence < b.sequence;
        }
    }.older);
    return found[0..count];
}

/// Start a process for each record, then give each its CALL in order
/// and compare. False when the run is refused: a process could not be
/// started, or was not ready.
fn batch_replay(
    allocator: std.mem.Allocator,
    out: anytype,
    records: []const Replayed,
    tally: *Tally,
    path: []const u8,
    handlers: []const u8,
    project: Project,
) !bool {
    assert(records.len > 0);
    assert(records.len <= all_processes_max);
    var arena_instance = std.heap.ArenaAllocator.init(allocator);
    defer arena_instance.deinit();

    var processes: [all_processes_max]HandlersProcess = undefined;
    var started: usize = 0;
    var ended: usize = 0;
    defer for (processes[ended..started]) |*process| {
        _ = process.end() catch {};
    };

    for (records) |_| {
        processes[started] = HandlersProcess.start(allocator, handlers, .held_back) catch |err| {
            try out.print("error: the handlers' process could not be started ({}): {s}\n", .{
                err,
                handlers,
            });
            return false;
        };
        started += 1;
    }
    for (records, processes[0..records.len]) |*record, *process| {
        const header = &record.header;
        // The turn begins: the process has been loading since it was
        // started, beside the batch's others.
        var deadline = try Deadline.start(all_call_timeout_ms);
        const where = try std.fmt.allocPrint(arena_instance.allocator(), "its output is held " ++
            "back by --all: replay one record to see it (tiger-web replay {s} {x:0>32})", .{
            path,
            header.reference,
        });
        const registry = header.registry_checksum;
        const handlers_now = try ready_check(out, process, registry, where, &deadline) orelse
            return false;
        const code = Code.of(header.handlers_fingerprint, handlers_now);

        const shown = tally.different < all_differences_shown_max;
        const outcome = try all_call_replay(
            arena_instance.allocator(),
            out,
            process,
            record,
            project.names,
            .{ .shown = shown, .code = code },
            &deadline,
        );
        ended += 1;
        const term = try process.end();
        try outcome_count(out, outcome, term, header, project.names, .{
            .shown = shown,
            .code = code,
        }, tally);
        _ = arena_instance.reset(.retain_capacity);
    }
    assert(ended == started);
    return true;
}

/// A CALL's outcome counted, and, for one with no answer when it is
/// `shown`, said (`all_call_replay` said a difference's).
fn outcome_count(
    out: anytype,
    outcome: CallOutcome,
    term: std.process.Child.Term,
    header: *const SlotHeader,
    names: command.Names,
    said: Said,
    tally: *Tally,
) !void {
    if (outcome != .same) tally.different_by_code.getPtr(said.code).* += 1;
    switch (outcome) {
        .same => tally.same += 1,
        .different => tally.different += 1,
        .unanswered => {
            tally.different += 1;
            if (!said.shown) return;
            try difference_head_write(out, header, names, said.code);
            try out.print("  the handlers' process ended without answering: {}\n", .{term});
        },
        .late => {
            tally.different += 1;
            if (!said.shown) return;
            try difference_head_write(out, header, names, said.code);
            try out.print("  no answer in {d} s: its process was killed (live, a CALL is " ++
                "given {d} s)\n", .{
                @divExact(all_call_timeout_ms, 1_000),
                @divExact(protocol.sidecar_response_timeout_ms, 1_000),
            });
        },
    }
}

/// How `--all` says a CALL that differs: in full or only counted, and
/// whether its handlers were the recorded ones.
const Said = struct {
    shown: bool,
    code: Code,
};

/// What became of one CALL of `--all`.
const CallOutcome = enum {
    same,
    different,
    /// The process ended before it answered.
    unanswered,
    /// Not answered in `all_call_timeout_ms`: its process was killed.
    late,
};

/// One CALL of `--all`: given to its process, its answer compared with
/// the recorded one, and, when it differs and is `shown`, said with its
/// decoded difference. `.late` when it was not answered by `deadline`.
fn all_call_replay(
    arena: std.mem.Allocator,
    out: anytype,
    process: *HandlersProcess,
    record: *const Replayed,
    names: command.Names,
    said: Said,
    deadline: *Deadline,
) !CallOutcome {
    assert(record.call.len > 0);
    assert(record.answer.len > 0);
    switch (process.call_send(record.call, deadline) catch return .unanswered) {
        .sent => {},
        .late => return .late,
    }
    const now = switch (try process.frame_receive(deadline)) {
        .frame => |frame| frame,
        .ended => return .unanswered,
        .late => return .late,
    };
    if (std.mem.eql(u8, record.answer, now)) return .same;
    if (!said.shown) return .different;

    try difference_head_write(out, &record.header, names, said.code);
    const function = command.call_function(record.call);
    const recorded_decoded =
        try command.answer_decode(arena, function, record.answer, protocol.protocol_version);
    const now_decoded =
        try command.answer_decode(arena, function, now, protocol.protocol_version);
    const parts = try command.answers_compare(out, &recorded_decoded, &now_decoded);
    if (parts == 0) {
        const at = std.mem.indexOfDiff(u8, record.answer, now).?;
        try out.print("  the bytes differ at byte {d}, in no part decoded\n", .{at});
    }
    return .different;
}

/// The lines that name a CALL whose answer differs, and what its
/// handlers were.
fn difference_head_write(
    out: anytype,
    header: *const SlotHeader,
    names: command.Names,
    code: Code,
) !void {
    try out.print("different: {x:0>32} CALL {d} ", .{ header.reference, header.call_number });
    try command.operation_write(out, names, header);
    try out.writeAll(", recorded ");
    try command.time_write(out, header.time_ms);
    try out.print("\n  {s}\n", .{code.meaning()});
}

/// `--all`'s counts: what was replayed, what was skipped and why.
fn summary_write(out: anytype, tally: *const Tally, path: []const u8) !void {
    if (tally.different > all_differences_shown_max) {
        try out.print("{d} more CALLs differ: counted, not shown\n", .{
            tally.different - all_differences_shown_max,
        });
    }
    const by_code = &tally.different_by_code;
    assert(by_code.get(.same) + by_code.get(.changed) + by_code.get(.unknown) == tally.different);
    try out.print("replayed {d}: {d} same, {d} different", .{
        tally.same + tally.different,
        tally.same,
        tally.different,
    });
    if (tally.different > 0) {
        try out.print(" ({d} with the handlers recorded, {d} with handlers changed since", .{
            by_code.get(.same),
            by_code.get(.changed),
        });
        if (by_code.get(.unknown) > 0) try out.print(", {d} unknown", .{by_code.get(.unknown)});
        try out.writeAll(")");
    }
    try out.print("; skipped {d}\n", .{tally.skipped_total()});
    for (tally.skipped.values, 0..) |count, index| {
        if (count == 0) continue;
        const reason = std.EnumArray(Unreplayable, u32).Indexer.keyForIndex(index);
        try out.print("  skipped {d}: {s}\n", .{ count, reason.summary() });
    }
    if (tally.different > 0) {
        if (by_code.get(.same) > 0) {
            try out.print("{d} differ with the handlers that were recorded: a handler depends " ++
                "on something it\nwas not given: state kept at the top of a module, the " ++
                "environment, a file it reads.\n", .{by_code.get(.same)});
        }
        if (by_code.get(.changed) > 0) {
            try out.print("{d} differ with handlers changed since they were recorded: the " ++
                "difference may be\nthe change.\n", .{by_code.get(.changed)});
        }
        if (by_code.get(.unknown) > 0) {
            try out.print("{d} differ with handlers the record does not name: either they " ++
                "have changed, or one\ndepends on something it was not given.\n", .{
                by_code.get(.unknown),
            });
        }
        try out.print("Each CALL ran in a process of its own. Replay one alone to see its " ++
            "handlers' output:\ntiger-web replay {s} <reference>\n", .{path});
    } else if (tally.same == 0) {
        try out.writeAll("error: nothing was replayed: no record holds a CALL with its " ++
            "answer (tiger-web dev keeps them;\na server keeps them with --failures-calls)\n");
    }
}

/// The records of the reference, oldest first, each with its frames
/// when they check (an empty CALL when they do not: `refusal` says so).
fn records_read(
    arena: std.mem.Allocator,
    source: Target,
    slot_count: u32,
    reference: u128,
    call_number: ?u8,
) ![]Replayed {
    const found_buffer = try arena.alloc(failure_record.Found, slot_count);
    var records = std.ArrayList(Replayed).init(arena);
    for (failure_record.find_all(source, slot_count, reference, found_buffer)) |found| {
        const frames = try arena.create([failure_record.frames_size]u8);
        // Written over since it was found: the server is running.
        const record = record_read(source, slot_count, found, frames) orelse continue;
        if (call_number) |number| if (record.header.call_number != number) continue;
        try records.append(record);
    }
    return records.items;
}

/// The record `found` names, its frames read into `frames` when they
/// check (an empty CALL when they do not: `refusal` says so). Null when
/// it was written over since it was found.
fn record_read(
    source: Target,
    slot_count: u32,
    found: failure_record.Found,
    frames: *[failure_record.frames_size]u8,
) ?Replayed {
    var header: SlotHeader = undefined;
    const read = failure_record.slot_header_read(source, slot_count, found.index, &header);
    if (read != .valid or header.sequence != found.sequence) return null;
    const bytes = command.frames_checked(source, slot_count, found.index, &header, frames);
    return .{
        .header = header,
        .call = if (bytes) |checked| checked[0..header.call_len] else "",
        .answer = if (bytes) |checked| checked[header.call_len..] else "",
    };
}

/// Why a record cannot be replayed. One replay refuses it, saying why;
/// `--all` skips it and counts it under its reason.
pub const Unreplayable = enum {
    worker_run,
    protocol_other,
    registry_other,
    native,
    no_call,
    inputs_not_kept,
    frames_damaged,
    call_not_sidecar,
    /// `--all` only: its CALL failed with no answer (a timeout, a
    /// process that ended), so there is nothing to compare with. One
    /// replay runs it and shows what the handlers answer now.
    answer_none,
    /// `--all` only: written over by a running server between its
    /// header's two reads.
    written_over,

    /// Said when one replay refuses it.
    pub fn reason(unreplayable: Unreplayable) []const u8 {
        return switch (unreplayable) {
            .worker_run => "a worker's run is never replayed: it reaches outside the server. " ++
                "Its record says how it ended; the action submitted for it replays",
            .protocol_other => "recorded in another protocol version: replay it with a " ++
                "server of the version that recorded it",
            .registry_other => "recorded with another registry of actions: its action " ++
                "numbers name other actions in this build",
            .native => "its handler is native Zig: the server calls it with no CALL, so " ++
                "there is nothing to replay",
            .no_call => "no CALL was sent for it: nothing to replay",
            .inputs_not_kept => "its inputs were not kept: the server ran without " ++
                "--failures-inputs (tiger-web dev keeps them)",
            .frames_damaged => "its frames do not match their checksum: damaged, or written " ++
                "over by a running server",
            .call_not_sidecar => "its CALL is not one a sidecar answers",
            .answer_none => "its CALL failed with no answer: nothing to compare with",
            .written_over => "written over by a running server while it was read",
        };
    }

    /// Said in `--all`'s summary, after the count.
    fn summary(unreplayable: Unreplayable) []const u8 {
        return switch (unreplayable) {
            .worker_run => "a worker's run (never replayed)",
            .protocol_other => "of another protocol version",
            .registry_other => "of another registry of actions (the project gained " ++
                "or lost one since)",
            .native => "of a native Zig handler (no CALL)",
            .no_call => "no CALL sent",
            .inputs_not_kept => "inputs not kept",
            .frames_damaged => "frames damaged",
            .call_not_sidecar => "a CALL no sidecar answers",
            .answer_none => "a CALL that failed with no answer to compare with",
            .written_over => "written over while read",
        };
    }
};

/// Why a record cannot be replayed, or null when it can.
fn refusal(record: *const Replayed, project: Project) ?Unreplayable {
    const header = &record.header;
    if (header.slot_kind == @intFromEnum(failure_record.SlotKind.worker_run)) return .worker_run;
    if (header.protocol_version != protocol.protocol_version) return .protocol_other;
    if (header.registry_checksum != project.names.registry_checksum) return .registry_other;
    if (project.native(header.operation)) return .native;
    if (header.call_len == 0) {
        if (header.call_number == 0) return .no_call;
        return .inputs_not_kept;
    }
    if (record.call.len == 0) return .frames_damaged;
    const function = command.call_function(record.call);
    if (!std.mem.eql(u8, function, "handle_render") and
        !std.mem.eql(u8, function, "route_prefetch") and
        !std.mem.eql(u8, function, "submitted_prefetch"))
    {
        return .call_not_sidecar;
    }
    return null;
}

/// The handlers' process: started with two pipes, the CALLs in on its
/// standard input, the answers out on a descriptor of their own.
pub const HandlersProcess = struct {
    allocator: std.mem.Allocator,
    child: std.process.Child,
    answers: std.fs.File,
    /// One frame read at a time: the answer in hand.
    frame: *[protocol.frame_max]u8,
    output: Output,

    /// What the handlers print: the terminal's (one replay), or held
    /// back (`--all`: `run_all` says why). Held back, the process leads
    /// a process group of its own, killed whole when it ends
    /// (`all_call_timeout_ms`) and waited for whole (`group_reap`), and
    /// its input does not block. Shown, it stays in replay's group, the
    /// terminal's: a debugger reads the terminal, and Ctrl-C reaches it.
    const Output = enum { shown, held_back };

    /// A frame, or why there is none.
    const Received = union(enum) {
        frame: []const u8,
        /// The process ended before it.
        ended,
        /// Its deadline passed first (`--all` only).
        late,
    };

    pub fn start(
        allocator: std.mem.Allocator,
        handlers: []const u8,
        output: Output,
    ) !HandlersProcess {
        // Both ends are closed on exec but the one the child writes to:
        // that one alone is inherited, and closed here once it is.
        const fds = try std.posix.pipe2(.{ .CLOEXEC = true });
        errdefer std.posix.close(fds[0]);
        defer std.posix.close(fds[1]);

        _ = try std.posix.fcntl(fds[1], std.posix.F.SETFD, 0);

        var environment = try std.process.getEnvMap(allocator);
        defer environment.deinit();

        var fd_text: [16]u8 = undefined;
        try environment.put(fd_variable, try std.fmt.bufPrint(&fd_text, "{d}", .{fds[1]}));

        const frame = try allocator.create([protocol.frame_max]u8);
        errdefer allocator.destroy(frame);

        if (output == .held_back) try reaper_become();

        var child = std.process.Child.init(&.{ "sh", "-c", handlers }, allocator);
        child.env_map = &environment;
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = if (output == .shown) .Inherit else .Ignore;
        child.stderr_behavior = if (output == .shown) .Inherit else .Ignore;
        // Zero: a group of its own, numbered by its pid. Set in the child
        // before its exec, which `spawn` waits for.
        if (output == .held_back) child.pgid = 0;
        try child.spawn();
        errdefer {
            if (output == .held_back) group_kill(child.id);
            _ = child.wait() catch {};
            if (output == .held_back) group_reap(child.id);
        }

        if (output == .held_back) {
            const stdin = child.stdin.?.handle;
            const flags = try std.posix.fcntl(stdin, std.posix.F.GETFL, 0);
            const nonblock: usize = 1 << @bitOffsetOf(std.posix.O, "NONBLOCK");
            _ = try std.posix.fcntl(stdin, std.posix.F.SETFL, flags | nonblock);
        }
        return .{
            .allocator = allocator,
            .child = child,
            .answers = .{ .handle = fds[0] },
            .frame = frame,
            .output = output,
        };
    }

    /// Its input closed, it ends. Held back, its group is killed first:
    /// a process that answered and does not end, or never answered,
    /// would hold the wait forever, and nothing it started is left. The
    /// group is waited for whole, not its leader alone (`group_reap`):
    /// when this returns, none of its processes is still ending.
    pub fn end(process: *HandlersProcess) !std.process.Child.Term {
        const leader = process.child.id;
        if (process.output == .held_back) group_kill(leader);
        process.allocator.destroy(process.frame);
        if (process.child.stdin) |stdin| {
            stdin.close();
            process.child.stdin = null;
        }
        process.answers.close();
        // After the leader's wait, which `Child` makes itself: the group
        // reaped first would take the leader's exit from it.
        const term = process.child.wait();
        if (process.output == .held_back) group_reap(leader);
        return term;
    }

    /// This process made the reaper of what a held-back process leaves
    /// (`PR_SET_CHILD_SUBREAPER`, which needs no privilege): a process
    /// of its group whose parent ends is then this process's child, not
    /// the system's reaper's, and `group_reap` waits for it. The command
    /// is `sh -c <handlers>`, and `sh` forks the handlers' `node` (dash
    /// does not exec the command it is given): the group's leader is
    /// `sh`, and `node` its child. Killed together, `sh` ends at once
    /// and `node`, its heap and threads torn down, after: waited for by
    /// nobody here, it went on ending after replay had returned, in the
    /// project's directory (`test-project`'s "replay --all ... each
    /// alone" counted it). Set at each start, so that no held-back
    /// process runs without it; setting it again changes nothing.
    ///
    /// Linux only. Elsewhere there is no such reaper, and a process the
    /// command started may still be ending when replay returns: a
    /// command that execs `node` (as a project's start line does) leaves
    /// none.
    fn reaper_become() !void {
        if (builtin.os.tag != .linux) return;
        const linux = std.os.linux;
        const option = @intFromEnum(linux.PR.SET_CHILD_SUBREAPER);
        switch (linux.E.init(linux.prctl(option, 1, 0, 0, 0))) {
            .SUCCESS => {},
            // A kernel before 3.4, or a filter refusing the call.
            else => return error.ReaperRefused,
        }
    }

    /// Every process of the group `leader` led, waited for, after its
    /// leader's own wait: each was killed (`group_kill`), and each is
    /// this process's child, forked by it or, its parent ended, made
    /// its child (`reaper_become`). Ends when this process has no child
    /// left in the group. A process that left the group (`setsid`, a
    /// daemon) was not killed and is not waited for: it left the
    /// command's lifetime on purpose, as the supervisor's limits say.
    ///
    /// Bounded: the group gains no process after the kill (a fork under
    /// way when it landed gives its child the same signal), and each
    /// pass reaps one, so a group has no more passes than the kernel
    /// has process ids (`PID_MAX_LIMIT`, 2^22). A wait a signal
    /// interrupts reaps none and is made again.
    fn group_reap(leader: std.posix.pid_t) void {
        assert(leader > 0);
        if (builtin.os.tag != .linux) return;
        const linux = std.os.linux;
        const passes_max = 1 << 22;
        for (0..passes_max) |_| {
            var status: u32 = 0;
            const rc = linux.waitpid(-leader, &status, 0);
            switch (linux.E.init(rc)) {
                .SUCCESS => assert(@as(isize, @bitCast(rc)) > 0),
                // None of its processes is left: ended and reaped.
                .CHILD => return,
                .INTR => {},
                // A group number this process made, and a status it holds.
                else => unreachable,
            }
        } else unreachable;
    }

    /// Every process of the group `leader` leads. One already ended
    /// and not yet waited for still holds its group, so the group is
    /// there until `wait`.
    fn group_kill(leader: std.posix.pid_t) void {
        assert(leader > 0);
        std.posix.kill(-leader, std.posix.SIG.KILL) catch |err| switch (err) {
            // Every member ended and the leader was waited for: not
            // reached before `wait`, but nothing is left to kill.
            error.ProcessNotFound => {},
            // The group is replay's own child's: never another user's.
            error.PermissionDenied => unreachable,
            error.Unexpected => {},
        };
    }

    /// Ended, its exit said when it is not 0.
    fn stop(process: *HandlersProcess, out: anytype) void {
        const term = process.end() catch |err| {
            out.print("error: the handlers' process could not be waited for: {}\n", .{
                err,
            }) catch {};
            return;
        };
        term_write(out, term) catch {};
    }

    /// The CALL written to the process's input, by `deadline` when one
    /// is given (held back: the input does not block, and a CALL is
    /// larger than a pipe holds).
    pub fn call_send(
        process: *HandlersProcess,
        call: []const u8,
        deadline: ?*Deadline,
    ) !enum { sent, late } {
        assert(call.len <= protocol.frame_max);
        assert((deadline != null) == (process.output == .held_back));
        var length: [4]u8 = undefined;
        std.mem.writeInt(u32, &length, @intCast(call.len), .little);
        const stdin = process.child.stdin.?;
        const by = deadline orelse {
            try stdin.writeAll(&length);
            try stdin.writeAll(call);
            return .sent;
        };
        for ([_][]const u8{ &length, call }) |bytes| {
            var written: usize = 0;
            while (written < bytes.len) {
                if (!try by.wait(stdin.handle, std.posix.POLL.OUT)) return .late;
                const count = std.posix.write(stdin.handle, bytes[written..]) catch |err|
                    switch (err) {
                        error.WouldBlock => continue,
                        else => |e| return e,
                    };
                written += count;
            }
        }
        return .sent;
    }

    /// The next frame, by `deadline` when one is given.
    pub fn frame_receive(process: *HandlersProcess, deadline: ?*Deadline) !Received {
        var length: [4]u8 = undefined;
        switch (try process.bytes_receive(&length, deadline)) {
            .received => {},
            .ended => return .ended,
            .late => return .late,
        }
        const len = std.mem.readInt(u32, &length, .little);
        if (len > protocol.frame_max) return error.FrameTooLong;
        switch (try process.bytes_receive(process.frame[0..len], deadline)) {
            .received => {},
            .ended => return .ended,
            .late => return .late,
        }
        return .{ .frame = process.frame[0..len] };
    }

    /// `buffer` filled from the answers' pipe. Each read is made once
    /// the pipe holds bytes or has closed, so none blocks past
    /// `deadline`.
    fn bytes_receive(
        process: *HandlersProcess,
        buffer: []u8,
        deadline: ?*Deadline,
    ) !enum { received, ended, late } {
        const fd = process.answers.handle;
        var read: usize = 0;
        while (read < buffer.len) {
            if (deadline) |by| if (!try by.wait(fd, std.posix.POLL.IN)) return .late;
            const count = try std.posix.read(fd, buffer[read..]);
            if (count == 0) return .ended;
            read += count;
        }
        assert(read == buffer.len);
        return .received;
    }
};

/// When a CALL's turn in `--all` ends (`all_call_timeout_ms`), on the
/// monotonic clock.
pub const Deadline = struct {
    timer: std.time.Timer,
    timeout_ms: u32,

    pub fn start(timeout_ms: u32) !Deadline {
        assert(timeout_ms > 0);
        return .{ .timer = try std.time.Timer.start(), .timeout_ms = timeout_ms };
    }

    /// Until `fd` is ready for `events` (or closed at the other end):
    /// true, or false when the deadline passed first.
    fn wait(deadline: *Deadline, fd: std.posix.fd_t, events: i16) !bool {
        assert(events == std.posix.POLL.IN or events == std.posix.POLL.OUT);
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        // Each pass waits for what is left of the time, so the loop ends
        // when it is spent: poll returns before it only when ready.
        while (true) {
            const elapsed_ms = deadline.timer.read() / std.time.ns_per_ms;
            if (elapsed_ms >= deadline.timeout_ms) return false;
            const left_ms: i32 = @intCast(deadline.timeout_ms - elapsed_ms);
            if (try std.posix.poll(&fds, left_ms) > 0) {
                assert(fds[0].revents != 0);
                return true;
            }
        }
    }
};

/// How a handlers' process ended, said when it is not an exit of 0.
fn term_write(out: anytype, term: std.process.Child.Term) !void {
    switch (term) {
        .Exited => |code| if (code != 0) {
            try out.print("the handlers' process exited with code {d}\n", .{code});
        },
        else => try out.print("the handlers' process ended: {}\n", .{term}),
    }
}

/// The handlers' READY: the protocol version their SDK speaks and the
/// registry they were loaded with, which must be the record's, and the
/// fingerprint of their code, returned (0 when it does not say), which
/// is compared and never refused. Null when refused. `output_where`
/// ends the line said when it never came, by `deadline` when one is
/// given. The build's digest is not compared: replay gives a CALL as it
/// was recorded to the handlers as they are now and uses none of this
/// server's rules, so the registry is what must agree; either of the
/// project's servers replays. Nor is the role (protocol 16): replay's
/// process is a request one (`packages/ts/src/replay.ts`), and what its
/// READY states there changes nothing replay sends; either role that
/// `parse_ready_frame` reads is taken.
fn ready_check(
    out: anytype,
    process: *HandlersProcess,
    registry_checksum: u32,
    output_where: []const u8,
    deadline: ?*Deadline,
) !?u128 {
    const frame = switch (try process.frame_receive(deadline)) {
        .frame => |frame| frame,
        .ended => {
            try out.print("error: the handlers' process ended before it was ready: {s}\n", .{
                output_where,
            });
            return null;
        },
        .late => {
            try out.print("error: the handlers' process was not ready in {d} s: {s}\n", .{
                @divExact(all_call_timeout_ms, 1_000),
                output_where,
            });
            return null;
        },
    };
    const ready = protocol.parse_ready_frame(frame) orelse {
        try out.print("error: the handlers' process began with {d} bytes that are not " ++
            "a READY\n", .{frame.len});
        return null;
    };
    if (ready.version != protocol.protocol_version) {
        try out.print("error: the handlers speak protocol version {d}, and this server " ++
            "{d}: build the project again\n", .{ ready.version, protocol.protocol_version });
        return null;
    }
    if (ready.registry_checksum != registry_checksum) {
        try out.print("error: the handlers were loaded with registry {x:0>8}, and the " ++
            "CALL is of {x:0>8}: build the project again (tiger-web build, or dev)\n", .{
            ready.registry_checksum,
            registry_checksum,
        });
        return null;
    }
    return ready.handlers_fingerprint;
}

/// Replay one record: say what it is, give its CALL to the handlers,
/// and compare what they answer with what was recorded.
fn call_replay(
    arena: std.mem.Allocator,
    out: anytype,
    process: *HandlersProcess,
    record: *const Replayed,
    names: command.Names,
    handlers_now: u128,
) !Exit {
    const header = &record.header;
    const code = Code.of(header.handlers_fingerprint, handlers_now);
    try record_describe(out, header, names, record.call, handlers_now);
    try out.writeAll("--- the handlers' output ---\n");
    // No deadline: a debugger may hold the handlers (`all_call_timeout_ms`).
    const sent = process.call_send(record.call, null) catch |err| {
        try out.print("error: the CALL could not be sent ({}): the handlers' process " ++
            "ended\n", .{err});
        return .refused;
    };
    assert(sent == .sent);
    const now = switch (try process.frame_receive(null)) {
        .frame => |frame| frame,
        .ended => {
            try out.writeAll("--- the handlers' process ended without answering ---\n");
            return .refused;
        },
        .late => unreachable,
    };
    try out.writeAll("--- end of the handlers' output ---\n");
    const function = command.call_function(record.call);
    const now_decoded =
        try command.answer_decode(arena, function, now, protocol.protocol_version);
    if (record.answer.len == 0) {
        try out.print("nothing to compare: the record holds no answer (its CALL failed: " ++
            "{s}). What the handlers answer now:\n", .{
            command.enum_name(failure_record.Cause, header.cause),
        });
        for (now_decoded.fields) |field| try out.print("  {s: <16}{s}\n", .{
            field.label,
            field.value,
        });
        return .different;
    }
    if (std.mem.eql(u8, record.answer, now)) {
        try same_write(out, header, record.answer);
        return .same;
    }
    try out.writeAll("different: the answer is not the recorded one.\n");
    const recorded_decoded =
        try command.answer_decode(arena, function, record.answer, protocol.protocol_version);
    const parts = try command.answers_compare(out, &recorded_decoded, &now_decoded);
    if (parts == 0) {
        const at = std.mem.indexOfDiff(u8, record.answer, now).?;
        try out.print("  the bytes differ at byte {d}, in no part decoded above\n", .{at});
    }
    switch (code) {
        .same => try out.writeAll("The handlers are the ones recorded: a handler depends on " ++
            "something it was not\ngiven: state kept at the top of a module, the environment, " ++
            "a file it reads.\n"),
        .changed => try out.writeAll("The handlers have changed since this was recorded: the " ++
            "difference may be the\nchange. Replay runs the handlers as they are now.\n"),
        .unknown => try out.writeAll("The record does not say which handlers answered it. " ++
            "Either they have changed\nsince, or one depends on something it was not given: " ++
            "state kept at the top of a\nmodule, the environment, a file it reads.\n"),
    }
    return .different;
}

/// What is replayed: the reference and CALL, when it was recorded and
/// what became of it, then the CALL decoded.
fn record_describe(
    out: anytype,
    header: *const SlotHeader,
    names: command.Names,
    call: []const u8,
    handlers_now: u128,
) !void {
    try out.print("replay {x:0>32} CALL {d}\n", .{ header.reference, header.call_number });
    try out.writeAll("recorded          ");
    try command.time_write(out, header.time_ms);
    try out.print(", {s}, ", .{command.enum_name(failure_record.SlotKind, header.slot_kind)});
    if (header.answered()) {
        try out.writeAll("answered\n");
    } else {
        try out.print("{s} at {s}: {s} ({s})\n", .{
            command.enum_name(failure_record.Outcome, header.outcome),
            command.stage_name(header.stage),
            command.enum_name(failure_record.Cause, header.cause),
            command.enum_name(failure_record.Kind, header.kind),
        });
        if (header.failure_text_len > 0) {
            try out.print("failure text      {s}\n", .{header.text()});
        }
    }
    try out.writeAll("action            ");
    try command.operation_write(out, names, header);
    try out.writeAll("\nhandlers          ");
    try command.fingerprint_write(out, header.handlers_fingerprint);
    try out.writeAll(" recorded, ");
    try command.fingerprint_write(out, handlers_now);
    try out.print(" now ({s})\n", .{switch (Code.of(header.handlers_fingerprint, handlers_now)) {
        .same => "the same",
        .changed => "changed",
        .unknown => "unknown",
    }});
    try command.call_write(out, call, names, header.registry_checksum);
}

/// The same answer: said, and, for a record of a failure, what that
/// means.
fn same_write(out: anytype, header: *const SlotHeader, answer: []const u8) !void {
    assert(answer.len >= protocol.result_prefix_size);
    if (header.answered()) {
        return out.print("same: the answer is the recorded one, byte for byte ({d} bytes).\n", .{
            answer.len,
        });
    }
    const flag = answer[protocol.result_prefix_size - 1];
    if (flag == @intFromEnum(protocol.ResultFlag.failure)) {
        return out.writeAll("same: it fails as it did when recorded, with the same text.\n");
    }
    try out.print("same: the handlers answer as they did. What failed came after their " ++
        "answer, in the\nserver ({s}): replay runs no SQL and applies nothing, so that part " ++
        "is not run again.\n", .{command.enum_name(failure_record.Cause, header.cause)});
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

const test_registry: u32 = 0x5eed_0002;

fn test_name_of(operation: u16) ?[]const u8 {
    return switch (operation) {
        7 => "create_thing",
        8 => "native_thing",
        else => null,
    };
}

fn test_native(operation: u16) bool {
    return operation == 8;
}

const test_project = Project{
    .names = .{ .registry_checksum = test_registry, .name_of = &test_name_of },
    .native = &test_native,
};

test "replay: a record that cannot be replayed is refused, saying why" {
    const header = SlotHeader{
        .reference = 0xabc,
        .registry_checksum = test_registry,
        .protocol_version = protocol.protocol_version,
        .operation = 7,
        .slot_kind = @intFromEnum(failure_record.SlotKind.request),
        .call_number = 1,
        .call_len = 11 + "handle_render".len,
        .answer_len = 10,
    };
    var call: [24]u8 = undefined;
    _ = protocol.build_call(&call, 1, "handle_render", "").?;
    var record = Replayed{ .header = header, .call = &call, .answer = "" };
    try testing.expectEqual(@as(?Unreplayable, null), refusal(&record, test_project));

    const cases = [_]struct { change: *const fn (*Replayed) void, says: []const u8 }{
        .{ .change = &struct {
            fn f(r: *Replayed) void {
                r.header.slot_kind = @intFromEnum(failure_record.SlotKind.worker_run);
            }
        }.f, .says = "a worker's run is never replayed" },
        .{ .change = &struct {
            fn f(r: *Replayed) void {
                r.header.protocol_version -= 1;
            }
        }.f, .says = "another protocol version" },
        .{ .change = &struct {
            fn f(r: *Replayed) void {
                r.header.registry_checksum += 1;
            }
        }.f, .says = "another registry" },
        .{ .change = &struct {
            fn f(r: *Replayed) void {
                r.header.operation = 8;
            }
        }.f, .says = "native Zig" },
        .{ .change = &struct {
            fn f(r: *Replayed) void {
                r.header.call_len = 0;
                r.header.answer_len = 0;
            }
        }.f, .says = "were not kept" },
        .{ .change = &struct {
            fn f(r: *Replayed) void {
                r.header.call_len = 0;
                r.header.call_number = 0;
            }
        }.f, .says = "no CALL was sent" },
        .{ .change = &struct {
            fn f(r: *Replayed) void {
                r.call = "";
            }
        }.f, .says = "do not match their checksum" },
        .{ .change = &struct {
            fn f(r: *Replayed) void {
                r.call = r.call[0 .. r.call.len - 1];
            }
        }.f, .says = "not one a sidecar answers" },
    };
    for (cases) |case| {
        record = .{ .header = header, .call = &call, .answer = "" };
        case.change(&record);
        const unreplayable = refusal(&record, test_project) orelse
            return error.TestUnexpectedResult;
        const reason = unreplayable.reason();
        if (std.mem.indexOf(u8, reason, case.says) == null) {
            std.debug.print("refusal: {s}\nexpected: {s}\n", .{ reason, case.says });
            return error.TestUnexpectedResult;
        }
    }
}

test "replay: a submitted operation's first trip is replayed, and a completion is no CALL" {
    // Protocol 16: a worker's run is answered in a worker process and
    // never replayed; the operation it names, or its failure operation,
    // is submitted, and its first trip is a `submitted_prefetch`.
    var call: [64]u8 = undefined;
    const header = SlotHeader{
        .reference = 0xabc,
        .registry_checksum = test_registry,
        .protocol_version = protocol.protocol_version,
        .operation = 7,
        .slot_kind = @intFromEnum(failure_record.SlotKind.submitted),
        .call_number = 1,
        .call_len = 11 + "submitted_prefetch".len,
        .answer_len = 10,
    };
    const submitted_len = protocol.build_call(&call, 1, "submitted_prefetch", "").?;
    var record = Replayed{ .header = header, .call = call[0..submitted_len], .answer = "" };
    try testing.expectEqual(@as(?Unreplayable, null), refusal(&record, test_project));

    const completion_len = protocol.build_call(&call, 1, "worker_completion", "").?;
    record.call = call[0..completion_len];
    try testing.expectEqual(@as(?Unreplayable, .call_not_sidecar), refusal(&record, test_project));
}

test "replay: a record of protocol 14 is refused, saying its version" {
    // Protocol 15 added the build's digest to READY: a record of 14 was
    // answered by a sidecar that stated none.
    comptime assert(protocol.protocol_version > 14);
    const header = SlotHeader{
        .reference = 0xabc,
        .registry_checksum = test_registry,
        .protocol_version = 14,
        .operation = 7,
        .slot_kind = @intFromEnum(failure_record.SlotKind.request),
        .call_number = 1,
        .call_len = 11 + "handle_render".len,
        .answer_len = 10,
    };
    var call: [24]u8 = undefined;
    _ = protocol.build_call(&call, 1, "handle_render", "").?;
    const record = Replayed{ .header = header, .call = &call, .answer = "" };
    const unreplayable = refusal(&record, test_project) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(Unreplayable.protocol_other, unreplayable);
    const reason = unreplayable.reason();
    try testing.expect(std.mem.indexOf(u8, reason, "another protocol version") != null);
}

test "replay: a file of one reference's records names it, and one of several is refused" {
    const memory = try testing.allocator.alloc(u8, failure_record.file_size(4));
    defer testing.allocator.free(memory);

    @memset(memory, 0);
    var writer = failure_record.Writer.init_memory(memory, .{
        .slot_count = 4,
        .inputs = true,
        .calls = false,
        .registry_checksum = test_registry,
    });
    var output = std.ArrayList(u8).init(testing.allocator);
    defer output.deinit();

    try testing.expectEqual(@as(?u128, null), try sole_reference(
        writer.target,
        4,
        output.writer(),
    ));
    try testing.expect(std.mem.indexOf(u8, output.items, "no record") != null);
    var record = failure_record.Record{
        .reference = 0xabc,
        .time_ms = 1_765_000_000_000,
        .slot_kind = .request,
        .operation = 7,
        .stage = .handle_pending,
        .cause = .sidecar_failed,
        .outcome = .failed,
        .call_number = 1,
        .call_duration = .{ .ticks = 0, .tick_ms = 10 },
    };
    _ = writer.write(&record);
    record.call_number = 2;
    _ = writer.write(&record);
    try testing.expectEqual(@as(?u128, 0xabc), try sole_reference(
        writer.target,
        4,
        output.writer(),
    ));
    record.reference = 0xdef;
    _ = writer.write(&record);
    output.clearRetainingCapacity();
    try testing.expectEqual(@as(?u128, null), try sole_reference(
        writer.target,
        4,
        output.writer(),
    ));
    try testing.expect(std.mem.indexOf(u8, output.items, "more than one reference") != null);
}

test "replay: a difference is said with whether the handlers were the recorded ones" {
    try testing.expectEqual(Code.same, Code.of(0xabc, 0xabc));
    try testing.expectEqual(Code.changed, Code.of(0xabc, 0xabd));
    try testing.expectEqual(Code.unknown, Code.of(0, 0xabc));
    try testing.expectEqual(Code.unknown, Code.of(0xabc, 0));
    try testing.expectEqual(Code.unknown, Code.of(0, 0));

    var output = std.ArrayList(u8).init(testing.allocator);
    defer output.deinit();

    var tally = Tally{ .same = 3, .different = 4 };
    tally.different_by_code.set(.same, 1);
    tally.different_by_code.set(.changed, 3);
    try summary_write(output.writer(), &tally, "app.db");
    try testing.expect(std.mem.indexOf(u8, output.items, "replayed 7: 3 same, 4 different " ++
        "(1 with the handlers recorded, 3 with handlers changed since); skipped 0\n") != null);
    try testing.expect(std.mem.indexOf(u8, output.items, "1 differ with the handlers that " ++
        "were recorded") != null);
    try testing.expect(std.mem.indexOf(u8, output.items, "3 differ with handlers changed") != null);
    try testing.expect(std.mem.indexOf(u8, output.items, "unknown") == null);

    output.clearRetainingCapacity();
    tally.different_by_code.set(.unknown, 1);
    tally.different_by_code.set(.changed, 2);
    try summary_write(output.writer(), &tally, "app.db");
    try testing.expect(std.mem.indexOf(u8, output.items, "(1 with the handlers recorded, " ++
        "2 with handlers changed since, 1 unknown)") != null);
}

test "replay: --all's handlers' process is waited for whole, what its command forked too" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // In a process of its own: it becomes a reaper for good
    // (`reaper_become`), which this binary's other tests are not.
    const helper = try std.posix.fork();
    if (helper == 0) {
        const code: u8 = if (held_back_reaped()) 0 else 1;
        std.c._exit(code);
    }
    const result = std.posix.waitpid(helper, 0);
    try testing.expect(std.posix.W.IFEXITED(result.status));
    try testing.expectEqual(@as(u32, 0), std.posix.W.EXITSTATUS(result.status));
}

/// The helper of the test above: a held-back command whose `sh` forks
/// a child that does not end by itself, as dash forks `node`, says the
/// child is forked, and is ended. Then nothing of its group is left,
/// not even a process still ending or a zombie: a signal 0 to the group
/// finds none. Before `group_reap` the child, killed with `sh` and
/// waited for by nobody here, was often still there. Several times, as
/// it was a race.
fn held_back_reaped() bool {
    const command_forks = "sleep 600 & echo forked >&$" ++ fd_variable ++ "; wait";
    for (0..8) |_| {
        var process = HandlersProcess.start(
            std.heap.page_allocator,
            command_forks,
            .held_back,
        ) catch return false;
        const leader = process.child.id;
        var byte: [1]u8 = undefined;
        const read = process.answers.read(&byte) catch 0;
        const term = process.end() catch return false;
        if (read != 1) return false;
        if (term != .Signal) return false;
        if (term.Signal != std.posix.SIG.KILL) return false;
        std.posix.kill(-leader, 0) catch |err| switch (err) {
            error.ProcessNotFound => continue,
            else => return false,
        };
        return false;
    }
    return true;
}
