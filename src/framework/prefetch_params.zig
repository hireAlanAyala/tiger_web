//! The parameters of a native prefetch's queries, built from the
//! request: its id, its path parameters, its query's parameters
//! (`query_string.zig`) and fields of its JSON body,
//! as the scanner says `route` takes each, written in the protocol's
//! wire format. With the small JSON readers that find body fields: a
//! bounded scan, no parser, no allocations. Running the queries is the
//! server's (`execute_prefetch_queries` in `server.zig`).
const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const query_string = @import("query_string.zig");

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
    path_params: *const @import("parse.zig").RouteParams,
    query: []const u8,
    body: []const u8,
    param_buf: *[4096]u8,
) ?struct { len: usize, count: u8 } {
    assert(msg.operation != .root);
    assert(context.now_ms > 0);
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
                const found = json_extract_string(body, p.field);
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
            // An integer, as the SDK writes the number `ctx.now`
            // (serde.ts, `writeTypedParam`): the sidecar's check of
            // these parameters compares the bytes.
            .now => {
                pos = param_write_integer(param_buf, pos, context.now_ms) orelse return null;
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

    // Build needles: "field": and "subfield":
    var needle_buf: [512]u8 = undefined;
    const fn_len = std.fmt.bufPrint(&needle_buf, "\"{s}\":", .{field}) catch return null;
    const sf_start = fn_len.len;
    const sf_needle = std.fmt.bufPrint(
        needle_buf[sf_start..],
        "\"{s}\":",
        .{subfield},
    ) catch return null;

    // Find "field":[ in body.
    var scan = (std.mem.indexOf(u8, body, fn_len) orelse return null) + fn_len.len;
    while (scan < body.len and body[scan] == ' ') scan += 1;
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
        const val = json_string_read(body, sf_pos + sf_needle.len) orelse {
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

/// The one reader of a JSON string in a request's body, for a field's
/// value and for each value of an array's: from `start`, spaces, an
/// opening quote, then the bytes up to the closing quote, a backslash
/// taking the byte after it with it. The bytes between the quotes, as
/// written (escapes not decoded); null when there is no string there or
/// it does not end within the body. Any bytes may be given: every
/// index is checked against the body's length before it is read.
fn json_string_read(body: []const u8, start: usize) ?[]const u8 {
    assert(start <= body.len);
    var vpos = start;
    while (vpos < body.len and body[vpos] == ' ') vpos += 1;
    if (vpos >= body.len or body[vpos] != '"') return null;
    vpos += 1;
    const val_start = vpos;
    while (vpos < body.len) {
        if (body[vpos] == '"') break;
        if (body[vpos] == '\\') {
            vpos += 1; // Skip escaped character.
            if (vpos >= body.len) return null; // Unterminated escape.
        }
        vpos += 1;
    }
    if (vpos >= body.len) return null; // Unterminated string.
    assert(body[vpos] == '"');
    assert(val_start <= vpos);
    return body[val_start..vpos];
}

/// Minimal JSON string field extractor. Finds "field":"value" in body.
/// No full parser — bounded scan, no allocations. The value is read by
/// `json_string_read`: a string cut short is no value.
fn json_extract_string(body: []const u8, field: []const u8) ?[]const u8 {
    assert(field.len > 0);
    // Search for "field":" pattern.
    var pos: usize = 0;
    while (pos + field.len + 4 < body.len) : (pos += 1) {
        if (body[pos] == '"' and
            pos + 1 + field.len + 2 < body.len and
            std.mem.eql(u8, body[pos + 1 ..][0..field.len], field) and
            body[pos + 1 + field.len] == '"')
        {
            // Found "field" — skip to value.
            var vpos = pos + 1 + field.len + 1; // after closing "
            // Skip : and whitespace.
            while (vpos < body.len and (body[vpos] == ':' or body[vpos] == ' ')) vpos += 1;
            return json_string_read(body, vpos);
        }
    }
    return null;
}

test "json_extract_string: any body, a string cut short too, is read within its bytes" {
    const none: ?[]const u8 = null;
    // A body that ends in a backslash inside the string stepped the
    // reader one past its end: `POST /products` with these 8 bytes
    // stopped a server whose prefetch reads the field.
    try std.testing.expectEqual(none, json_extract_string("{\"id\":\"\\", "id"));
    try std.testing.expectEqual(none, json_extract_string("{\"id\":\"ab\\", "id"));
    // A string with no closing quote is no value, where its rest was
    // once taken as one.
    try std.testing.expectEqual(none, json_extract_string("{\"id\":\"abc", "id"));
    try std.testing.expectEqual(none, json_extract_string("{\"id\":\"a\\\"", "id"));
    const whole = json_extract_string("{\"id\":\"abc\"}", "id").?;
    try std.testing.expectEqualSlices(u8, "abc", whole);
    const escaped = json_extract_string("{\"id\": \"a\\\"b\"}", "id").?;
    try std.testing.expectEqualSlices(u8, "a\\\"b", escaped);
    try std.testing.expectEqualSlices(u8, "", json_extract_string("{\"id\":\"\"}", "id").?);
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
            .now_ms = now_ms,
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
        .now_ms = 1,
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
        .now_ms = 1,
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
        .now_ms = 1,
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
