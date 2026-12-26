//! The parameters of a native prefetch's queries, built from the
//! request: its id, its path parameters, its query's parameters
//! (`query_string.zig`) and fields of its JSON body,
//! as the scanner says `route` takes each, written in the protocol's
//! wire format. A body's fields are read by `parse.zig`'s JSON readers,
//! the shop's too: a bounded scan, no parser, no allocations. Running
//! the queries is the server's (`execute_prefetch_queries` in
//! `server.zig`).
const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const query_string = @import("query_string.zig");
const parse = @import("parse.zig");

/// Assemble binary wire-format params for a prefetch query, from
/// where the scanner says `route` takes each (see "Following
/// `route`" in annotation_scanner.zig). Returns the param count
/// and total byte length in param_buf, or null if they do not
/// fit (a path or body value can be as long as the request) or a query
/// parameter is not read here (`query_string.Read.unreadable`).
///
/// `context` is the operation's context, the one its CALL carries:
/// `ctx.now`, `ctx.visitor` and `ctx.user` are taken from it exactly.
/// `query` is the request target after its first `?`, or empty.
pub fn assemble_query_params(
    comptime Message: type,
    params: []const @import("project.zig").ParamSpec,
    msg: *const Message,
    context: *const @import("protocol.zig").OperationContext,
    path_params: *const parse.RouteParams,
    query: []const u8,
    body: []const u8,
    param_buf: *[4096]u8,
) ?struct { len: usize, count: u8 } {
    assert(msg.operation != .root);
    assert(context.now_us > 0);
    const proto = @import("protocol.zig");
    const id_zero = "0" ** 32;
    var pos: usize = 0;
    var count: u8 = 0;

    for (params) |p| {
        switch (p.source) {
            .id => {
                // CLAUDE.md: no std.fmt in hot paths.
                // stdx.write_uuid_to_buf has a comptime roundtrip
                // self-test against parse_uuid; ~100x faster than
                // std.fmt.bufPrint("{x:0>32}", ...) on ReleaseFast.
                var id_hex: [32]u8 = undefined;
                stdx.write_uuid_to_buf(&id_hex, msg.id);
                pos = param_write_text(param_buf, pos, &id_hex) orelse return null;
            },
            .zero_id => {
                pos = param_write_text(param_buf, pos, id_zero) orelse return null;
            },
            .path_param => {
                // The route table and this one are generated
                // separately; a name the pattern lacks is NULL,
                // which the sidecar then refuses.
                pos = if (path_params.get(p.field)) |value|
                    param_write_text(param_buf, pos, value) orelse return null
                else
                    param_write_null(param_buf, pos) orelse return null;
            },
            .body_field => {
                // Decoded, as the handler's `JSON.parse` decodes it: the
                // sidecar's check compares the bytes. No longer than
                // the body, which a value that fits here never is.
                var value_buffer: [4096]u8 = undefined;
                const found = parse.json_string_field(body, p.field, &value_buffer);
                const value: ?[]const u8 = switch (p.absent) {
                    .null_value => found,
                    // `String(parsed.field || fallback)`: an
                    // empty string takes the fallback too.
                    .empty => found orelse "",
                    .zeros => if (found) |text|
                        (if (text.len == 0) id_zero else text)
                    else
                        id_zero,
                    // A query parameter's only (the scanner's `Absent`).
                    .fallback, .fallback_or_empty => unreachable,
                };
                pos = if (value) |text|
                    param_write_text(param_buf, pos, text) orelse return null
                else
                    param_write_null(param_buf, pos) orelse return null;
            },
            .query_param => {
                // As long as a parameter can be: a value that does not
                // fit here does not fit `param_buf` either.
                var value_buffer: [4096]u8 = undefined;
                const value: ?[]const u8 = switch (query_string.param_read(
                    query,
                    p.field,
                    &value_buffer,
                )) {
                    .unreadable => return null,
                    .absent => switch (p.absent) {
                        .null_value => null,
                        .fallback, .fallback_or_empty => p.fallback,
                        .empty, .zeros => unreachable,
                    },
                    .value => |text| if (text.len == 0 and p.absent == .fallback_or_empty)
                        p.fallback
                    else
                        text,
                };
                pos = if (value) |text|
                    param_write_text(param_buf, pos, text) orelse return null
                else
                    param_write_null(param_buf, pos) orelse return null;
            },
            .literal_int => {
                pos = param_write_integer(param_buf, pos, p.int_val) orelse return null;
            },
            // An integer of milliseconds, as the SDK writes the number `ctx.now`
            // (serde.ts, `writeTypedParam`): the sidecar's check of
            // these parameters compares the bytes.
            .now => {
                const now_ms = @divFloor(context.now_us, std.time.us_per_ms);
                pos = param_write_integer(param_buf, pos, now_ms) orelse return null;
            },
            // The ids as the SDK gives them (32 lowercase hex, as `id`):
            // text, the bytes the sidecar's check compares. No visitor
            // is never sent here: only a request's prefetch reads one
            // (`project.cron_intervals_check` refuses a cron's), and a
            // request always has a visitor.
            .visitor => {
                assert(context.visitor != 0);
                var visitor_hex: [32]u8 = undefined;
                stdx.write_uuid_to_buf(&visitor_hex, context.visitor);
                pos = param_write_text(param_buf, pos, &visitor_hex) orelse return null;
            },
            // Nobody signed in is `ctx.user === null`: SQL NULL.
            .user => {
                if (context.user == 0) {
                    pos = param_write_null(param_buf, pos) orelse return null;
                } else {
                    var user_hex: [32]u8 = undefined;
                    stdx.write_uuid_to_buf(&user_hex, context.user);
                    pos = param_write_text(param_buf, pos, &user_hex) orelse return null;
                }
            },
            .body_json_array => {
                // Room for the header and at least "[".
                if (pos + 3 >= param_buf.len) return null;
                param_buf[pos] = @intFromEnum(proto.TypeTag.text);
                if (build_json_array_param(
                    body,
                    p.field,
                    p.subfield,
                    param_buf[pos + 3 ..],
                )) |json_val| {
                    std.mem.writeInt(
                        u16,
                        param_buf[pos + 1 ..][0..2],
                        @intCast(json_val.len),
                        .big,
                    );
                    pos += 3 + json_val.len;
                } else {
                    // Not an array of objects: NULL, as the
                    // handler's own prefetch would not pass.
                    pos = param_write_null(param_buf, pos) orelse return null;
                }
            },
            .none => continue,
        }
        count += 1;
    }

    return .{ .len = pos, .count = count };
}

/// Append a text param. Returns the new position, or null if it
/// does not fit.
fn param_write_text(param_buf: *[4096]u8, pos: usize, text: []const u8) ?usize {
    assert(pos <= param_buf.len);
    if (text.len > std.math.maxInt(u16)) return null;
    if (pos + 3 + text.len > param_buf.len) return null;
    param_buf[pos] = @intFromEnum(@import("protocol.zig").TypeTag.text);
    std.mem.writeInt(u16, param_buf[pos + 1 ..][0..2], @intCast(text.len), .big);
    stdx.copy_disjoint(.exact, u8, param_buf[pos + 3 ..][0..text.len], text);
    return pos + 3 + text.len;
}

/// Append an integer param. Returns the new position, or null if it
/// does not fit.
fn param_write_integer(param_buf: *[4096]u8, pos: usize, value: i64) ?usize {
    assert(pos <= param_buf.len);
    if (pos + 1 + 8 > param_buf.len) return null;
    param_buf[pos] = @intFromEnum(@import("protocol.zig").TypeTag.integer);
    std.mem.writeInt(i64, param_buf[pos + 1 ..][0..8], value, .little);
    return pos + 1 + 8;
}

fn param_write_null(param_buf: *[4096]u8, pos: usize) ?usize {
    assert(pos <= param_buf.len);
    if (pos + 1 > param_buf.len) return null;
    param_buf[pos] = @intFromEnum(@import("protocol.zig").TypeTag.null);
    return pos + 1;
}

/// Build a JSON array from a body field's array of objects.
/// E.g. body=`{"items":[{"pid":"a"},{"pid":"b"}]}`,
/// field="items", subfield="pid" → `["a","b"]`.
/// Returns null on malformed input.
fn build_json_array_param(
    body: []const u8,
    field: []const u8,
    subfield: []const u8,
    out_buf: []u8,
) ?[]const u8 {
    assert(field.len > 0);
    assert(subfield.len > 0);
    assert(out_buf.len > 0);
    if (body.len == 0) return null;

    // Build the needle "subfield":
    var needle_buf: [256]u8 = undefined;
    const sf_needle = std.fmt.bufPrint(&needle_buf, "\"{s}\":", .{subfield}) catch return null;

    // Find "field":[ in body.
    var scan = parse.json_value_find(body, field) orelse return null;
    if (scan >= body.len or body[scan] != '[') return null;
    scan += 1;

    // Output: ["val1","val2",...]
    var pos: usize = 0;
    if (out_buf.len == 0) return null;
    out_buf[pos] = '[';
    pos += 1;
    var first = true;

    while (scan < body.len and body[scan] != ']') {
        const sf_pos = std.mem.indexOfPos(u8, body, scan, sf_needle) orelse break;
        const val = parse.json_string_read(body, sf_pos + sf_needle.len) orelse {
            scan = sf_pos + sf_needle.len + 1;
            continue;
        };
        if (!first) {
            if (pos >= out_buf.len) return null;
            out_buf[pos] = ',';
            pos += 1;
        }
        if (pos + 2 + val.len > out_buf.len) return null;
        out_buf[pos] = '"';
        stdx.copy_disjoint(.exact, u8, out_buf[pos + 1 ..][0..val.len], val);
        out_buf[pos + 1 + val.len] = '"';
        pos += 2 + val.len;
        first = false;
        scan = sf_pos + sf_needle.len + val.len + 2;
    }

    if (pos >= out_buf.len) return null;
    out_buf[pos] = ']';
    return out_buf[0 .. pos + 1];
}

test "assemble_query_params: ctx.now is the operation's time, an integer as the SDK writes it" {
    const Message = struct {
        operation: enum { root, list },
        id: u128,
    };
    const msg: Message = .{ .operation = .list, .id = 0x0102 };
    const params = [_]@import("project.zig").ParamSpec{
        .{ .source = .now, .field = "", .int_val = 0 },
        .{ .source = .literal_int, .field = "", .int_val = 7 },
    };
    const now_ms: i64 = 1_765_000_000_123;
    var param_buf: [4096]u8 = undefined;
    const result = assemble_query_params(
        Message,
        &params,
        &msg,
        &.{
            // The microseconds past the millisecond are not in it.
            .now_us = now_ms * std.time.us_per_ms + 999,
            .visitor = 1,
            .user = 0,
            .seed = @splat(0x5e),
            .dispatch = @import("http.zig").Dispatch.none,
        },
        &.{},
        "",
        "",
        &param_buf,
    ).?;
    try std.testing.expectEqual(@as(u8, 2), result.count);
    try std.testing.expectEqual(@as(usize, 2 * (1 + 8)), result.len);
    const integer = @intFromEnum(@import("protocol.zig").TypeTag.integer);
    try std.testing.expectEqual(integer, param_buf[0]);
    try std.testing.expectEqual(now_ms, std.mem.readInt(i64, param_buf[1..9], .little));
    // The literal after it is the literal, not the time.
    try std.testing.expectEqual(integer, param_buf[9]);
    try std.testing.expectEqual(@as(i64, 7), std.mem.readInt(i64, param_buf[10..18], .little));
}

test "assemble_query_params: ctx.visitor and ctx.user are the context's ids; no user is NULL" {
    const Message = struct {
        operation: enum { root, list },
        id: u128,
    };
    const msg: Message = .{ .operation = .list, .id = 0 };
    const params = [_]@import("project.zig").ParamSpec{
        .{ .source = .visitor, .field = "", .int_val = 0 },
        .{ .source = .user, .field = "", .int_val = 0 },
    };
    const text = @intFromEnum(@import("protocol.zig").TypeTag.text);
    const null_tag = @intFromEnum(@import("protocol.zig").TypeTag.null);
    var param_buf: [4096]u8 = undefined;

    const signed_in = assemble_query_params(Message, &params, &msg, &.{
        .now_us = 1,
        .visitor = 0xab,
        .user = 0x0102030405060708090a0b0c0d0e0f10,
        .seed = @splat(0x5e),
        .dispatch = @import("http.zig").Dispatch.none,
    }, &.{}, "", "", &param_buf).?;
    try std.testing.expectEqual(@as(u8, 2), signed_in.count);
    try std.testing.expectEqual(@as(usize, 2 * (3 + 32)), signed_in.len);
    try std.testing.expectEqual(text, param_buf[0]);
    try std.testing.expectEqualStrings("0" ** 30 ++ "ab", param_buf[3..35]);
    try std.testing.expectEqual(text, param_buf[35]);
    try std.testing.expectEqualStrings("0102030405060708090a0b0c0d0e0f10", param_buf[38..70]);

    const signed_out = assemble_query_params(Message, &params, &msg, &.{
        .now_us = 1,
        .visitor = 0xab,
        .user = 0,
        .seed = @splat(0x5e),
        .dispatch = @import("http.zig").Dispatch.none,
    }, &.{}, "", "", &param_buf).?;
    try std.testing.expectEqual(@as(u8, 2), signed_out.count);
    try std.testing.expectEqual(@as(usize, 3 + 32 + 1), signed_out.len);
    try std.testing.expectEqual(null_tag, param_buf[35]);
}

fn test_query_assemble(
    params: []const @import("project.zig").ParamSpec,
    query: []const u8,
    param_buf: *[4096]u8,
) ?struct { len: usize, count: u8 } {
    const Message = struct {
        operation: enum { root, list },
        id: u128,
    };
    const msg: Message = .{ .operation = .list, .id = 0 };
    const context: @import("protocol.zig").OperationContext = .{
        .now_us = 1,
        .visitor = 1,
        .user = 0,
        .seed = @splat(0x5e),
        .dispatch = @import("http.zig").Dispatch.none,
    };
    const result = assemble_query_params(
        Message,
        params,
        &msg,
        &context,
        &.{},
        query,
        "",
        param_buf,
    ) orelse return null;
    return .{ .len = result.len, .count = result.count };
}

test "assemble_query_params: a query parameter as route passes it on, ?? and ||" {
    const params = [_]@import("project.zig").ParamSpec{
        .{ .source = .query_param, .field = "q", .int_val = 0 },
        .{
            .source = .query_param,
            .field = "q",
            .int_val = 0,
            .absent = .fallback,
            .fallback = "none",
        },
        .{
            .source = .query_param,
            .field = "q",
            .int_val = 0,
            .absent = .fallback_or_empty,
            .fallback = "empty",
        },
    };
    const text = @intFromEnum(@import("protocol.zig").TypeTag.text);
    const null_tag = @intFromEnum(@import("protocol.zig").TypeTag.null);
    var param_buf: [4096]u8 = undefined;

    // Absent: NULL, the `??` text, the `||` text.
    const absent = test_query_assemble(&params, "x=1", &param_buf).?;
    try std.testing.expectEqual(@as(u8, 3), absent.count);
    try std.testing.expectEqual(null_tag, param_buf[0]);
    try std.testing.expectEqual(text, param_buf[1]);
    try std.testing.expectEqualStrings("none", param_buf[4..8]);
    try std.testing.expectEqualStrings("empty", param_buf[11..16]);

    // Empty: "" twice, then the `||` text.
    const empty = test_query_assemble(&params, "q=", &param_buf).?;
    try std.testing.expectEqual(@as(usize, 3 + 3 + 3 + 5), empty.len);
    try std.testing.expectEqual(text, param_buf[0]);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, param_buf[1..3], .big));
    try std.testing.expectEqualStrings("empty", param_buf[9..14]);

    // Given: its decoded value three times.
    const given = test_query_assemble(&params, "q=a+b", &param_buf).?;
    try std.testing.expectEqual(@as(usize, 3 * (3 + 3)), given.len);
    try std.testing.expectEqualStrings("a b", param_buf[3..6]);
    try std.testing.expectEqualStrings("a b", param_buf[15..18]);

    // A query that is not ASCII is not read here: two trips.
    try std.testing.expect(test_query_assemble(&params, "q=\xc3\xa9", &param_buf) == null);
}

// =====================================================================
// The cross-language vectors (`packages/vectors/param_vectors.json`):
// how a value becomes a parameter, in bytes.
//
// - `values`: one row per kind of value a handler gives a statement, as
//   the protocol writes it (`protocol.write_value`): the one form every
//   SDK writes, in a write, a prefetch and a worker's query.
// - `sources`: one row per place a one-trip prefetch takes a parameter
//   from (`ParamSource`, each `Absent`), the bytes the server writes for
//   one request, and the value `route` gives the handler's prefetch for
//   it. The SDK's check of a one-trip CALL compares these bytes with its
//   own, so the value's bytes must be the server's (asserted below).
// - `lists`: a list of values is one parameter, its JSON text, read by
//   SQLite's `json_each`; for each, what SQLite makes of each element
//   (its `type` and the value as `quote()` writes it), from SQLite
//   itself.
// =====================================================================

const ParamValue = union(enum) {
    integer: i64,
    float: f64,
    text: []const u8,
    blob: []const u8,
    null,
    /// No wire type of its own: a boolean is the integer 1 or 0.
    boolean: bool,

    fn wire(value: ParamValue) @import("protocol.zig").Value {
        return switch (value) {
            .integer => |v| .{ .integer = v },
            .float => |v| .{ .float = v },
            .text => |v| .{ .text = v },
            .blob => |v| .{ .blob = v },
            .null => .{ .null = {} },
            .boolean => |v| .{ .integer = @intFromBool(v) },
        };
    }

    /// `{"integer": "<decimal>"}`, `{"float_bits": "<16 hex>"}`,
    /// `{"text": "..."}`, `{"blob": "<hex>"}`, `null`, `{"boolean": b}`.
    fn json(value: ParamValue, writer: anytype) !void {
        switch (value) {
            .integer => |v| try writer.print("{{\"integer\": \"{d}\"}}", .{v}),
            .float => |v| {
                const bits: u64 = @bitCast(v);
                try writer.print("{{\"float_bits\": \"{x:0>16}\"}}", .{bits});
            },
            .text => |v| {
                try writer.writeAll("{\"text\": ");
                try std.json.stringify(v, .{}, writer);
                try writer.writeAll("}");
            },
            .blob => |v| try writer.print("{{\"blob\": \"{s}\"}}", .{std.fmt.fmtSliceHexLower(v)}),
            .null => try writer.writeAll("null"),
            .boolean => |v| try writer.print("{{\"boolean\": {}}}", .{v}),
        }
    }
};

const param_vector_values = [_]struct { name: []const u8, value: ParamValue }{
    .{ .name = "null", .value = .null },
    .{ .name = "an integer, 8 bytes little-endian", .value = .{ .integer = 258 } },
    .{ .name = "a negative integer", .value = .{ .integer = -1 } },
    .{ .name = "the least integer", .value = .{ .integer = std.math.minInt(i64) } },
    .{ .name = "the greatest integer", .value = .{ .integer = std.math.maxInt(i64) } },
    .{ .name = "an integer past 2^53", .value = .{ .integer = 9_007_199_254_740_993 } },
    .{ .name = "a float, its 8 bytes little-endian", .value = .{ .float = 2.5 } },
    .{ .name = "a float of no fraction is still a float", .value = .{ .float = 1.0 } },
    .{ .name = "negative zero", .value = .{ .float = -0.0 } },
    .{ .name = "the greatest float", .value = .{ .float = std.math.floatMax(f64) } },
    .{ .name = "text, its length u16 BE then its bytes", .value = .{ .text = "abc" } },
    .{ .name = "empty text", .value = .{ .text = "" } },
    .{ .name = "text counted in bytes", .value = .{ .text = "\u{e9}\u{20ac}\u{1f600}" } },
    .{ .name = "an id is text: 32 lowercase hex digits", .value = .{
        .text = "0102030405060708090a0b0c0d0e0f10",
    } },
    .{ .name = "a blob", .value = .{ .blob = &.{ 0x00, 0xff, 0x09 } } },
    .{ .name = "an empty blob", .value = .{ .blob = "" } },
    .{ .name = "true is the integer 1", .value = .{ .boolean = true } },
    .{ .name = "false is the integer 0", .value = .{ .boolean = false } },
};

const ParamSpec = @import("project.zig").ParamSpec;
const param_vector_sources = [_]struct { name: []const u8, spec: ParamSpec, value: ParamValue }{
    .{
        .name = "the request's id: 32 lowercase hex digits",
        .spec = .{ .source = .id, .field = "", .int_val = 0 },
        .value = .{ .text = "0102030405060708090a0b0c0d0e0f10" },
    },
    .{
        .name = "the id of zero",
        .spec = .{ .source = .zero_id, .field = "", .int_val = 0 },
        .value = .{ .text = "0" ** 32 },
    },
    .{
        .name = "a path parameter",
        .spec = .{ .source = .path_param, .field = "slug", .int_val = 0 },
        .value = .{ .text = "blue mugs" },
    },
    .{
        .name = "a path parameter the pattern lacks: NULL",
        .spec = .{ .source = .path_param, .field = "missing", .int_val = 0 },
        .value = .null,
    },
    .{
        .name = "a body field, decoded",
        .spec = .{ .source = .body_field, .field = "name", .int_val = 0 },
        .value = .{ .text = "Mug \"Big\"" },
    },
    .{
        .name = "a body field absent: NULL",
        .spec = .{ .source = .body_field, .field = "nope", .int_val = 0 },
        .value = .null,
    },
    .{
        .name = "a body field absent, `|| \"\"`",
        .spec = .{
            .source = .body_field,
            .field = "nope",
            .int_val = 0,
            .absent = .empty,
        },
        .value = .{ .text = "" },
    },
    .{
        .name = "a body field empty, an id's `|| zeros`",
        .spec = .{
            .source = .body_field,
            .field = "empty",
            .int_val = 0,
            .absent = .zeros,
        },
        .value = .{ .text = "0" ** 32 },
    },
    .{
        .name = "a query parameter, decoded",
        .spec = .{ .source = .query_param, .field = "q", .int_val = 0 },
        .value = .{ .text = "a b" },
    },
    .{
        .name = "a query parameter absent, `?? \"none\"`",
        .spec = .{
            .source = .query_param,
            .field = "nope",
            .int_val = 0,
            .absent = .fallback,
            .fallback = "none",
        },
        .value = .{ .text = "none" },
    },
    .{
        .name = "a query parameter empty, `|| \"1\"`",
        .spec = .{
            .source = .query_param,
            .field = "page",
            .int_val = 0,
            .absent = .fallback_or_empty,
            .fallback = "1",
        },
        .value = .{ .text = "1" },
    },
    .{
        .name = "an integer literal",
        .spec = .{ .source = .literal_int, .field = "", .int_val = -7 },
        .value = .{ .integer = -7 },
    },
    .{
        .name = "ctx.now: an integer of milliseconds",
        .spec = .{ .source = .now, .field = "", .int_val = 0 },
        .value = .{ .integer = 1_765_000_000_123 },
    },
    .{
        .name = "ctx.visitor: an id",
        .spec = .{ .source = .visitor, .field = "", .int_val = 0 },
        .value = .{ .text = "000000000000000000000000000000ab" },
    },
    .{
        .name = "ctx.user: an id",
        .spec = .{ .source = .user, .field = "", .int_val = 0 },
        .value = .{ .text = "0000000000000000000000000000beef" },
    },
    .{
        .name = "a list from a body field's objects: JSON text",
        .spec = .{
            .source = .body_json_array,
            .field = "items",
            .subfield = "pid",
            .int_val = 0,
        },
        .value = .{ .text = "[\"a1\",\"b2\"]" },
    },
};

const param_vector_lists = [_]struct { name: []const u8, json: []const u8 }{
    .{
        .name = "ids, as text",
        .json = "[\"0102030405060708090a0b0c0d0e0f10\",\"00000000000000000000000000000002\"]",
    },
    .{ .name = "integers", .json = "[1,-2,9007199254740993]" },
    .{ .name = "floats, and an integer written with an exponent", .json = "[2.5,-0.0,1e3,1.0]" },
    .{ .name = "true, false and null", .json = "[true,false,null]" },
    .{ .name = "text with escapes", .json = "[\"a\\\"b\",\"\\u00e9\",\"\\ud83d\\ude00\",\"\"]" },
    .{ .name = "arrays and objects are their JSON text", .json = "[[1,2],{\"a\":1}]" },
    .{ .name = "empty", .json = "[]" },
};

/// What SQLite's `json_each` makes of each element of `json`: its type
/// and the value as `quote()` writes it, as a JSON array of pairs.
fn json_each_write(json: []const u8, writer: anytype) !void {
    const c = @import("sqlite.zig").c;
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open(":memory:", &db) != c.SQLITE_OK) return error.SqliteOpen;
    defer _ = c.sqlite3_close(db);

    var stmt: ?*c.sqlite3_stmt = null;
    const sql = "SELECT type, quote(value) FROM json_each(?1) ORDER BY key";
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SqlitePrepare;
    defer _ = c.sqlite3_finalize(stmt);

    _ = c.sqlite3_bind_text_transient(stmt, 1, json.ptr, @intCast(json.len));
    try writer.writeAll("[");
    var first = true;
    while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
        if (!first) try writer.writeAll(", ");
        first = false;
        try writer.writeAll("{\"type\": ");
        try std.json.stringify(std.mem.span(c.sqlite3_column_text(stmt, 0)), .{}, writer);
        try writer.writeAll(", \"sql\": ");
        try std.json.stringify(std.mem.span(c.sqlite3_column_text(stmt, 1)), .{}, writer);
        try writer.writeAll("}");
    }
    try writer.writeAll("]");
}

test "param vectors: the bytes of each value, source and list, as committed" {
    const protocol = @import("protocol.zig");
    var out = std.ArrayList(u8).init(std.testing.allocator);
    defer out.deinit();

    const writer = out.writer();
    try writer.writeAll("{\n  \"description\": \"How a value becomes a statement's " ++
        "parameter, in bytes (a tag, then its bytes; protocol.TypeTag). values: each kind " ++
        "of value. sources: " ++
        "what the server binds for a one-trip prefetch, by where it takes it from, for the " ++
        "request below, and the value the handler's prefetch gives for it: an SDK's " ++
        "parameters must be these bytes. lists: a list is one parameter, its JSON text, read " ++
        "by SQLite's json_each; each element's type and value as SQLite reads them. Written " ++
        "by src/framework/prefetch_params.zig.\",\n  \"values\": [");
    var bytes_buf: [4096]u8 = undefined;
    for (param_vector_values, 0..) |row, index| {
        const len = protocol.write_value(&bytes_buf, 0, row.value.wire()).?;
        const comma = if (index > 0) "," else "";
        try writer.print("{s}\n    {{\"name\": \"{s}\", \"value\": ", .{ comma, row.name });
        try row.value.json(writer);
        try writer.print(", \"hex\": \"{s}\"}}", .{std.fmt.fmtSliceHexLower(bytes_buf[0..len])});
    }

    // The one request every source is read from.
    const Message = struct { operation: enum { root, list }, id: u128 };
    const message: Message = .{ .operation = .list, .id = 0x0102030405060708090a0b0c0d0e0f10 };
    const context: protocol.OperationContext = .{
        .now_us = 1_765_000_000_123_456,
        .visitor = 0xab,
        .user = 0xbeef,
        .seed = @splat(0x5e),
        .dispatch = @import("http.zig").Dispatch.none,
    };
    var path_params: parse.RouteParams = .{};
    path_params.keys[0] = "slug";
    path_params.values[0] = "blue mugs";
    path_params.len = 1;
    const query = "q=a+b&page=";
    const body = "{\"name\":\"Mug \\\"Big\\\"\",\"empty\":\"\"," ++
        "\"items\":[{\"pid\":\"a1\"},{\"pid\":\"b2\"}]}";
    try writer.print("\n  ],\n  \"request\": {{\"id\": \"{x:0>32}\", " ++
        "\"path\": \"/products/blue%20mugs\", \"path_params\": {{\"slug\": \"blue mugs\"}}, " ++
        "\"query\": \"{s}\", \"body\": ", .{ message.id, query });
    try std.json.stringify(body, .{}, writer);
    try writer.print(", \"now_us\": \"{d}\", \"visitor\": \"{x:0>32}\", " ++
        "\"user\": \"{x:0>32}\"}},\n" ++
        "  \"sources\": [", .{ context.now_us, context.visitor, context.user });
    for (param_vector_sources, 0..) |row, index| {
        var param_buf: [4096]u8 = undefined;
        const assembled = assemble_query_params(
            Message,
            &.{row.spec},
            &message,
            &context,
            &path_params,
            query,
            body,
            &param_buf,
        ).?;
        try std.testing.expectEqual(@as(u8, 1), assembled.count);
        // The value the handler gives is the same bytes.
        const len = protocol.write_value(&bytes_buf, 0, row.value.wire()).?;
        try std.testing.expectEqualSlices(u8, bytes_buf[0..len], param_buf[0..assembled.len]);
        try writer.print("{s}\n    {{\"name\": ", .{if (index > 0) "," else ""});
        try std.json.stringify(row.name, .{}, writer);
        try writer.print(", \"source\": \"{s}\", \"field\": \"{s}\", " ++
            "\"absent\": \"{s}\", \"value\": ", .{
            @tagName(row.spec.source), row.spec.field, @tagName(row.spec.absent),
        });
        try row.value.json(writer);
        const assembled_hex = std.fmt.fmtSliceHexLower(param_buf[0..assembled.len]);
        try writer.print(", \"hex\": \"{s}\"}}", .{assembled_hex});
    }
    try writer.writeAll("\n  ],\n  \"lists\": [");
    for (param_vector_lists, 0..) |row, index| {
        const len = protocol.write_value(&bytes_buf, 0, .{ .text = row.json }).?;
        const comma = if (index > 0) "," else "";
        try writer.print("{s}\n    {{\"name\": \"{s}\", \"json\": ", .{ comma, row.name });
        try std.json.stringify(row.json, .{}, writer);
        const list_hex = std.fmt.fmtSliceHexLower(bytes_buf[0..len]);
        try writer.print(", \"hex\": \"{s}\", \"json_each\": ", .{list_hex});
        try json_each_write(row.json, writer);
        try writer.writeAll("}");
    }
    try writer.writeAll("\n  ]\n}\n");
    try @import("vectors.zig").check("packages/vectors/param_vectors.json", .text, out.items);
}
