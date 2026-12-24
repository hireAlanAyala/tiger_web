//! Whether bytes are one JSON text (RFC 8259): its syntax, and nothing
//! of what it means. Allocation-free and bounded: one pass, a fixed
//! stack of the open containers' kinds, one bit each.
//!
//! What it is for: the bytes a worker's run names an operation with
//! (`WorkerResult.named.data`), and the body a handle dispatches a
//! worker with (`worker.name(id, body)`), are pasted as they are into
//! the body of the worker's failure operation (`failure_body_build` in
//! `pending_dispatch.zig`). Bytes that are not JSON would make that
//! body one no handler can parse, and the failure operation would fail
//! every time it is sent: a dispatch held for good. So the server
//! refuses them where they enter it, as a protocol violation
//! (`Workers.named_take`, `parse_dispatches_section_into_slot`): the
//! SDK writes both with `JSON.stringify`, so no correct sidecar is
//! refused.
//!
//! What it accepts: one value, with white space around it; strings of
//! valid UTF-8 with no control character, and escapes from the RFC's
//! list (`\u` with any four hex digits: a lone surrogate's escape is
//! syntax, and `JSON.stringify` writes one); numbers by the RFC's
//! grammar. Containers nest at most `depth_max` deep, more than any
//! input of `depth_max` bytes can: no input the server checks
//! (`worker_result_max`, `worker_args_max`) is refused for its depth.
//! `json_check_fuzz.zig` holds it against the standard library's
//! parser.

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");

/// The deepest nesting taken: one level per two bytes at the least
/// (`[]`), so at this many bytes of input no nesting is refused.
pub const depth_max = 4096;

comptime {
    assert(depth_max % 8 == 0);
    // The inputs checked are never deeper than this can hold.
    assert(protocol.worker_result_max <= depth_max);
    assert(protocol.worker_args_max <= depth_max);
}

const State = enum {
    /// A value: the whole text's, an array's element, or an object's
    /// member's after its colon.
    value,
    /// After `[`: a value, or `]`.
    value_or_array_end,
    /// After `{`: a key, or `}`.
    key_or_object_end,
    /// After a `,` in an object.
    key,
    /// A value has ended.
    after_value,
};

pub fn valid(bytes: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(bytes)) return false;
    // A bit per open container: 1 an object, 0 an array.
    var kinds: [depth_max / 8]u8 = undefined;
    var depth: u32 = 0;
    var pos: usize = whitespace_skip(bytes, 0);
    var state: State = .value;
    // Every pass consumes a byte, but the one that passes from
    // `key_or_object_end` to `key` and the last.
    for (0..2 * bytes.len + 2) |_| {
        assert(pos <= bytes.len);
        switch (state) {
            .value, .value_or_array_end => {
                if (pos == bytes.len) return false;
                if (state == .value_or_array_end and bytes[pos] == ']') {
                    assert(depth > 0);
                    assert(!kind_is_object(&kinds, depth));
                    depth -= 1;
                    pos += 1;
                    state = .after_value;
                } else switch (bytes[pos]) {
                    '{', '[' => {
                        if (depth == depth_max) return false;
                        kind_set(&kinds, depth, bytes[pos] == '{');
                        depth += 1;
                        state = if (bytes[pos] == '{') .key_or_object_end else .value_or_array_end;
                        pos += 1;
                    },
                    '"' => {
                        pos = string_end(bytes, pos) orelse return false;
                        state = .after_value;
                    },
                    '-', '0'...'9' => {
                        pos = number_end(bytes, pos) orelse return false;
                        state = .after_value;
                    },
                    't' => {
                        pos = literal_end(bytes, pos, "true") orelse return false;
                        state = .after_value;
                    },
                    'f' => {
                        pos = literal_end(bytes, pos, "false") orelse return false;
                        state = .after_value;
                    },
                    'n' => {
                        pos = literal_end(bytes, pos, "null") orelse return false;
                        state = .after_value;
                    },
                    else => return false,
                }
            },
            .key_or_object_end => {
                if (pos < bytes.len and bytes[pos] == '}') {
                    assert(depth > 0);
                    assert(kind_is_object(&kinds, depth));
                    depth -= 1;
                    pos += 1;
                    state = .after_value;
                } else {
                    state = .key;
                }
            },
            .key => {
                if (pos == bytes.len or bytes[pos] != '"') return false;
                pos = string_end(bytes, pos) orelse return false;
                pos = whitespace_skip(bytes, pos);
                if (pos == bytes.len or bytes[pos] != ':') return false;
                pos += 1;
                state = .value;
            },
            .after_value => {
                if (depth == 0) return pos == bytes.len;
                if (pos == bytes.len) return false;
                const object = kind_is_object(&kinds, depth);
                switch (bytes[pos]) {
                    ',' => state = if (object) .key else .value,
                    '}', ']' => {
                        if (object != (bytes[pos] == '}')) return false;
                        depth -= 1;
                    },
                    else => return false,
                }
                pos += 1;
            },
        }
        pos = whitespace_skip(bytes, pos);
    }
    unreachable;
}

fn kind_set(kinds: *[depth_max / 8]u8, depth: u32, object: bool) void {
    assert(depth < depth_max);
    const mask = @as(u8, 1) << @intCast(depth % 8);
    if (object) kinds[depth / 8] |= mask else kinds[depth / 8] &= ~mask;
}

/// The kind of the innermost open container: `depth` are open.
fn kind_is_object(kinds: *const [depth_max / 8]u8, depth: u32) bool {
    assert(depth > 0);
    assert(depth <= depth_max);
    const level = depth - 1;
    return kinds[level / 8] & (@as(u8, 1) << @intCast(level % 8)) != 0;
}

fn whitespace_skip(bytes: []const u8, start: usize) usize {
    var pos = start;
    while (pos < bytes.len) : (pos += 1) {
        switch (bytes[pos]) {
            ' ', '\t', '\n', '\r' => {},
            else => break,
        }
    }
    return pos;
}

/// The position after the string that begins at `start`, or null.
/// UTF-8 was checked for the whole input.
fn string_end(bytes: []const u8, start: usize) ?usize {
    assert(bytes[start] == '"');
    var pos = start + 1;
    while (pos < bytes.len) {
        switch (bytes[pos]) {
            '"' => return pos + 1,
            0...0x1f => return null,
            '\\' => {
                if (pos + 1 == bytes.len) return null;
                switch (bytes[pos + 1]) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => pos += 2,
                    'u' => {
                        if (pos + 6 > bytes.len) return null;
                        for (bytes[pos + 2 .. pos + 6]) |digit| {
                            if (!std.ascii.isHex(digit)) return null;
                        }
                        pos += 6;
                    },
                    else => return null,
                }
            },
            else => pos += 1,
        }
    }
    return null;
}

/// The position after the number that begins at `start`, or null:
/// `-? (0 | [1-9][0-9]*) (. [0-9]+)? ([eE] [+-]? [0-9]+)?`.
fn number_end(bytes: []const u8, start: usize) ?usize {
    var pos = start;
    if (bytes[pos] == '-') pos += 1;
    if (pos == bytes.len) return null;
    if (bytes[pos] == '0') {
        pos += 1;
    } else if (bytes[pos] >= '1' and bytes[pos] <= '9') {
        pos = digits_end(bytes, pos);
    } else return null;
    if (pos < bytes.len and bytes[pos] == '.') {
        const fraction = digits_end(bytes, pos + 1);
        if (fraction == pos + 1) return null;
        pos = fraction;
    }
    if (pos < bytes.len and (bytes[pos] == 'e' or bytes[pos] == 'E')) {
        pos += 1;
        if (pos < bytes.len and (bytes[pos] == '+' or bytes[pos] == '-')) pos += 1;
        const exponent = digits_end(bytes, pos);
        if (exponent == pos) return null;
        pos = exponent;
    }
    return pos;
}

fn digits_end(bytes: []const u8, start: usize) usize {
    var pos = start;
    while (pos < bytes.len and std.ascii.isDigit(bytes[pos])) pos += 1;
    return pos;
}

fn literal_end(bytes: []const u8, start: usize, literal: []const u8) ?usize {
    if (!std.mem.startsWith(u8, bytes[start..], literal)) return null;
    return start + literal.len;
}

test "json_check: what JSON.stringify writes is taken" {
    const taken = [_][]const u8{
        "{}",
        "[]",
        "0",
        "-0.5e+10",
        "\"\"",
        "null",
        "true",
        " false ",
        "{\"charge_id\":\"ch_1\"}",
        "{\"a\":[1,2,{\"b\":null}],\"c\":\"\\u00e9\\n\\\"\"}",
        "[\"\\ud800\"]", // A lone surrogate, as JSON.stringify escapes it.
        "\"é\"",
        "{ \"a\" : [ 1 , 2 ] }\n",
        "[[[[[[[[[[]]]]]]]]]]",
    };
    for (taken) |text| try std.testing.expect(valid(text));
}

test "json_check: what is not JSON is refused" {
    const refused = [_][]const u8{
        "",
        " ",
        "{",
        "}",
        "[1,]",
        "{\"a\":1,}",
        "{\"a\"}",
        "{a:1}",
        "01",
        "1.",
        ".5",
        "1e",
        "+1",
        "-",
        "tru",
        "nul",
        "\"a",
        "\"\\x\"",
        "\"\\u12g4\"",
        "\"\x01\"",
        "\"\xff\"",
        "[1] [2]",
        "{} x",
        "[}",
        "{]",
        "'a'",
        "NaN",
    };
    for (refused) |text| try std.testing.expect(!valid(text));
}

test "json_check: nesting to the most taken, one past it refused" {
    var buf: [2 * depth_max + 2]u8 = undefined;
    @memset(buf[0..depth_max], '[');
    @memset(buf[depth_max .. 2 * depth_max], ']');
    try std.testing.expect(valid(buf[0 .. 2 * depth_max]));
    buf[0] = '[';
    @memset(buf[0 .. depth_max + 1], '[');
    @memset(buf[depth_max + 1 .. 2 * depth_max + 2], ']');
    try std.testing.expect(!valid(buf[0 .. 2 * depth_max + 2]));
}
