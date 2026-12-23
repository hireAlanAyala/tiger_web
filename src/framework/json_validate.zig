//! Whether bytes are one JSON document of a shape the browser's engine
//! reads: the check of a `js` or `signals` item of a render's list
//! (`protocol.ItemKind`), made by the server before any write of the
//! answer is applied (`sidecar_answer.zig`), so a write is never
//! committed for an answer the browser cannot read.
//!
//! One pass, no allocation, no recursion: the open containers are a
//! fixed stack of `depth_max`. Each step consumes at least one byte, so
//! the work is bounded by the input's length.
//!
//! Strict JSON (RFC 8259), as `std.json`'s scanner reads it: the same
//! whitespace (space, TAB, LF, CR), literals, numbers and escapes; UTF-8
//! checked inside strings, no other byte at or past 0x80 outside them,
//! no control byte (below 0x20) inside a string, and an escaped high
//! surrogate followed at once by an escaped low one, a low one never
//! alone. Where this check is stricter than the scanner, and why:
//!
//! - Nesting deeper than `depth_max` is refused (`Reason.depth`); the
//!   scanner has no limit but memory. The engine's loops are bounded by
//!   the same number.
//! - A shape (`Shape.signals`, `Shape.js`) refuses documents the
//!   scanner reads (`Reason.shape`): see `Shape`. `Shape.any` refuses
//!   nothing the scanner reads within the depth.
//!
//! The fuzzer (`json_validate_fuzz.zig`) checks that `Shape.any` agrees
//! with `std.json.validate` on every input it does not refuse for depth.
const std = @import("std");
const assert = std.debug.assert;

/// The deepest a document may nest: the containers open at once, the
/// outermost counted, so `{}` is 1 and `{"a":[1]}` is 2.
///
/// What it bounds: this check's stack, and the engine's walk of a `js`
/// item's values when it hands them to the code.
/// Why 16: a `signals` item is 1 deep and a `js` item's values start at
/// 2; 14 levels of a value's own are more than any page's data needs,
/// and few enough to hold in a 16-bit stack.
/// What an excess gets: the SDK refuses the item at the render that
/// returned it (`items.ts`), failing the request; the server refuses
/// the answer whole as a violation, nothing of it applied.
/// Who checks: the SDK at the render, the server here.
pub const depth_max = 16;

comptime {
    assert(depth_max <= 16); // `Stack.objects` is a u16.
    assert(depth_max >= 2); // A `js` item's values are 2 deep.
}

/// What a document must be beyond valid JSON.
pub const Shape = enum {
    /// Any JSON value.
    any,
    /// An object of names to `true`, `false`, a number or a string: no
    /// `null`, no object or array. Any name, a repeated one too (the
    /// engine applies them in order, the last wins).
    signals,
    /// An object of exactly two members, `"code"` a string and
    /// `"values"` an object (any JSON inside, within the depth), each
    /// once, in either order. A member's name is compared as written:
    /// `"code"` spelled with an escape is a name of its own, refused.
    /// Stricter than JSON's equality of names, and cheaper; every SDK
    /// writes the two names plainly.
    js,
};

/// Why a document is refused.
pub const Reason = enum {
    /// Not JSON.
    syntax,
    /// Nested deeper than `depth_max`.
    depth,
    /// JSON, not of the shape asked for.
    shape,
};

/// A document refused: why, and the offset of the byte where it was
/// known (the input's length when it ended too soon).
pub const Refusal = struct {
    reason: Reason,
    offset: u32,
};

/// Null when `input` is one JSON document of `shape`, nested at most
/// `depth_max` deep, with only whitespace around it; otherwise why not.
pub fn validate(input: []const u8, shape: Shape) ?Refusal {
    assert(input.len <= std.math.maxInt(u32));
    var scan: Scan = .{ .input = input, .shape = shape };
    const refusal = scan.run();
    if (refusal) |refused| assert(refused.offset <= input.len);
    if (refusal == null) assert(scan.stack.depth == 0);
    return refusal;
}

/// The kind of a value, as it begins.
const ValueKind = enum { object, array, string, number, literal_true, literal_false, null };

/// A member of the outermost object, by its name: what a `js` item's
/// two may be.
const Member = enum { code, values, other };

const Scan = struct {
    input: []const u8,
    shape: Shape,
    pos: u32 = 0,
    stack: Stack = .{},
    /// For a shape: the name of the member of the outermost object
    /// whose value is next.
    member: Member = .other,
    code_seen: bool = false,
    values_seen: bool = false,

    /// What the scan expects next.
    const Expect = enum {
        value,
        /// After `[`: a value or `]`.
        value_or_close,
        /// After `{`: a name or `}`.
        name_or_close,
        /// After `,` in an object.
        name,
        colon,
        /// After a value inside a container: `,` or its close.
        comma_or_close,
        /// After the document's value: whitespace to the end.
        end,
    };

    fn run(scan: *Scan) ?Refusal {
        var expect: Expect = .value;
        // Each pass consumes at least one byte, or ends the scan.
        var passes: u32 = 0;
        while (passes <= scan.input.len) : (passes += 1) {
            const pos_before = scan.pos;
            scan.whitespace_skip();
            if (scan.pos == scan.input.len) {
                if (expect == .end) return null;
                return scan.refuse(.syntax);
            }
            const byte = scan.input[scan.pos];
            switch (expect) {
                .end => return scan.refuse(.syntax),
                .value => expect = scan.value() catch |err| return scan.refuse_error(err),
                .value_or_close => if (byte == ']') {
                    expect = scan.close();
                } else {
                    expect = scan.value() catch |err| return scan.refuse_error(err);
                },
                .name_or_close => if (byte == '}') {
                    expect = scan.close_object() catch |err| return scan.refuse_error(err);
                } else {
                    expect = scan.name() catch |err| return scan.refuse_error(err);
                },
                .name => expect = scan.name() catch |err| return scan.refuse_error(err),
                .colon => {
                    if (byte != ':') return scan.refuse(.syntax);
                    scan.pos += 1;
                    expect = .value;
                },
                .comma_or_close => expect = scan.comma_or_close() catch |err|
                    return scan.refuse_error(err),
            }
            assert(scan.pos > pos_before);
        }
        unreachable;
    }

    fn refuse(scan: *const Scan, reason: Reason) Refusal {
        return .{ .reason = reason, .offset = scan.pos };
    }

    fn refuse_error(scan: *const Scan, err: error{ syntax, depth, shape }) Refusal {
        return scan.refuse(switch (err) {
            error.syntax => .syntax,
            error.depth => .depth,
            error.shape => .shape,
        });
    }

    fn whitespace_skip(scan: *Scan) void {
        while (scan.pos < scan.input.len) : (scan.pos += 1) {
            switch (scan.input[scan.pos]) {
                ' ', '\t', '\n', '\r' => {},
                else => return,
            }
        }
    }

    /// The value at `pos`: a scalar read whole, or a container opened.
    /// Returns what follows it.
    fn value(scan: *Scan) error{ syntax, depth, shape }!Expect {
        assert(scan.pos < scan.input.len);
        const kind: ValueKind = switch (scan.input[scan.pos]) {
            '{' => .object,
            '[' => .array,
            '"' => .string,
            '-', '0'...'9' => .number,
            't' => .literal_true,
            'f' => .literal_false,
            'n' => .null,
            else => return error.syntax,
        };
        if (!scan.shape_allows(kind)) return error.shape;
        switch (kind) {
            .object, .array => {
                if (scan.stack.depth == depth_max) return error.depth;
                scan.stack.push(kind == .object);
                scan.pos += 1;
                return if (kind == .object) .name_or_close else .value_or_close;
            },
            .string => scan.pos = string_end(scan.input, scan.pos) orelse return error.syntax,
            .number => scan.pos = number_end(scan.input, scan.pos) orelse return error.syntax,
            .literal_true => try scan.literal("true"),
            .literal_false => try scan.literal("false"),
            .null => try scan.literal("null"),
        }
        return scan.after_value();
    }

    /// Whether the shape allows a value of `kind` where the scan is.
    fn shape_allows(scan: *Scan, kind: ValueKind) bool {
        if (scan.shape == .any) return true;
        // The document itself: an object for both shapes.
        if (scan.stack.depth == 0) return kind == .object;
        // Inside a member's value: what `js`'s values hold is any JSON;
        // `signals` never opens a container past the first.
        if (scan.stack.depth > 1) {
            assert(scan.shape == .js);
            return true;
        }
        assert(scan.stack.objects & 1 == 1); // The outermost is an object.
        return switch (scan.shape) {
            .any => unreachable,
            .signals => switch (kind) {
                .string, .number, .literal_true, .literal_false => true,
                .object, .array, .null => false,
            },
            .js => switch (scan.member) {
                .code => kind == .string,
                .values => kind == .object,
                .other => unreachable, // Refused at its name.
            },
        };
    }

    fn literal(scan: *Scan, comptime word: []const u8) error{syntax}!void {
        if (scan.input.len - scan.pos < word.len) return error.syntax;
        if (!std.mem.eql(u8, scan.input[scan.pos..][0..word.len], word)) return error.syntax;
        scan.pos += word.len;
    }

    fn after_value(scan: *const Scan) Expect {
        return if (scan.stack.depth == 0) .end else .comma_or_close;
    }

    /// A member's name and nothing after it: `pos` is at its quote.
    fn name(scan: *Scan) error{ syntax, depth, shape }!Expect {
        assert(scan.stack.depth > 0);
        assert(scan.stack.top_is_object());
        if (scan.input[scan.pos] != '"') return error.syntax;
        const start = scan.pos;
        const end = string_end(scan.input, scan.pos) orelse return error.syntax;
        if (scan.shape == .js and scan.stack.depth == 1) {
            const written = scan.input[start + 1 .. end - 1];
            if (std.mem.eql(u8, written, "code")) {
                if (scan.code_seen) return error.shape;
                scan.code_seen = true;
                scan.member = .code;
            } else if (std.mem.eql(u8, written, "values")) {
                if (scan.values_seen) return error.shape;
                scan.values_seen = true;
                scan.member = .values;
            } else {
                return error.shape;
            }
        }
        scan.pos = end;
        return .colon;
    }

    fn comma_or_close(scan: *Scan) error{ syntax, depth, shape }!Expect {
        assert(scan.stack.depth > 0);
        const object = scan.stack.top_is_object();
        switch (scan.input[scan.pos]) {
            ',' => {
                scan.pos += 1;
                return if (object) .name else .value;
            },
            '}' => return if (object) scan.close_object() else error.syntax,
            ']' => return if (object) error.syntax else scan.close(),
            else => return error.syntax,
        }
    }

    /// A `}` that closes the object at the top of the stack. The
    /// outermost of a `js` item closes with both its members.
    fn close_object(scan: *Scan) error{shape}!Expect {
        assert(scan.stack.top_is_object());
        if (scan.shape == .js and scan.stack.depth == 1) {
            if (!scan.code_seen or !scan.values_seen) return error.shape;
        }
        return scan.close();
    }

    fn close(scan: *Scan) Expect {
        assert(scan.stack.depth > 0);
        scan.stack.pop();
        scan.pos += 1;
        return scan.after_value();
    }
};

/// The open containers: a bit per depth, set for an object.
const Stack = struct {
    objects: u16 = 0,
    depth: u8 = 0,

    fn push(stack: *Stack, object: bool) void {
        assert(stack.depth < depth_max);
        const bit = @as(u16, 1) << @intCast(stack.depth);
        if (object) stack.objects |= bit else stack.objects &= ~bit;
        stack.depth += 1;
    }

    fn pop(stack: *Stack) void {
        assert(stack.depth > 0);
        stack.depth -= 1;
    }

    fn top_is_object(stack: *const Stack) bool {
        assert(stack.depth > 0);
        return (stack.objects >> @intCast(stack.depth - 1)) & 1 == 1;
    }
};

/// The offset past the string whose opening quote is at `start`, or
/// null when it is not one.
fn string_end(input: []const u8, start: u32) ?u32 {
    assert(input[start] == '"');
    var pos: u32 = start + 1;
    while (pos < input.len) {
        const byte = input[pos];
        switch (byte) {
            '"' => return pos + 1,
            '\\' => pos = escape_end(input, pos) orelse return null,
            0x00...0x1f => return null,
            0x20...0x21, 0x23...0x5b, 0x5d...0x7f => pos += 1,
            0x80...0xff => {
                const length = std.unicode.utf8ByteSequenceLength(byte) catch return null;
                if (input.len - pos < length) return null;
                _ = std.unicode.utf8Decode(input[pos..][0..length]) catch return null;
                pos += length;
            },
        }
    }
    return null;
}

/// The offset past the escape whose backslash is at `start`, or null.
/// A high surrogate's escape takes its low one's with it.
fn escape_end(input: []const u8, start: u32) ?u32 {
    assert(input[start] == '\\');
    if (input.len - start < 2) return null;
    switch (input[start + 1]) {
        '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => return start + 2,
        'u' => {},
        else => return null,
    }
    const unit = hex4(input, start + 2) orelse return null;
    if (std.unicode.utf16IsLowSurrogate(unit)) return null;
    if (!std.unicode.utf16IsHighSurrogate(unit)) return start + 6;
    const low_at = start + 6;
    if (input.len - low_at < 2) return null;
    if (input[low_at] != '\\' or input[low_at + 1] != 'u') return null;
    const low = hex4(input, low_at + 2) orelse return null;
    if (!std.unicode.utf16IsLowSurrogate(low)) return null;
    return low_at + 6;
}

fn hex4(input: []const u8, start: u32) ?u16 {
    if (input.len - start < 4) return null;
    var unit: u16 = 0;
    for (input[start..][0..4]) |byte| {
        const digit: u16 = switch (byte) {
            '0'...'9' => byte - '0',
            'a'...'f' => byte - 'a' + 10,
            'A'...'F' => byte - 'A' + 10,
            else => return null,
        };
        unit = (unit << 4) | digit;
    }
    return unit;
}

/// The offset past the number at `start`, or null:
/// `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`.
fn number_end(input: []const u8, start: u32) ?u32 {
    var pos = start;
    if (input[pos] == '-') pos += 1;
    if (pos == input.len) return null;
    if (input[pos] == '0') {
        pos += 1;
    } else {
        pos = digits_end(input, pos) orelse return null;
    }
    if (pos < input.len and input[pos] == '.') {
        pos = digits_end(input, pos + 1) orelse return null;
    }
    if (pos < input.len and (input[pos] == 'e' or input[pos] == 'E')) {
        pos += 1;
        if (pos < input.len and (input[pos] == '+' or input[pos] == '-')) pos += 1;
        pos = digits_end(input, pos) orelse return null;
    }
    assert(pos > start);
    return pos;
}

/// The offset past one or more digits at `start`, or null for none.
fn digits_end(input: []const u8, start: u32) ?u32 {
    var pos = start;
    while (pos < input.len and std.ascii.isDigit(input[pos])) pos += 1;
    if (pos == start) return null;
    return pos;
}

// =====================================================================
// Tests
// =====================================================================

fn expect_valid(input: []const u8, shape: Shape) !void {
    try std.testing.expectEqual(@as(?Refusal, null), validate(input, shape));
}

fn expect_refused(input: []const u8, shape: Shape, reason: Reason) !void {
    const refusal = validate(input, shape) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(reason, refusal.reason);
}

test "json_validate: any JSON value, as std.json reads it" {
    const valid = [_][]const u8{
        "0",
        "-0",
        "1.5e-3",
        "-12E+40",
        "true",
        "false",
        "null",
        "\"\"",
        " [] ",
        "{}",
        "[1,[2,{\"a\":null}]]",
        "\"\\u00e9\\ud83d\\ude00\"",
        "\"\\/\\b\"",
        "\"é😀\"",
        "{\"a\":1,\"a\":2}",
        "\t\n\r 1 \t\n\r",
    };
    for (valid) |input| {
        try expect_valid(input, .any);
        try std.testing.expect(try std.json.validate(std.testing.allocator, input));
    }
    const invalid = [_][]const u8{
        "",
        " ",
        "01",
        "1.",
        ".5",
        "+1",
        "1e",
        "-",
        "tru",
        "nul",
        "[1,]",
        "{\"a\":1,}",
        "{a:1}",
        "[1 2]",
        "{\"a\" 1}",
        "\"\\x\"",
        "\"\\ud800\"",
        "\"\\udc00\"",
        "\"\x01\"",
        "\"\xc3\"",
        "\"\xed\xa0\x80\"",
        "\"\xc0\x80\"",
        "1 2",
        "[",
        "]",
        "{\"a\":1]",
        "[1}",
        "'a'",
        "\"a",
        "\"\\ud800\\u0041\"",
    };
    for (invalid) |input| {
        try expect_refused(input, .any, .syntax);
        try std.testing.expect(!try std.json.validate(std.testing.allocator, input));
    }
}

test "json_validate: depth at the limit is valid, one more is refused" {
    var buf: [2 * (depth_max + 1)]u8 = undefined;
    @memset(buf[0 .. depth_max + 1], '[');
    @memset(buf[depth_max + 1 ..], ']');
    try expect_refused(&buf, .any, .depth);
    try expect_valid(buf[1 .. 2 * depth_max + 1], .any);
    // The refusal is where the container past the limit opens.
    try std.testing.expectEqual(@as(u32, depth_max), validate(&buf, .any).?.offset);
}

test "json_validate: signals" {
    try expect_valid("{}", .signals);
    try expect_valid("{\"draft\":\"\",\"count\":-3.5,\"open\":true,\"x\":false}", .signals);
    try expect_valid("{\"a\":1,\"a\":2}", .signals);
    try expect_refused("[]", .signals, .shape);
    try expect_refused("\"a\"", .signals, .shape);
    try expect_refused("{\"a\":null}", .signals, .shape);
    try expect_refused("{\"a\":{}}", .signals, .shape);
    try expect_refused("{\"a\":[1]}", .signals, .shape);
    try expect_refused("{\"a\":1,}", .signals, .syntax);
}

test "json_validate: js" {
    try expect_valid("{\"code\":\"run()\",\"values\":{}}", .js);
    try expect_valid("{\"values\":{\"id\":[1,{\"b\":null}]},\"code\":\"\"}", .js);
    try expect_refused("{\"code\":\"x\"}", .js, .shape);
    try expect_refused("{\"values\":{}}", .js, .shape);
    try expect_refused("{\"code\":1,\"values\":{}}", .js, .shape);
    try expect_refused("{\"code\":\"x\",\"values\":[]}", .js, .shape);
    try expect_refused("{\"code\":\"x\",\"values\":{},\"more\":1}", .js, .shape);
    try expect_refused("{\"code\":\"x\",\"code\":\"y\",\"values\":{}}", .js, .shape);
    // A name with an escape is a name of its own.
    try expect_refused("{\"\\u0063ode\":\"x\",\"values\":{}}", .js, .shape);
    try expect_refused("[]", .js, .shape);
    // The values nest to the limit, the document one more.
    var buf: [64]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    const writer = stream.writer();
    try writer.writeAll("{\"code\":\"\",\"values\":");
    for (0..depth_max - 1) |_| try writer.writeAll("[");
    for (0..depth_max - 1) |_| try writer.writeAll("]");
    try writer.writeAll("}");
    try expect_refused(stream.getWritten(), .js, .shape); // An array, not an object.
    stream.reset();
    try writer.writeAll("{\"code\":\"\",\"values\":{\"a\":");
    for (0..depth_max - 2) |_| try writer.writeAll("[");
    for (0..depth_max - 2) |_| try writer.writeAll("]");
    try writer.writeAll("}}");
    try expect_valid(stream.getWritten(), .js);
    stream.reset();
    try writer.writeAll("{\"code\":\"\",\"values\":{\"a\":");
    for (0..depth_max - 1) |_| try writer.writeAll("[");
    for (0..depth_max - 1) |_| try writer.writeAll("]");
    try writer.writeAll("}}");
    try expect_refused(stream.getWritten(), .js, .depth);
}
