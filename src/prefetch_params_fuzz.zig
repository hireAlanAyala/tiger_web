//! Fuzzer of the parameters a native prefetch's queries are given
//! (`framework/prefetch_params.zig`): the one code that reads a request's
//! body, query string and path parameters before any handler runs, with
//! its own small JSON readers. Any bytes may reach it: a body is
//! whatever a client sent, at most the project's limit.
//!
//! Each event: a list of parameter specs of every source, and a body,
//! a query string and path parameters made of JSON's pieces around the
//! specs' field names (quotes, backslashes, colons, brackets, spaces,
//! the names themselves, any byte), cut anywhere.
//!
//! What must hold:
//!   - nothing panics, whatever the bytes;
//!   - a result is within the parameter buffer, its count the specs'
//!     that are not `.none`, and its bytes one well-formed parameter
//!     after another (a tag; text and its length within the buffer);
//!   - a body whose field is written here, its value any text JSON
//!     escapes, is read back exactly, decoded: after other fields whose
//!     names begin with the field's name or are its beginning, and a
//!     value equal to the name (`{"idx":"x","id":"y"}` is `y` for `id`).
//!
//! It needs no project: the specs are its own.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const prefetch_params = @import("framework/prefetch_params.zig");
const project = @import("framework/project.zig");
const protocol = @import("framework/protocol.zig");
const parse = @import("framework/parse.zig");
const http = @import("framework/http.zig");

const log = std.log.scoped(.fuzz);

const Message = struct {
    operation: enum { root, list },
    id: u128,
};

/// Names, some the beginning of others: a reader that matches a name
/// without its closing quote reads the wrong field.
const fields = [_][]const u8{
    "id", "idx", "name", "names", "email", "items", "product", "product_id", "q",
};

/// The most bytes of body an event writes: past the parameter buffer,
/// so that a value that does not fit is refused, not written.
const body_max = 6_000;

const Stats = struct {
    events: u64 = 0,
    assembled: u64 = 0,
    refused: u64 = 0,
    texts: u64 = 0,
    nulls: u64 = 0,
    exact: u64 = 0,
    exact_escaped: u64 = 0,
    exact_after_prefixed: u64 = 0,
    cut_in_escape: u64 = 0,
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    _ = allocator;
    const events_max = args.events_max orelse 100_000;
    var prng = PRNG.from_seed(args.seed);
    var stats: Stats = .{};
    while (stats.events < events_max) : (stats.events += 1) {
        if (prng.chance(PRNG.ratio(1, 8))) {
            event_exact(&prng, &stats);
        } else {
            event_any(&prng, &stats);
        }
    }
    log.info("prefetch params fuzz: events={d} assembled={d} refused={d} texts={d} " ++
        "nulls={d} exact={d} exact_escaped={d} exact_after_prefixed={d} cut_in_escape={d}", .{
        stats.events,        stats.assembled,            stats.refused,
        stats.texts,         stats.nulls,                stats.exact,
        stats.exact_escaped, stats.exact_after_prefixed, stats.cut_in_escape,
    });
    if (events_max >= 10_000) {
        assert(stats.assembled > 0);
        assert(stats.refused > 0);
        assert(stats.texts > 0);
        assert(stats.nulls > 0);
        assert(stats.exact > 0);
        assert(stats.exact_escaped > 0);
        assert(stats.exact_after_prefixed > 0);
        assert(stats.cut_in_escape > 0);
    }
}

fn context_make(prng: *PRNG) protocol.OperationContext {
    return .{
        .now_us = @intCast(prng.range_inclusive(u64, 1, std.math.maxInt(i64))),
        .visitor = prng.int(u128) | 1,
        .user = if (prng.boolean()) 0 else prng.int(u128) | 1,
        .seed = @splat(0x5e),
        .dispatch = http.Dispatch.none,
    };
}

/// Bytes made of JSON's pieces and the fields' names, cut anywhere.
fn bytes_make(prng: *PRNG, out: []u8) []u8 {
    const pieces = [_][]const u8{
        "\"",   "\\",   ":",     " ",      "{",   "}",    "[",    "]",  ",", "\\\"",
        "\"\"", "\\\\", "\":\"", "\": \"", "abc", "\x00", "\xff", "\n",
    };
    const len_max = switch (prng.int_inclusive(u8, 9)) {
        0 => 0,
        1...6 => prng.range_inclusive(usize, 1, 64),
        7, 8 => prng.range_inclusive(usize, 1, 600),
        9 => prng.range_inclusive(usize, 1, out.len),
        else => unreachable,
    };
    var len: usize = 0;
    while (len < len_max) {
        const piece: []const u8 = switch (prng.int_inclusive(u8, 9)) {
            0...3 => pieces[prng.index(&pieces)],
            4...6 => fields[prng.index(&fields)],
            7 => "\"" ++ "id" ++ "\":\"",
            8 => &[_]u8{prng.int(u8)},
            9 => "a" ** 40,
            else => unreachable,
        };
        const n = @min(piece.len, len_max - len);
        stdx.copy_disjoint(.inexact, u8, out[len..], piece[0..n]);
        len += n;
    }
    return out[0..len];
}

fn specs_make(prng: *PRNG, out: []project.ParamSpec) []project.ParamSpec {
    const count = prng.range_inclusive(usize, 1, out.len);
    for (out[0..count]) |*spec| {
        const field = fields[prng.index(&fields)];
        spec.* = switch (prng.int_inclusive(u8, 10)) {
            0 => .{ .source = .none, .field = "", .int_val = 0 },
            1 => .{ .source = .id, .field = "", .int_val = 0 },
            2 => .{ .source = .zero_id, .field = "", .int_val = 0 },
            3 => .{ .source = .path_param, .field = field, .int_val = 0 },
            4, 5 => .{
                .source = .body_field,
                .field = field,
                .int_val = 0,
                .absent = switch (prng.int_inclusive(u8, 2)) {
                    0 => .null_value,
                    1 => .empty,
                    2 => .zeros,
                    else => unreachable,
                },
            },
            6 => .{
                .source = .query_param,
                .field = field,
                .int_val = 0,
                .absent = switch (prng.int_inclusive(u8, 2)) {
                    0 => .null_value,
                    1 => .fallback,
                    2 => .fallback_or_empty,
                    else => unreachable,
                },
                .fallback = "fallback",
            },
            7 => .{ .source = .literal_int, .field = "", .int_val = @bitCast(prng.int(u64)) },
            8 => .{
                .source = .body_json_array,
                .field = field,
                .subfield = fields[prng.index(&fields)],
                .int_val = 0,
            },
            9 => .{ .source = .now, .field = "", .int_val = 0 },
            10 => if (prng.boolean())
                .{ .source = .visitor, .field = "", .int_val = 0 }
            else
                .{ .source = .user, .field = "", .int_val = 0 },
            else => unreachable,
        };
    }
    return out[0..count];
}

fn event_any(prng: *PRNG, stats: *Stats) void {
    var specs_buf: [8]project.ParamSpec = undefined;
    const specs = specs_make(prng, &specs_buf);
    var body_buf: [body_max]u8 = undefined;
    const body = bytes_make(prng, &body_buf);
    var query_buf: [600]u8 = undefined;
    const query = bytes_make(prng, &query_buf);
    var value_buf: [600]u8 = undefined;
    var path_params: parse.RouteParams = .{};
    if (prng.boolean()) {
        path_params.keys[0] = fields[prng.index(&fields)];
        path_params.values[0] = bytes_make(prng, &value_buf);
        path_params.len = 1;
    }
    if (body.len > 0 and body[body.len - 1] == '\\') stats.cut_in_escape += 1;
    const msg: Message = .{ .operation = .list, .id = prng.int(u128) };
    const context = context_make(prng);
    var param_buf: [4096]u8 = undefined;
    const result = prefetch_params.assemble_query_params(
        Message,
        specs,
        &msg,
        &context,
        &path_params,
        query,
        body,
        &param_buf,
    ) orelse {
        stats.refused += 1;
        return;
    };
    stats.assembled += 1;
    var expected: u8 = 0;
    for (specs) |spec| {
        if (spec.source != .none) expected += 1;
    }
    assert(result.count == expected);
    assert(result.len <= param_buf.len);
    params_walk(param_buf[0..result.len], result.count, stats);
}

/// The parameters, one after another: each a tag the row format has,
/// and for text its length and bytes within the buffer; nothing left
/// after the last.
fn params_walk(bytes: []const u8, count: u8, stats: *Stats) void {
    var pos: usize = 0;
    for (0..count) |_| {
        assert(pos < bytes.len);
        const tag: protocol.TypeTag = @enumFromInt(bytes[pos]);
        pos += 1;
        switch (tag) {
            .text => {
                assert(pos + 2 <= bytes.len);
                const len = std.mem.readInt(u16, bytes[pos..][0..2], .big);
                pos += 2;
                assert(pos + len <= bytes.len);
                pos += len;
                stats.texts += 1;
            },
            .integer => {
                assert(pos + 8 <= bytes.len);
                pos += 8;
            },
            .null => stats.nulls += 1,
            else => unreachable,
        }
    }
    assert(pos == bytes.len);
}

/// A body with the field, its value any text, written as JSON escapes
/// it (the standard library's encoder): read back exactly, decoded,
/// wherever the field stands. Before it, maybe, decoys a reader that
/// is not exact takes for it: a field whose name begins with the
/// field's name, or is its beginning, a value equal to its name, and
/// the name followed by a colon inside one string.
fn event_exact(prng: *PRNG, stats: *Stats) void {
    const field = fields[prng.index(&fields)];
    var value_buf: [200]u8 = undefined;
    const value = text_make(prng, &value_buf);
    const escaped = for (value) |byte| {
        if (byte == '"' or byte == '\\' or byte < 0x20) break true;
    } else false;

    var body_buf: [2048]u8 = undefined;
    var body_stream = std.io.fixedBufferStream(&body_buf);
    const writer = body_stream.writer();
    writer.writeByte('{') catch unreachable;
    const prefixed = prng.boolean();
    if (prefixed) {
        // A longer name, the field's its beginning; a shorter, its
        // beginning; each with a value the field must not be read as.
        writer.print("\"{s}x\":\"decoy\",", .{field}) catch unreachable;
        if (field.len > 1) {
            writer.print("\"{s}\":\"decoy\",", .{field[0 .. field.len - 1]}) catch unreachable;
        }
        writer.print("\"other\":\"{s}\",", .{field}) catch unreachable;
        // The name, then a colon within the same string: only the
        // closing quote after the name tells these from the key (a
        // reader that skips it reads the second as the value `:`).
        writer.print("\"other\":\"{s}:\",", .{field}) catch unreachable;
        writer.print("\"{s} :\":\"decoy\",", .{field}) catch unreachable;
    }
    writer.print("\"{s}\":{s}", .{ field, if (prng.boolean()) " " else "" }) catch unreachable;
    std.json.encodeJsonString(value, .{}, writer) catch unreachable;
    writer.writeByte('}') catch unreachable;
    const body = body_stream.getWritten();

    const specs = [_]project.ParamSpec{.{ .source = .body_field, .field = field, .int_val = 0 }};
    const msg: Message = .{ .operation = .list, .id = 1 };
    const context = context_make(prng);
    const path_params: parse.RouteParams = .{};
    var param_buf: [4096]u8 = undefined;
    const result = prefetch_params.assemble_query_params(
        Message,
        &specs,
        &msg,
        &context,
        &path_params,
        "",
        body,
        &param_buf,
    ).?;
    assert(result.count == 1);
    assert(param_buf[0] == @intFromEnum(protocol.TypeTag.text));
    assert(std.mem.readInt(u16, param_buf[1..3], .big) == value.len);
    assert(std.mem.eql(u8, param_buf[3..result.len], value));
    stats.exact += 1;
    if (escaped) stats.exact_escaped += 1;
    if (prefixed) stats.exact_after_prefixed += 1;
}

/// Text of whole UTF-8 characters, some of which JSON escapes: quotes,
/// backslashes, control bytes, beside letters and the bytes of JSON's
/// structure. At most `out.len` bytes.
fn text_make(prng: *PRNG, out: []u8) []u8 {
    const len_max = prng.range_inclusive(usize, 0, out.len);
    var len: usize = 0;
    while (true) {
        const piece: []const u8 = switch (prng.int_inclusive(u8, 7)) {
            0 => &[_]u8{prng.range_inclusive(u8, 'a', 'z')},
            1 => &[_]u8{"{}[]:,@.-_ "[prng.int_inclusive(usize, 10)]},
            2 => "\"",
            3 => "\\",
            4 => &[_]u8{prng.range_inclusive(u8, 0x00, 0x1f)},
            5 => "\u{e9}",
            6 => "\u{1f600}",
            7 => "/",
            else => unreachable,
        };
        if (len + piece.len > len_max) break;
        stdx.copy_disjoint(.exact, u8, out[len..][0..piece.len], piece);
        len += piece.len;
    }
    assert(std.unicode.utf8ValidateSlice(out[0..len]));
    return out[0..len];
}
