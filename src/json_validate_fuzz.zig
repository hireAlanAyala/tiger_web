//! The JSON check of a render's js and signals items
//! (`framework/json_validate.zig`) against `std.json`, on random bytes,
//! on documents built at random and then damaged, and on documents at
//! the depth limit and one past it.
//!
//! What it checks, for every input:
//! - nothing crashes, and a refusal's offset is within the input;
//! - `Shape.any` never refuses for the shape, and agrees with
//!   `std.json.validate` on every input it does not refuse for depth: a
//!   document it takes is one `std.json` reads, and one it refuses for
//!   its syntax is one `std.json` refuses;
//! - a document taken for a shape (`signals`, `js`) is one taken as any
//!   JSON, and one `std.json` parses to a value of that shape (`model`);
//! - for a document built here and not damaged, whose names at the top
//!   are written plainly and never twice (the two places the shapes are
//!   stricter than a parsed value says, `json_validate.Shape`), the shape
//!   is decided exactly as the model decides it, and a document built
//!   deeper than `depth_max` is refused for depth.
const std = @import("std");
const assert = std.debug.assert;
const json_validate = @import("framework/json_validate.zig");
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;

const log = std.log.scoped(.fuzz);

const depth_max = json_validate.depth_max;

/// The most bytes of an input: room for a document of `depth_max + 2`
/// levels of at most two small members each, one of them going deeper
/// (`container_write`): about 210 bytes a level.
const input_size_max = 16 * 1024;

const Stats = struct {
    events: u64 = 0,
    valid: u64 = 0,
    syntax: u64 = 0,
    depth: u64 = 0,
    shape: u64 = 0,
    built_exact: u64 = 0,
};

const Mode = enum { random_bytes, built, built_damaged, depth_limit };

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    const events_max = args.events_max orelse 100_000;
    var prng = PRNG.from_seed(args.seed);
    var stats: Stats = .{};
    const input = try allocator.alloc(u8, input_size_max);
    defer allocator.free(input);

    var arena_instance = std.heap.ArenaAllocator.init(allocator);
    defer arena_instance.deinit();

    while (stats.events < events_max) : (stats.events += 1) {
        _ = arena_instance.reset(.retain_capacity);
        try event(arena_instance.allocator(), &prng, input, &stats);
    }
    log.info("json_validate fuzz: events={d} valid={d} syntax={d} depth={d} shape={d} " ++
        "built_exact={d}", .{
        stats.events, stats.valid, stats.syntax, stats.depth, stats.shape, stats.built_exact,
    });
    if (events_max >= 1_000) {
        // The events reached what they are for.
        assert(stats.valid > 0);
        assert(stats.syntax > 0);
        assert(stats.depth > 0);
        assert(stats.shape > 0);
        assert(stats.built_exact > 0);
    }
}

fn event(arena: std.mem.Allocator, prng: *PRNG, input: []u8, stats: *Stats) !void {
    const mode = prng.enum_uniform(Mode);
    const shape = prng.enum_uniform(json_validate.Shape);
    var writer: Writer = .{ .buffer = input };
    var built: Built = .{};
    switch (mode) {
        .random_bytes => random_bytes_write(prng, &writer),
        .built, .built_damaged => built = document_write(prng, &writer, shape),
        .depth_limit => built = depth_limit_write(prng, &writer, shape),
    }
    var bytes = writer.written();
    if (mode == .built_damaged) bytes = damage(prng, input, bytes.len);

    const any = json_validate.validate(bytes, .any);
    const shaped = json_validate.validate(bytes, shape);
    try any_check(bytes, any);
    try shaped_check(arena, bytes, shape, any, shaped);
    if (mode == .built or mode == .depth_limit) {
        try built_check(arena, bytes, shape, built, shaped);
        stats.built_exact += 1;
    }
    const counted = shaped orelse any;
    if (counted) |refusal| {
        switch (refusal.reason) {
            .syntax => stats.syntax += 1,
            .depth => stats.depth += 1,
            .shape => stats.shape += 1,
        }
    } else {
        stats.valid += 1;
    }
}

/// `Shape.any` against `std.json.validate`.
fn any_check(bytes: []const u8, any: ?json_validate.Refusal) !void {
    var buffer: [64 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const std_valid = try std.json.validate(fixed.allocator(), bytes);
    const refusal = any orelse {
        assert(std_valid);
        return;
    };
    assert(refusal.offset <= bytes.len);
    switch (refusal.reason) {
        .syntax => assert(!std_valid),
        .depth => {},
        .shape => unreachable,
    }
}

/// A shape is a document of any JSON first, and of its shape as a
/// parsed value has it.
fn shaped_check(
    arena: std.mem.Allocator,
    bytes: []const u8,
    shape: json_validate.Shape,
    any: ?json_validate.Refusal,
    shaped: ?json_validate.Refusal,
) !void {
    if (shaped) |refusal| assert(refusal.offset <= bytes.len);
    if (shape == .any) {
        assert(std.meta.eql(any, shaped));
        return;
    }
    if (shaped != null) return;
    assert(any == null);
    assert(try model(arena, bytes, shape));
}

/// A document built here and not damaged: its verdict is the model's,
/// or depth past the limit.
fn built_check(
    arena: std.mem.Allocator,
    bytes: []const u8,
    shape: json_validate.Shape,
    built: Built,
    shaped: ?json_validate.Refusal,
) !void {
    if (built.depth > depth_max) {
        // Refused: for its depth, or for its shape where the shape is
        // known wrong before the depth passes the limit.
        const refusal = shaped.?;
        assert(refusal.reason == .depth or refusal.reason == .shape);
        if (refusal.reason == .shape) assert(!built.shape_valid(shape));
        return;
    }
    const expected = try model(arena, bytes, shape);
    assert(expected == built.shape_valid(shape));
    if (expected) {
        assert(shaped == null);
    } else {
        assert(shaped.?.reason == .shape);
    }
}

/// Whether `bytes`, any JSON, parses to a value of `shape`.
fn model(arena: std.mem.Allocator, bytes: []const u8, shape: json_validate.Shape) !bool {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{
        .duplicate_field_behavior = .use_last,
        .max_value_len = input_size_max,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => unreachable, // `Shape.any` took it.
    };
    switch (shape) {
        .any => return true,
        .signals => {
            if (value != .object) return false;
            for (value.object.values()) |member| {
                switch (member) {
                    .bool, .integer, .float, .number_string, .string => {},
                    .null, .array, .object => return false,
                }
            }
            return true;
        },
        .js => {
            if (value != .object) return false;
            if (value.object.count() != 2) return false;
            const code = value.object.get("code") orelse return false;
            const values = value.object.get("values") orelse return false;
            return code == .string and values == .object;
        },
    }
}

/// What a built document is, as it was built.
const Built = struct {
    /// The containers open at once at its deepest.
    depth: u32 = 0,
    /// The document is an object of plain-named, distinct members.
    object: bool = false,
    /// Every member's value a boolean, a number or a string.
    members_scalar: bool = false,
    /// Exactly `code`, a string, and `values`, an object.
    members_js: bool = false,

    fn shape_valid(built: Built, shape: json_validate.Shape) bool {
        return switch (shape) {
            .any => true,
            .signals => built.object and built.members_scalar,
            .js => built.object and built.members_js,
        };
    }
};

const Writer = struct {
    buffer: []u8,
    len: usize = 0,

    fn byte(writer: *Writer, value: u8) void {
        writer.buffer[writer.len] = value;
        writer.len += 1;
    }

    fn all(writer: *Writer, value: []const u8) void {
        stdx.copy_disjoint(.exact, u8, writer.buffer[writer.len..][0..value.len], value);
        writer.len += value.len;
    }

    fn written(writer: *const Writer) []u8 {
        return writer.buffer[0..writer.len];
    }

    fn room(writer: *const Writer) usize {
        return writer.buffer.len - writer.len;
    }
};

/// Bytes JSON is made of, most of the time; any byte now and then; and
/// now and then a piece random bytes would almost never make: an escaped
/// surrogate, alone, paired, or followed by what is not its pair.
fn random_bytes_write(prng: *PRNG, writer: *Writer) void {
    const pieces = [_][]const u8{
        "\"\\ud800\"",        "\"\\udc00\"", "\"\\ud83d\\ude00\"", "\\uD83D\\uDE00",
        "\"\\ud800\\u0041\"", "\\ud800",     "\\udfff",            "\"\\uDBFF\\uDFFF\"",
    };
    const len = prng.int_inclusive(usize, 64);
    for (0..len) |_| {
        if (prng.chance(PRNG.ratio(1, 16))) {
            writer.all(pieces[prng.index(&pieces)]);
        } else {
            writer.byte(byte_random(prng));
        }
    }
}

const alphabet = "{}[],:\"\\ -+.0123456789eEtrufalsn\t\n\r<u";

fn byte_random(prng: *PRNG) u8 {
    if (prng.chance(PRNG.ratio(1, 8))) return prng.int(u8);
    return alphabet[prng.index(alphabet)];
}

/// A document at random: an object whose members the shape names, now
/// and then of another kind or with other members, nested now and then
/// past the limit.
fn document_write(prng: *PRNG, writer: *Writer, shape: json_validate.Shape) Built {
    var built: Built = .{};
    const depth_target = prng.int_inclusive(u32, depth_max + 2);
    if (prng.chance(PRNG.ratio(1, 6))) {
        // Not an object at all: an array or a scalar (`value_write` may
        // write an object, which would be one).
        built.depth = if (prng.boolean())
            container_write(prng, writer, false, 1, depth_target)
        else
            scalar_write(prng, writer, 1);
        return built;
    }
    writer.byte('{');
    built.object = true;
    built.members_scalar = true;
    built.depth = 1;
    if (shape == .js and prng.chance(PRNG.ratio(4, 5))) {
        built.members_js = js_members_write(prng, writer, depth_target, &built);
    } else {
        // Members of a few scalars, one of them now and then any value.
        const count = prng.int_inclusive(u32, 4);
        const any_index = prng.int_inclusive(u32, 4);
        for (0..count) |index| {
            if (index > 0) writer.byte(',');
            writer.byte('"');
            writer.byte('a' + @as(u8, @intCast(index)));
            writer.byte('"');
            writer.byte(':');
            const depth = if (index == any_index)
                value_write(prng, writer, 2, depth_target)
            else
                scalar_write(prng, writer, 2);
            if (!scalar_wrote(writer)) built.members_scalar = false;
            built.depth = @max(built.depth, depth);
        }
    }
    writer.byte('}');
    whitespace_maybe(prng, writer);
    return built;
}

/// `"code"` and `"values"` in either order, each of its kind or not;
/// true when both are of their kind.
fn js_members_write(prng: *PRNG, writer: *Writer, depth_target: u32, built: *Built) bool {
    built.members_scalar = false;
    const code_first = prng.boolean();
    var valid = true;
    for (0..2) |index| {
        if (index > 0) writer.byte(',');
        const code = (index == 0) == code_first;
        writer.all(if (code) "\"code\":" else "\"values\":");
        if (code) {
            if (prng.chance(PRNG.ratio(1, 6))) {
                _ = value_write(prng, writer, 2, 2);
                if (!string_wrote(writer)) valid = false;
            } else {
                string_write(prng, writer);
            }
        } else if (prng.chance(PRNG.ratio(1, 6))) {
            const depth = value_write(prng, writer, 2, depth_target);
            if (!object_wrote(writer)) valid = false;
            built.depth = @max(built.depth, depth);
        } else {
            const depth = container_write(prng, writer, true, 2, depth_target);
            built.depth = @max(built.depth, depth);
        }
    }
    if (prng.chance(PRNG.ratio(1, 8))) {
        writer.all(",\"more\":1");
        valid = false;
    }
    return valid;
}

/// The last value written ends in a string's quote, an object's brace:
/// what the shapes ask, read back from the writer.
fn string_wrote(writer: *const Writer) bool {
    return writer.buffer[writer.len - 1] == '"';
}

fn object_wrote(writer: *const Writer) bool {
    return writer.buffer[writer.len - 1] == '}';
}

fn scalar_wrote(writer: *const Writer) bool {
    const last = writer.buffer[writer.len - 1];
    return last != '}' and last != ']' and last != 'l'; // `null` ends in `l`.
}

/// A value at `depth` (the containers around it, plus one if it is
/// one): a scalar, or a container toward `depth_target`. Returns the
/// deepest the value reaches. Recursive, bounded by `depth_target`,
/// itself at most `depth_max + 2`; and by the writer's room.
fn value_write(prng: *PRNG, writer: *Writer, depth: u32, depth_target: u32) u32 {
    assert(depth_target <= depth_max + 2);
    const deeper = depth <= depth_target and writer.room() > 1024;
    if (deeper and prng.chance(PRNG.ratio(1, 2))) {
        return container_write(prng, writer, prng.boolean(), depth, depth_target);
    }
    if (prng.chance(PRNG.ratio(1, 8))) {
        writer.all("null");
        return depth - 1;
    }
    return scalar_write(prng, writer, depth);
}

/// A container at `depth` of at most two members, one of which may go
/// deeper: its size grows with its depth, not as a power of it.
fn container_write(prng: *PRNG, writer: *Writer, object: bool, depth: u32, target: u32) u32 {
    writer.byte(if (object) '{' else '[');
    var deepest = depth;
    const count = if (depth < target)
        prng.range_inclusive(u32, 1, 2)
    else
        prng.int_inclusive(u32, 2);
    const deeper_index = prng.int_inclusive(u32, 1);
    for (0..count) |index| {
        if (index > 0) writer.byte(',');
        whitespace_maybe(prng, writer);
        if (object) {
            string_write(prng, writer);
            writer.byte(':');
        }
        const reached = if (index == deeper_index)
            value_write(prng, writer, depth + 1, target)
        else
            scalar_write(prng, writer, depth + 1);
        deepest = @max(deepest, reached);
    }
    writer.byte(if (object) '}' else ']');
    return deepest;
}

/// A boolean, a number or a string. Returns the depth of the container
/// it is in.
fn scalar_write(prng: *PRNG, writer: *Writer, depth: u32) u32 {
    const numbers = [_][]const u8{ "0", "-0", "12", "3.25", "-1e5", "2E-3", "1e400", "-7.5E+2" };
    switch (prng.int_inclusive(u8, 3)) {
        0 => writer.all("true"),
        1 => writer.all("false"),
        2 => writer.all(numbers[prng.index(&numbers)]),
        3 => string_write(prng, writer),
        else => unreachable,
    }
    return depth - 1;
}

fn string_write(prng: *PRNG, writer: *Writer) void {
    const pieces = [_][]const u8{
        "a",       "Z",              "<",        "\\n",              "\\\"", "\\\\", "\\/",
        "\\u00e9", "\\ud83d\\ude00", "\xc3\xa9", "\xf0\x9f\x98\x80", " ",    "\\t",
    };
    writer.byte('"');
    const count = prng.int_inclusive(u32, 4);
    for (0..count) |_| writer.all(pieces[prng.index(&pieces)]);
    writer.byte('"');
}

fn whitespace_maybe(prng: *PRNG, writer: *Writer) void {
    if (prng.chance(PRNG.ratio(1, 4))) writer.byte(" \t\n\r"[prng.int_inclusive(u8, 3)]);
}

/// Nested exactly at the limit, or one past it: for `signals` and
/// `js` inside a shape's object, so the limit is met in the shape.
fn depth_limit_write(prng: *PRNG, writer: *Writer, shape: json_validate.Shape) Built {
    assert(writer.len == 0);
    const depth: u32 = if (prng.boolean()) depth_max else depth_max + 1;
    var built: Built = .{ .depth = depth };
    var open: u32 = 0;
    switch (shape) {
        .any => {},
        .signals => {
            // Past the first level a signal is no container: the shape
            // fails at depth 2, before the limit is reached.
            writer.all("{\"a\":");
            built.object = true;
            built.members_scalar = false;
            open = 1;
        },
        .js => {
            writer.all("{\"code\":\"\",\"values\":{\"a\":");
            built.object = true;
            built.members_js = true;
            open = 2;
        },
    }
    const opened_by_shape = open;
    while (open < depth) : (open += 1) writer.byte('[');
    var close = open;
    while (close > opened_by_shape) : (close -= 1) writer.byte(']');
    if (shape == .js) writer.all("}}");
    if (shape == .signals) writer.byte('}');
    return built;
}

/// One to three changes at random: a byte set, removed or inserted, or
/// the end cut off. Returns the bytes after them.
fn damage(prng: *PRNG, buffer: []u8, len_start: usize) []u8 {
    var len = len_start;
    const count = prng.range_inclusive(u32, 1, 3);
    for (0..count) |_| {
        if (len == 0) break;
        const at = prng.index(buffer[0..len]);
        switch (prng.int_inclusive(u8, 3)) {
            0 => buffer[at] = byte_random(prng),
            1 => {
                stdx.copy_left(.exact, u8, buffer[at .. len - 1], buffer[at + 1 .. len]);
                len -= 1;
            },
            2 => if (len < buffer.len) {
                stdx.copy_right(.exact, u8, buffer[at + 1 .. len + 1], buffer[at..len]);
                buffer[at] = byte_random(prng);
                len += 1;
            },
            3 => len = at,
            else => unreachable,
        }
    }
    return buffer[0..len];
}
