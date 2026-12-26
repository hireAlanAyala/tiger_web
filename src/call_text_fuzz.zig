//! CALL text fuzzer: a CALL written as text and encoded again is its
//! bytes, and nothing read from outside crashes the reader or encodes a
//! CALL the server would not send (`call_text.zig`).
//!
//! Three kinds of event, on `call_text.TestProject` (a project of every
//! role: the shop's operations are native, and have no CALL):
//!
//! - A random CALL the server could send, of every kind, with cells of
//!   every type (reals by their bits, so NaNs and infinities; text that
//!   is not UTF-8; bodies that are JSON and that are not), sometimes at
//!   its limits. Encoded by the server's builders, written as text (which
//!   asserts the text encodes back to the frame), then read as outside
//!   input: the same bytes.
//! - Such a frame damaged (bytes changed, cut short, grown): refused, or
//!   written as text that encodes back to it exactly.
//! - Each with its answer, two times in three: a RESULT of its request
//!   id, its data random bytes, once in a while a frame's worth; read
//!   back, the same answer.
//! - Such a text damaged (bytes changed to JSON's own characters,
//!   removed, repeated): refused, or encoded to a frame that is itself
//!   written as text and encoded back exactly.
//!
//! Follows TigerBeetle's fuzz pattern: library called by fuzz_tests.zig.

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const http = @import("framework/http.zig");
const handler_random = @import("framework/handler_random.zig");
const call_text = @import("call_text.zig");
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;

const log = std.log.scoped(.fuzz);

const Project = call_text.TestProject;
const Text = call_text.CallTextType(Project);
const Call = Text.Call;

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    const events_max = args.events_max orelse 10_000;
    var prng = PRNG.from_seed(args.seed);
    var arena_instance = std.heap.ArenaAllocator.init(allocator);
    defer arena_instance.deinit();

    const frame = try allocator.create([protocol.frame_max]u8);
    defer allocator.destroy(frame);

    const again = try allocator.create([protocol.frame_max]u8);
    defer allocator.destroy(again);

    var stats = Stats{};
    for (0..events_max) |_| {
        _ = arena_instance.reset(.retain_capacity);
        const arena = arena_instance.allocator();
        const call = try call_random(arena, &prng);
        var diagnostic: call_text.Diagnostic = .{};
        Text.call_check(arena, &call, &diagnostic) catch |err| {
            std.debug.panic("call_text_fuzz: a CALL made within the limits refused ({}): {s}", .{
                err,
                diagnostic.message,
            });
        };
        const len = try Text.call_encode(arena, frame, &call);
        switch (prng.chances(.{ .valid = 4, .frame_damaged = 3, .text_damaged = 3 })) {
            .valid => {
                const answer = try answer_random(arena, &prng, frame[0..len]);
                const text = try Text.export_text(arena, frame[0..len], answer, &diagnostic);
                const imported = try Text.import_frame(arena, text, again, &diagnostic);
                assert(std.mem.eql(u8, frame[0..len], again[0..imported.len]));
                assert((answer == null) == (imported.answer == null));
                if (answer) |given| {
                    assert(given.handlers == imported.answer.?.handlers);
                    assert(std.mem.eql(u8, given.result, imported.answer.?.result));
                    stats.answered += 1;
                }
                stats.valid += 1;
                stats.kinds[@intFromEnum(call.kind)] += 1;
            },
            .frame_damaged => {
                const damaged_len = frame_damage(&prng, frame, len);
                if (Text.export_text(arena, frame[0..damaged_len], null, &diagnostic)) |_| {
                    stats.frame_accepted += 1;
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Refused => stats.frame_refused += 1,
                }
            },
            .text_damaged => {
                const answer = try answer_random(arena, &prng, frame[0..len]);
                const text = try Text.export_text(arena, frame[0..len], answer, &diagnostic);
                const damaged = try text_damage(arena, &prng, text);
                if (Text.import_frame(arena, damaged, again, &diagnostic)) |imported| {
                    // What the text says is a CALL the server could send,
                    // with an answer of it: written as text itself, and
                    // encoded back exactly.
                    const again_frame = again[0..imported.len];
                    const answer_again = imported.answer;
                    _ = Text.export_text(arena, again_frame, answer_again, &diagnostic) catch |err|
                        switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.Refused => std.debug.panic("call_text_fuzz: a frame the " ++
                                "text encoded refused: {s}", .{diagnostic.message}),
                        };
                    stats.text_accepted += 1;
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Refused => stats.text_refused += 1,
                }
            },
        }
    }

    log.info(
        \\CALL text fuzz done:
        \\  events={} valid={} (route_prefetch={} handle_render={} submitted_prefetch={})
        \\  valid with an answer={}
        \\  frames damaged: accepted={} refused={}
        \\  texts damaged: accepted={} refused={}
    , .{
        events_max,
        stats.valid,
        stats.kinds[@intFromEnum(call_text.Kind.route_prefetch)],
        stats.kinds[@intFromEnum(call_text.Kind.handle_render)],
        stats.kinds[@intFromEnum(call_text.Kind.submitted_prefetch)],
        stats.answered,
        stats.frame_accepted,
        stats.frame_refused,
        stats.text_accepted,
        stats.text_refused,
    });
    if (events_max >= 1_000) {
        assert(stats.valid > 0);
        for (stats.kinds) |count| assert(count > 0);
        assert(stats.answered > 0);
        assert(stats.frame_refused > 0);
        assert(stats.text_refused > 0);
        assert(stats.text_accepted > 0);
    }
}

const Stats = struct {
    valid: u64 = 0,
    kinds: [kinds_count]u64 = @splat(0),
    frame_accepted: u64 = 0,
    frame_refused: u64 = 0,
    text_accepted: u64 = 0,
    text_refused: u64 = 0,
    answered: u64 = 0,
};

const kinds_count = @typeInfo(call_text.Kind).@"enum".fields.len;

comptime {
    // The summary names each kind.
    assert(kinds_count == 3);
}

/// An answer of the CALL `frame`, or none: a RESULT of its request id,
/// of a flag a sidecar sends or of any byte (a record keeps an answer
/// the server refused as it came), with data of random bytes, now and
/// then the most a frame holds; and the handlers' fingerprint, or 0.
fn answer_random(arena: std.mem.Allocator, prng: *PRNG, frame: []const u8) !?call_text.Answer {
    if (prng.chance(PRNG.ratio(1, 3))) return null;
    const data_max = protocol.frame_max - protocol.result_prefix_size;
    const data_len: usize = switch (prng.chances(.{ .small = 8, .none = 1, .most = 1 })) {
        .small => prng.range_inclusive(usize, 1, 64),
        .none => 0,
        .most => data_max,
    };
    const result = try arena.alloc(u8, protocol.result_prefix_size + data_len);
    const request_id = std.mem.readInt(u64, frame[1..9], .big);
    const flag: u8 = if (prng.chance(PRNG.ratio(9, 10)))
        @intFromEnum(prng.enum_uniform(protocol.ResultFlag))
    else
        prng.int(u8);
    const len = protocol.build_result(result, request_id, .success, "").?;
    assert(len == protocol.result_prefix_size);
    result[protocol.result_prefix_size - 1] = flag;
    prng.fill(result[protocol.result_prefix_size..]);
    return .{
        .handlers = if (prng.boolean()) 0 else prng.range_inclusive(u128, 1, std.math.maxInt(u128)),
        .result = result,
    };
}

/// A CALL the server could send: within every limit `call_check` holds.
fn call_random(arena: std.mem.Allocator, prng: *PRNG) !Call {
    const kind = prng.enum_uniform(call_text.Kind);
    var seed: handler_random.Seed = undefined;
    prng.fill(&seed);
    if (std.mem.allEqual(u8, &seed, 0)) seed[0] = 1;
    const visitor = prng.range_inclusive(u128, 1, std.math.maxInt(u128));
    var call = Call{
        .kind = kind,
        .request_id = if (prng.boolean()) prng.int(u64) else 1,
        .context = .{
            .now_ms = switch (prng.chances(.{ .now = 6, .first = 1, .last = 1, .any = 2 })) {
                .now => @intCast(prng.range_inclusive(u64, 1_700_000_000_000, 1_900_000_000_000)),
                .first => 1,
                .last => 1 << 53,
                .any => @intCast(prng.range_inclusive(u64, 1, 1 << 53)),
            },
            .visitor = visitor,
            .user = if (prng.boolean()) 0 else prng.range_inclusive(u128, 1, std.math.maxInt(u128)),
            .seed = seed,
            .dispatch = dispatch_random(prng),
        },
        .operation = null,
        .id = 0,
        .route = null,
        .body = "",
        .rows = &.{},
    };
    switch (kind) {
        .route_prefetch => {
            call.route = .{
                .method = method_random(prng),
                .path = try path_random(arena, prng),
                .params = null,
            };
            call.body = try body_random(arena, prng, Project.request_body_max);
        },
        .handle_render => {
            const pick = prng.chances(.{
                .get_thing = 1,
                .list_things = 2,
                .add_thing = 1,
                .sweep = 1,
                .thing_made = 1,
            });
            const operation: Project.Operation = switch (pick) {
                .get_thing => .get_thing,
                .list_things => .list_things,
                .add_thing => .add_thing,
                .sweep => .sweep,
                .thing_made => .thing_made,
            };
            call.operation = operation;
            call.id = if (prng.boolean()) 0 else prng.int(u128);
            const keys = Project.prefetch_keys[@intFromEnum(operation)];
            // A cron's run, and a submitted operation's second trip
            // (always for one with no address, sometimes for the
            // request a worker also names): no request, no browser.
            const browserless = operation == .sweep or operation == .thing_made or
                (Project.submitted(operation) and prng.boolean());
            if (browserless) {
                call.context.visitor = 0;
                call.context.user = 0;
                call.context.dispatch = http.Dispatch.none;
                call.body = try body_random(arena, prng, Project.body_max);
            } else if (prng.boolean()) {
                const params = try arena.alloc([]const protocol.Value, keys.len);
                var size: usize = 1;
                for (params) |*values| {
                    const list = try arena.alloc(protocol.Value, prng.int_inclusive(usize, 4));
                    size += 1;
                    for (list) |*value| {
                        value.* = try value_random(arena, prng, 64);
                        size += value_size(value.*);
                    }
                    values.* = list;
                }
                assert(size <= 1024);
                call.route = .{
                    .method = method_random(prng),
                    .path = try path_random(arena, prng),
                    .params = params,
                };
                call.body = try body_random(arena, prng, Project.request_body_max);
            } else {
                call.body = try body_random(arena, prng, Project.body_max);
            }
            call.rows = try rows_random(arena, prng, keys);
        },
        .submitted_prefetch => {
            // The operation a worker named, or its failure operation.
            call.operation = if (prng.boolean()) .thing_made else .add_thing;
            assert(Project.submitted(call.operation.?));
            call.id = prng.int(u128);
            call.context.visitor = 0;
            call.context.user = 0;
            call.context.dispatch = http.Dispatch.none;
            call.body = try body_random(arena, prng, Project.body_max);
        },
    }
    return call;
}

/// A request's order of dispatch: none half the time, else a page and
/// an order, now and then at their ends.
fn dispatch_random(prng: *PRNG) http.Dispatch {
    if (prng.boolean()) return http.Dispatch.none;
    return .{
        .page = if (prng.boolean()) 1 else prng.range_inclusive(u128, 1, std.math.maxInt(u128)),
        .order = if (prng.boolean()) std.math.maxInt(u32) else prng.range_inclusive(u32, 1, 9),
    };
}

fn method_random(prng: *PRNG) http.Method {
    return prng.enum_uniform(http.Method);
}

fn path_random(arena: std.mem.Allocator, prng: *PRNG) ![]const u8 {
    const len = switch (prng.chances(.{ .short = 20, .long = 1 })) {
        .short => prng.int_inclusive(usize, 40),
        .long => http.max_header_size - 1,
    };
    const path = try arena.alloc(u8, 1 + len);
    path[0] = '/';
    try bytes_fill(prng, path[1..]);
    return path;
}

/// JSON written compact (held in the text as JSON), or any bytes.
fn body_random(arena: std.mem.Allocator, prng: *PRNG, max: usize) ![]const u8 {
    switch (prng.chances(.{ .empty = 1, .json = 4, .bytes = 3, .full = 1 })) {
        .empty => return "",
        .json => {
            const json = try std.fmt.allocPrint(arena, "{{\"n\":{d},\"name\":\"{s}\"," ++
                "\"list\":[true,null,{d}.5,\"\\u00e9\"]}}", .{
                @as(i32, @bitCast(prng.int(u32))),
                @as([]const u8, if (prng.boolean()) "x" else "y z"),
                prng.int(u16),
            });
            if (json.len > max) return "";
            return json;
        },
        .bytes => {
            const body = try arena.alloc(u8, prng.int_inclusive(usize, @min(max, 64)));
            try bytes_fill(prng, body);
            return body;
        },
        .full => {
            const body = try arena.alloc(u8, max);
            try bytes_fill(prng, body);
            return body;
        },
    }
}

/// ASCII, JSON's own characters, UTF-8 of two to four bytes, control
/// characters, and bytes that are not UTF-8.
fn bytes_fill(prng: *PRNG, bytes: []u8) !void {
    const mode = prng.chances(.{ .ascii = 4, .utf8 = 2, .any = 1 });
    var pos: usize = 0;
    while (pos < bytes.len) {
        switch (mode) {
            .ascii => {
                const alphabet = "abc XYZ 019 \"\\/{}[]:,\n\t\x01";
                bytes[pos] = alphabet[prng.index(alphabet)];
                pos += 1;
            },
            .utf8 => {
                const runes = [_][]const u8{ "a", "\u{e9}", "\u{20ac}", "\u{1f600}", "\"", "\x00" };
                const rune = runes[prng.index(&runes)];
                if (pos + rune.len > bytes.len) {
                    bytes[pos] = 'a';
                    pos += 1;
                    continue;
                }
                stdx.copy_disjoint(.exact, u8, bytes[pos..][0..rune.len], rune);
                pos += rune.len;
            },
            .any => {
                bytes[pos] = prng.int(u8);
                pos += 1;
            },
        }
    }
}

fn value_random(arena: std.mem.Allocator, prng: *PRNG, bytes_max: usize) !protocol.Value {
    return switch (prng.enum_uniform(protocol.TypeTag)) {
        .integer => .{ .integer = switch (prng.chances(.{ .small = 3, .edge = 1, .any = 2 })) {
            .small => @as(i64, prng.int_inclusive(u8, 200)) - 100,
            .edge => if (prng.boolean()) std.math.minInt(i64) else std.math.maxInt(i64),
            .any => @bitCast(prng.int(u64)),
        } },
        .float => .{ .float = switch (prng.chances(.{ .plain = 3, .special = 1, .bits = 2 })) {
            .plain => @as(f64, @floatFromInt(@as(i32, prng.int_inclusive(u16, 2000)) - 1000)) / 8,
            .special => switch (prng.int_inclusive(u8, 4)) {
                0 => std.math.inf(f64),
                1 => -std.math.inf(f64),
                2 => -0.0,
                3 => std.math.floatTrueMin(f64),
                else => std.math.floatMax(f64),
            },
            .bits => @bitCast(prng.int(u64)),
        } },
        .text => .{ .text = try bytes_random(arena, prng, bytes_max) },
        .blob => .{ .blob = try bytes_random(arena, prng, bytes_max) },
        .null => .null,
    };
}

fn bytes_random(arena: std.mem.Allocator, prng: *PRNG, bytes_max: usize) ![]const u8 {
    const bytes = try arena.alloc(u8, prng.int_inclusive(usize, bytes_max));
    try bytes_fill(prng, bytes);
    return bytes;
}

fn value_size(value: protocol.Value) usize {
    return 1 + switch (value) {
        .integer, .float => 8,
        .text, .blob => |bytes| 2 + bytes.len,
        .null => 0,
    };
}

/// A row set per key, each within the room a CALL has, sometimes a cell
/// at its limit.
fn rows_random(
    arena: std.mem.Allocator,
    prng: *PRNG,
    keys: []const []const u8,
) ![]const Text.RowSet {
    const row_sets = try arena.alloc(Text.RowSet, keys.len);
    // A third of the room: what the fixed part of the args leaves is
    // more than this at any body limit of the project.
    var room: usize = Text.HandleRender.rows_max / 3;
    for (row_sets, keys) |*row_set, key| {
        const column_count = if (prng.chance(PRNG.ratio(1, 8)))
            protocol.columns_max
        else
            prng.int_inclusive(usize, 6);
        const columns = try arena.alloc([]const u8, column_count);
        for (columns) |*column| {
            column.* = try bytes_random(arena, prng, if (prng.chance(PRNG.ratio(1, 16)))
                protocol.column_name_max
            else
                12);
        }
        var rows = std.ArrayList([]const protocol.Value).init(arena);
        const rows_wanted = if (column_count == 0) 0 else prng.int_inclusive(usize, 20);
        rows: for (0..rows_wanted) |_| {
            const row = try arena.alloc(protocol.Value, column_count);
            var size: usize = 0;
            for (row) |*value| {
                const bytes_max: usize = if (prng.chance(PRNG.ratio(1, 50)))
                    protocol.cell_value_max
                else
                    24;
                value.* = try value_random(arena, prng, bytes_max);
                size += value_size(value.*);
            }
            if (size > room) break :rows;
            room -= size;
            try rows.append(row);
        }
        row_set.* = .{ .key = key, .columns = columns, .rows = rows.items };
    }
    return row_sets;
}

/// Bytes changed, the frame cut short, or grown. Its new length.
fn frame_damage(prng: *PRNG, frame: *[protocol.frame_max]u8, len: usize) usize {
    assert(len > 0);
    switch (prng.chances(.{ .flip = 4, .cut = 2, .grow = 1 })) {
        .flip => {
            for (0..prng.range_inclusive(usize, 1, 4)) |_| {
                frame[prng.int_inclusive(usize, len - 1)] = prng.int(u8);
            }
            return len;
        },
        .cut => return prng.int_inclusive(usize, len - 1),
        .grow => {
            const grown = @min(protocol.frame_max, len + prng.range_inclusive(usize, 1, 8));
            for (frame[len..grown]) |*byte| byte.* = prng.int(u8);
            return grown;
        },
    }
}

/// A byte changed to one of JSON's own characters or a digit, a span
/// removed, or a span repeated.
fn text_damage(arena: std.mem.Allocator, prng: *PRNG, text: []const u8) ![]const u8 {
    assert(text.len > 0);
    var damaged = std.ArrayList(u8).init(arena);
    try damaged.appendSlice(text);
    for (0..prng.range_inclusive(usize, 1, 3)) |_| {
        const items = damaged.items;
        if (items.len == 0) break;
        const at = prng.int_inclusive(usize, items.len - 1);
        switch (prng.chances(.{ .change = 4, .remove = 2, .repeat = 1 })) {
            .change => {
                const alphabet = "{}[]:,\"\\ 0123456789-.eE+nultrfa";
                items[at] = alphabet[prng.index(alphabet)];
            },
            .remove => {
                const end = @min(items.len, at + prng.range_inclusive(usize, 1, 8));
                try damaged.replaceRange(at, end - at, "");
            },
            .repeat => {
                const end = @min(items.len, at + prng.range_inclusive(usize, 1, 16));
                const span = try arena.dupe(u8, items[at..end]);
                try damaged.insertSlice(end, span);
            },
        }
    }
    return damaged.items;
}
