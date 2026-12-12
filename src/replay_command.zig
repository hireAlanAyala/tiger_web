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
//! handler read that it was not given.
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
        const reason = refusal(record, project) orelse continue;
        try out.print("refused: {x:0>32} CALL {d}: {s}\n", .{
            reference,
            record.header.call_number,
            reason,
        });
        refused = true;
    }
    if (refused) return .refused;

    var handlers_process = HandlersProcess.start(allocator, handlers) catch |err| {
        try out.print("error: the handlers' process could not be started ({}): {s}\n", .{
            err,
            handlers,
        });
        return .refused;
    };
    defer handlers_process.stop(out);

    if (!try ready_check(out, &handlers_process, &records[0].header)) return .refused;

    var exit: Exit = .same;
    for (records) |*record| {
        const outcome = try call_replay(arena, out, &handlers_process, record, project.names);
        if (@intFromEnum(outcome) > @intFromEnum(exit)) exit = outcome;
        if (outcome == .refused) break;
    }
    return exit;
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
    var header: SlotHeader = undefined;
    for (failure_record.find_all(source, slot_count, reference, found_buffer)) |found| {
        const read = failure_record.slot_header_read(source, slot_count, found.index, &header);
        // Written over since it was found: the server is running.
        if (read != .valid or header.sequence != found.sequence) continue;
        if (call_number) |number| if (header.call_number != number) continue;
        const frames = try arena.create([failure_record.frames_size]u8);
        const bytes = command.frames_checked(source, slot_count, found.index, &header, frames);
        try records.append(.{
            .header = header,
            .call = if (bytes) |checked| checked[0..header.call_len] else "",
            .answer = if (bytes) |checked| checked[header.call_len..] else "",
        });
    }
    return records.items;
}

/// Why a record cannot be replayed, or null when it can.
fn refusal(record: *const Replayed, project: Project) ?[]const u8 {
    const header = &record.header;
    if (header.slot_kind == @intFromEnum(failure_record.SlotKind.worker_run)) {
        return "a worker's run is never replayed: it reaches outside the server. " ++
            "Its record says why it did not return";
    }
    if (header.protocol_version != protocol.protocol_version) {
        return "recorded in another protocol version: replay it with a server of the " ++
            "version that recorded it";
    }
    if (header.registry_checksum != project.names.registry_checksum) {
        return "recorded with another registry of operations: its operation numbers name " ++
            "other operations in this build";
    }
    if (project.native(header.operation)) {
        return "its handler is native Zig: the server calls it with no CALL, so there is " ++
            "nothing to replay";
    }
    if (header.call_len == 0) {
        if (header.call_number == 0) return "no CALL was sent for it: nothing to replay";
        return "its inputs were not kept: the server ran without --failures-inputs " ++
            "(tiger-web dev keeps them)";
    }
    if (record.call.len == 0) {
        return "its frames do not match their checksum: damaged, or written over by a " ++
            "running server";
    }
    const function = command.call_function(record.call);
    if (!std.mem.eql(u8, function, "handle_render") and
        !std.mem.eql(u8, function, "route_prefetch") and
        !std.mem.eql(u8, function, "worker_completion"))
    {
        return "its CALL is not one a sidecar answers";
    }
    return null;
}

/// The handlers' process: started with two pipes, the CALLs in on its
/// standard input, the answers out on a descriptor of their own.
const HandlersProcess = struct {
    allocator: std.mem.Allocator,
    child: std.process.Child,
    answers: std.fs.File,
    /// One frame read at a time: the answer in hand.
    frame: *[protocol.frame_max]u8,

    fn start(allocator: std.mem.Allocator, handlers: []const u8) !HandlersProcess {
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

        var child = std.process.Child.init(&.{ "sh", "-c", handlers }, allocator);
        child.env_map = &environment;
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = .Inherit;
        child.stderr_behavior = .Inherit;
        try child.spawn();
        return .{
            .allocator = allocator,
            .child = child,
            .answers = .{ .handle = fds[0] },
            .frame = frame,
        };
    }

    /// Its input closed, it ends; its exit is said when it is not 0.
    fn stop(process: *HandlersProcess, out: anytype) void {
        process.allocator.destroy(process.frame);
        if (process.child.stdin) |stdin| {
            stdin.close();
            process.child.stdin = null;
        }
        process.answers.close();
        const term = process.child.wait() catch |err| {
            out.print("error: the handlers' process could not be waited for: {}\n", .{
                err,
            }) catch {};
            return;
        };
        switch (term) {
            .Exited => |code| if (code != 0) {
                out.print("the handlers' process exited with code {d}\n", .{code}) catch {};
            },
            else => out.print("the handlers' process ended: {}\n", .{term}) catch {},
        }
    }

    fn call_send(process: *HandlersProcess, call: []const u8) !void {
        assert(call.len <= protocol.frame_max);
        var length: [4]u8 = undefined;
        std.mem.writeInt(u32, &length, @intCast(call.len), .little);
        const stdin = process.child.stdin.?;
        try stdin.writeAll(&length);
        try stdin.writeAll(call);
    }

    /// The next frame, or null when the process ended before it.
    fn frame_receive(process: *HandlersProcess) !?[]const u8 {
        var length: [4]u8 = undefined;
        process.answers.reader().readNoEof(&length) catch |err| switch (err) {
            error.EndOfStream => return null,
            else => |e| return e,
        };
        const len = std.mem.readInt(u32, &length, .little);
        if (len > protocol.frame_max) return error.FrameTooLong;
        process.answers.reader().readNoEof(process.frame[0..len]) catch |err| switch (err) {
            error.EndOfStream => return null,
            else => |e| return e,
        };
        return process.frame[0..len];
    }
};

/// The handlers' READY: the protocol version their SDK speaks and the
/// registry they were loaded with, which must be the record's.
fn ready_check(
    out: anytype,
    process: *HandlersProcess,
    header: *const SlotHeader,
) !bool {
    const frame = try process.frame_receive() orelse {
        try out.writeAll("error: the handlers' process ended before it was ready: " ++
            "its output is above\n");
        return false;
    };
    const ready = protocol.parse_ready_frame(frame) orelse {
        try out.print("error: the handlers' process began with {d} bytes that are not " ++
            "a READY\n", .{frame.len});
        return false;
    };
    if (ready.version != protocol.protocol_version) {
        try out.print("error: the handlers speak protocol version {d}, and this server " ++
            "{d}: build the project again\n", .{ ready.version, protocol.protocol_version });
        return false;
    }
    if (ready.registry_checksum != header.registry_checksum) {
        try out.print("error: the handlers were loaded with registry {x:0>8}, and the " ++
            "record is of {x:0>8}: build the project again (tiger-web build, or dev)\n", .{
            ready.registry_checksum,
            header.registry_checksum,
        });
        return false;
    }
    return true;
}

/// Replay one record: say what it is, give its CALL to the handlers,
/// and compare what they answer with what was recorded.
fn call_replay(
    arena: std.mem.Allocator,
    out: anytype,
    process: *HandlersProcess,
    record: *const Replayed,
    names: command.Names,
) !Exit {
    const header = &record.header;
    try record_describe(out, header, names, record.call);
    try out.writeAll("--- the handlers' output ---\n");
    process.call_send(record.call) catch |err| {
        try out.print("error: the CALL could not be sent ({}): the handlers' process " ++
            "ended\n", .{err});
        return .refused;
    };
    const now = try process.frame_receive() orelse {
        try out.writeAll("--- the handlers' process ended without answering ---\n");
        return .refused;
    };
    try out.writeAll("--- end of the handlers' output ---\n");
    const function = command.call_function(record.call);
    const now_decoded = try command.answer_decode(arena, function, now);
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
    const recorded_decoded = try command.answer_decode(arena, function, record.answer);
    const parts = try command.answers_compare(out, &recorded_decoded, &now_decoded);
    if (parts == 0) {
        const at = std.mem.indexOfDiff(u8, record.answer, now).?;
        try out.print("  the bytes differ at byte {d}, in no part decoded above\n", .{at});
    }
    try out.writeAll("Either the handlers have changed since this was recorded, or one of " ++
        "them depends on\nsomething it was not given: state kept at the top of a module, " ++
        "the environment,\na file it reads. Replay runs the handlers as they are now.\n");
    return .different;
}

/// What is replayed: the reference and CALL, when it was recorded and
/// what became of it, then the CALL decoded.
fn record_describe(
    out: anytype,
    header: *const SlotHeader,
    names: command.Names,
    call: []const u8,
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
    try out.writeAll("operation         ");
    try command.operation_write(out, names, header);
    try out.writeAll("\n");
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
    try testing.expectEqual(@as(?[]const u8, null), refusal(&record, test_project));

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
        const reason = refusal(&record, test_project) orelse return error.TestUnexpectedResult;
        if (std.mem.indexOf(u8, reason, case.says) == null) {
            std.debug.print("refusal: {s}\nexpected: {s}\n", .{ reason, case.says });
            return error.TestUnexpectedResult;
        }
    }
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
