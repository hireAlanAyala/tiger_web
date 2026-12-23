//! A `// query` parameter of a request, read as the sidecar's `route`
//! is given it, so that a one-trip prefetch's parameter is the one the
//! handler's `route` would have put in its data
//! (`prefetch_params.assemble_query_params`).
//!
//! The sidecar decodes the request target's bytes as text (TextDecoder:
//! bytes that are not UTF-8 become U+FFFD), then `URLSearchParams` reads
//! what follows the first `?` (`runRoute`, packages/ts/src/route_request.ts):
//! one leading `?` dropped; split on `&`, empty parts skipped; a name up
//! to the first `=` and the value after it, or the whole part and an
//! empty value; in each, `+` a space, then `%` and two hex digits the
//! byte they name and any other `%` itself; the bytes then read as UTF-8,
//! each sequence that is not one U+FFFD (the WHATWG decoder's rule, the
//! longest valid start of a sequence replaced as one). `get` gives the
//! first part of the name.
//!
//! The server reads only targets whose bytes are ASCII, as HTTP's
//! grammar has a request target be (RFC 9112, 3.2): the text decoding
//! then changes nothing, and Node's `URLSearchParams` is not asked
//! about a raw non-ASCII character beside a `%` escape (Node 22 keeps
//! only the low byte of each UTF-16 unit of it). Any other target is
//! `unreadable` and the request takes two trips, which is always right.
//! A value that does not fit the buffer is `unreadable` too. Checked
//! against the sidecar's own answers, byte for byte
//! (`packages/vectors/query_param_vectors.json`, written by
//! packages/ts/test/query_param_vectors_test.ts). No allocation; one
//! pass over the query per name.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const constants = @import("constants.zig");

pub const Read = union(enum) {
    /// No part has the name.
    absent,
    /// The value, in the buffer given.
    value: []const u8,
    /// What the sidecar is given is not told here: the query is not
    /// ASCII, or the value is longer than the buffer.
    unreadable,
};

/// The value of the first part of `query` (the request target after its
/// first `?`) named `name`, as `route` is given it.
pub fn param_read(query: []const u8, name: []const u8, buffer: []u8) Read {
    assert(name.len > 0);
    for (name) |char| assert(std.ascii.isAlphanumeric(char) or char == '_');
    for (query) |byte| if (byte >= 0x80) return .unreadable;
    const text = if (query.len > 0 and query[0] == '?') query[1..] else query;
    var parts = std.mem.splitScalar(u8, text, '&');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, part, '=');
        const part_name = part[0 .. equals orelse part.len];
        const part_value = if (equals) |at| part[at + 1 ..] else "";
        if (!name_matches(part_name, name)) continue;
        const length = value_decode(part_value, buffer) orelse return .unreadable;
        return .{ .value = buffer[0..length] };
    }
    return .absent;
}

/// Whether a part's name, decoded, is `name`. `name` is ASCII, and the
/// UTF-8 step reads ASCII bytes as themselves and nothing else as one,
/// so the bytes after `+` and `%` are compared.
fn name_matches(encoded: []const u8, name: []const u8) bool {
    var bytes = PercentBytes{ .encoded = encoded };
    var index: usize = 0;
    while (bytes.next()) |byte| : (index += 1) {
        if (index == name.len) return false;
        if (byte != name[index]) return false;
    }
    return index == name.len;
}

/// The bytes of `encoded` with `+` a space and `%XX` the byte it names.
const PercentBytes = struct {
    encoded: []const u8,
    pos: usize = 0,

    fn next(bytes: *PercentBytes) ?u8 {
        const encoded = bytes.encoded;
        if (bytes.pos == encoded.len) return null;
        const byte = encoded[bytes.pos];
        if (byte == '%' and bytes.pos + 2 < encoded.len and
            std.ascii.isHex(encoded[bytes.pos + 1]) and std.ascii.isHex(encoded[bytes.pos + 2]))
        {
            bytes.pos += 3;
            return std.fmt.parseInt(u8, encoded[bytes.pos - 2 ..][0..2], 16) catch unreachable;
        }
        bytes.pos += 1;
        return if (byte == '+') ' ' else byte;
    }
};

const replacement = "\u{FFFD}";

/// The value decoded into `buffer`: its bytes (`PercentBytes`) read as
/// UTF-8 by the WHATWG decoder, a valid sequence written as it is and
/// each invalid one as U+FFFD. Null when it does not fit.
fn value_decode(encoded: []const u8, buffer: []u8) ?usize {
    var bytes = PercentBytes{ .encoded = encoded };
    var out = Output{ .buffer = buffer };
    // A sequence begun: its bytes so far, how many it needs, and the
    // range its next byte must be in.
    var pending: [4]u8 = undefined;
    var seen: u8 = 0;
    var needed: u8 = 0;
    var lower: u8 = 0x80;
    var upper: u8 = 0xBF;
    var held: ?u8 = null;
    while (true) {
        const byte = held orelse bytes.next() orelse break;
        held = null;
        if (needed == 0) {
            switch (byte) {
                0x00...0x7F => out.byte(byte) orelse return null,
                0xC2...0xDF => needed = 1,
                0xE0...0xEF => {
                    if (byte == 0xE0) lower = 0xA0;
                    if (byte == 0xED) upper = 0x9F;
                    needed = 2;
                },
                0xF0...0xF4 => {
                    if (byte == 0xF0) lower = 0x90;
                    if (byte == 0xF4) upper = 0x8F;
                    needed = 3;
                },
                else => out.bytes(replacement) orelse return null,
            }
            if (needed > 0) {
                pending[0] = byte;
                seen = 1;
            }
            continue;
        }
        if (byte < lower or byte > upper) {
            // The sequence ends here, short: U+FFFD, and the byte is read
            // again as the start of what follows.
            needed = 0;
            lower = 0x80;
            upper = 0xBF;
            out.bytes(replacement) orelse return null;
            held = byte;
            continue;
        }
        lower = 0x80;
        upper = 0xBF;
        pending[seen] = byte;
        seen += 1;
        if (seen == needed + 1) {
            out.bytes(pending[0..seen]) orelse return null;
            needed = 0;
        }
    }
    if (needed > 0) out.bytes(replacement) orelse return null;
    if (constants.verify) assert(std.unicode.utf8ValidateSlice(buffer[0..out.len]));
    return out.len;
}

const Output = struct {
    buffer: []u8,
    len: usize = 0,

    fn byte(out: *Output, value: u8) ?void {
        if (out.len == out.buffer.len) return null;
        out.buffer[out.len] = value;
        out.len += 1;
    }

    fn bytes(out: *Output, value: []const u8) ?void {
        if (out.len + value.len > out.buffer.len) return null;
        stdx.copy_disjoint(.exact, u8, out.buffer[out.len..][0..value.len], value);
        out.len += value.len;
    }
};

test "param_read: the sidecar's answer for every vector" {
    const allocator = std.testing.allocator;
    const text = try std.fs.cwd().readFileAlloc(
        allocator,
        "packages/vectors/query_param_vectors.json",
        4 * 1024 * 1024,
    );
    defer allocator.free(text);

    const Vector = struct { query: []const u8, name: []const u8, ascii: bool, value: ?[]const u8 };
    const parsed = try std.json.parseFromSlice(
        struct { _comment: []const u8, vectors: []const Vector },
        allocator,
        text,
        .{},
    );
    defer parsed.deinit();

    assert(parsed.value.vectors.len > 1000);

    var unreadable: u32 = 0;
    for (parsed.value.vectors) |vector| {
        var query_buffer: [256]u8 = undefined;
        const query = try std.fmt.hexToBytes(&query_buffer, vector.query);
        var buffer: [1024]u8 = undefined;
        const read = param_read(query, vector.name, &buffer);
        errdefer std.debug.print("query {s} name {s}: {any}\n", .{
            vector.query,
            vector.name,
            read,
        });
        if (!vector.ascii) {
            try std.testing.expect(read == .unreadable);
            unreadable += 1;
            continue;
        }
        if (vector.value) |value_hex| {
            var value_buffer: [1024]u8 = undefined;
            const value = try std.fmt.hexToBytes(&value_buffer, value_hex);
            try std.testing.expect(read == .value);
            try std.testing.expectEqualSlices(u8, value, read.value);
        } else {
            try std.testing.expect(read == .absent);
        }
    }
    // Both sides of the line are among the vectors.
    try std.testing.expect(unreadable > 0);
    try std.testing.expect(unreadable < parsed.value.vectors.len);
}

test "param_read: a value longer than the buffer cannot be read" {
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqualSlices(u8, "abcd", param_read("q=abcd", "q", &buffer).value);
    try std.testing.expect(param_read("q=abcde", "q", &buffer) == .unreadable);
    // U+FFFD is three bytes for one: a short value can outgrow it.
    try std.testing.expect(param_read("q=%ff%ff", "q", &buffer) == .unreadable);
    try std.testing.expect(param_read("x=abcdefgh", "q", &buffer) == .absent);
}
