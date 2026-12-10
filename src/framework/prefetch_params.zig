//! The parameters of a native prefetch's queries, built from the
//! request: its id, its path parameters and fields of its JSON body,
//! as the scanner says `route` takes each, written in the protocol's
//! wire format. With the small JSON readers that find body fields: a
//! bounded scan, no parser, no allocations. Running the queries is the
//! server's (`execute_prefetch_queries` in `server.zig`).
const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");

/// Assemble binary wire-format params for a prefetch query, from
/// where the scanner says `route` takes each (see "Following
/// `route`" in annotation_scanner.zig). Returns the param count
/// and total byte length in param_buf, or null if they do not
/// fit: a path or body value can be as long as the request.
pub fn assemble_query_params(
    comptime Message: type,
    params: []const @import("project.zig").ParamSpec,
    msg: *const Message,
    path_params: *const @import("parse.zig").RouteParams,
    body: []const u8,
    param_buf: *[4096]u8,
) ?struct { len: usize, count: u8 } {
    assert(msg.operation != .root);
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
                };
                pos = if (value) |text|
                    param_write_text(param_buf, pos, text) orelse return null
                else
                    param_write_null(param_buf, pos) orelse return null;
            },
            .literal_int => {
                if (pos + 9 > param_buf.len) return null;
                param_buf[pos] = @intFromEnum(proto.TypeTag.integer);
                std.mem.writeInt(i64, param_buf[pos + 1 ..][0..8], p.int_val, .little);
                pos += 9;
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
        const val = extract_json_string_value(body, sf_pos + sf_needle.len) orelse {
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

/// Extract a quoted string value starting at a position in JSON.
/// Skips whitespace, expects opening ", returns content up to closing ".
fn extract_json_string_value(body: []const u8, start: usize) ?[]const u8 {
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
    return body[val_start..vpos];
}

/// Minimal JSON string field extractor. Finds "field":"value" in body.
/// No full parser — bounded scan, no allocations.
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
            if (vpos >= body.len or body[vpos] != '"') return null;
            vpos += 1; // skip opening "
            const val_start = vpos;
            while (vpos < body.len and body[vpos] != '"') : (vpos += 1) {
                if (body[vpos] == '\\') vpos += 1;
            }
            return body[val_start..vpos];
        }
    }
    return null;
}
