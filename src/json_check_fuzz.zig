//! JSON syntax check fuzzer: `framework/json_check.zig` against the
//! standard library's parser, on JSON texts written at random and on
//! the same texts damaged.
//!
//! The check guards the one boundary where a worker's data and a
//! handle's dispatched body enter the server: bytes it takes for JSON
//! that are not would make a failure operation's body unparseable and
//! its dispatch held for good; bytes it refuses that are JSON would
//! refuse a correct sidecar. So every input is compared with
//! `std.json.validate`, which allocates and has no depth limit (the
//! inputs are at most `json_check.depth_max` bytes, so no depth is
//! refused). One difference is by design and skipped: `\u` escapes of
//! a surrogate (`\ud800`), which are JSON's syntax, and which
//! `JSON.stringify` writes for a lone surrogate, while the standard
//! library refuses one that is not paired.
//!
//! Each event: a value written at random (depth, width, strings with
//! escapes and UTF-8, numbers by the grammar, white space), checked as
//! it is (it must be taken), then damaged (a byte changed, inserted or
//! removed, a slice cut) and checked against the oracle.

const std = @import("std");
const assert = std.debug.assert;
const json_check = @import("framework/json_check.zig");
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;

const log = std.log.scoped(.fuzz);

const text_max = json_check.depth_max;

const Stats = struct {
    written: u64 = 0,
    damaged: u64 = 0,
    damaged_taken: u64 = 0,
    damaged_refused: u64 = 0,
    surrogates_skipped: u64 = 0,
    deepest: u32 = 0,
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    const events_max = args.events_max orelse 10_000;
    var prng = PRNG.from_seed(args.seed);
    var stats = Stats{};
    const buf = try allocator.alloc(u8, text_max);
    defer allocator.free(buf);

    const damaged = try allocator.alloc(u8, text_max + 8);
    defer allocator.free(damaged);

    for (0..events_max) |_| {
        var writer: Writer = .{ .buf = buf, .prng = &prng };
        const depth_most = prng.int_inclusive(u32, if (prng.chance(PRNG.ratio(1, 20))) 1500 else 6);
        writer.value(0, depth_most);
        if (writer.full) continue;
        const text = buf[0..writer.len];
        stats.written += 1;
        stats.deepest = @max(stats.deepest, writer.deepest);
        // What the writer writes is JSON.
        const written = try check(allocator, text, &stats);
        assert(written);

        for (0..prng.int_inclusive(u32, 4)) |_| {
            const len = damage(&prng, text, damaged);
            stats.damaged += 1;
            const taken = try check(allocator, damaged[0..len], &stats);
            if (taken) stats.damaged_taken += 1 else stats.damaged_refused += 1;
        }
    }
    log.info("json check fuzz: written={d} damaged={d} taken={d} refused={d} " ++
        "surrogates_skipped={d} deepest={d}", .{
        stats.written,
        stats.damaged,
        stats.damaged_taken,
        stats.damaged_refused,
        stats.surrogates_skipped,
        stats.deepest,
    });
    if (events_max >= 1_000) {
        assert(stats.written > 0);
        assert(stats.damaged_taken > 0);
        assert(stats.damaged_refused > 0);
    }
}

/// The check's answer, compared with the oracle's. Returns the check's.
fn check(allocator: std.mem.Allocator, text: []const u8, stats: *Stats) !bool {
    assert(text.len <= text_max + 8);
    const taken = json_check.valid(text);
    if (surrogate_escaped(text)) {
        stats.surrogates_skipped += 1;
        return taken;
    }
    const oracle = try std.json.validate(allocator, text);
    if (taken != oracle) {
        std.debug.panic("json check: {} where the standard library says {}: '{s}'", .{
            taken,
            oracle,
            text,
        });
    }
    return taken;
}

fn surrogate_escaped(text: []const u8) bool {
    var index: usize = 0;
    while (std.mem.indexOfPos(u8, text, index, "\\u")) |at| : (index = at + 1) {
        if (at + 3 > text.len) continue;
        const first = std.ascii.toLower(text[at + 2]);
        if (first != 'd') continue;
        if (at + 4 > text.len) continue;
        switch (std.ascii.toLower(text[at + 3])) {
            '8', '9', 'a', 'b', 'c', 'd', 'e', 'f' => return true,
            else => {},
        }
    }
    return false;
}

/// One damage of `text` into `out`; its length.
fn damage(prng: *PRNG, text: []const u8, out: []u8) usize {
    assert(out.len >= text.len + 8);
    const bytes_odd = "{}[],:\"\\ -+.eE0123456789tfnu\x00\x1f\x7f\xc3\xa9\xff\t\n";
    switch (prng.enum_uniform(enum { change, insert, remove, cut, swap })) {
        .change => {
            stdx.copy_disjoint(.exact, u8, out[0..text.len], text);
            if (text.len > 0) out[prng.index(text)] = bytes_odd[prng.index(bytes_odd)];
            return text.len;
        },
        .insert => {
            const at = prng.int_inclusive(usize, text.len);
            stdx.copy_disjoint(.exact, u8, out[0..at], text[0..at]);
            out[at] = bytes_odd[prng.index(bytes_odd)];
            stdx.copy_disjoint(.exact, u8, out[at + 1 .. text.len + 1], text[at..]);
            return text.len + 1;
        },
        .remove => {
            if (text.len == 0) return 0;
            const at = prng.index(text);
            stdx.copy_disjoint(.exact, u8, out[0..at], text[0..at]);
            stdx.copy_disjoint(.exact, u8, out[at .. text.len - 1], text[at + 1 ..]);
            return text.len - 1;
        },
        .cut => {
            const end = prng.int_inclusive(usize, text.len);
            const start = prng.int_inclusive(usize, end);
            stdx.copy_disjoint(.exact, u8, out[0 .. end - start], text[start..end]);
            return end - start;
        },
        .swap => {
            stdx.copy_disjoint(.exact, u8, out[0..text.len], text);
            if (text.len >= 2) {
                const a = prng.index(text);
                const b = prng.index(text);
                std.mem.swap(u8, &out[a], &out[b]);
            }
            return text.len;
        },
    }
}

/// Writes one JSON value at random into a fixed buffer; `full` when it
/// did not fit (the event is skipped).
const Writer = struct {
    buf: []u8,
    prng: *PRNG,
    len: usize = 0,
    full: bool = false,
    deepest: u32 = 0,

    fn put(writer: *Writer, bytes: []const u8) void {
        if (writer.full) return;
        if (writer.len + bytes.len > writer.buf.len) {
            writer.full = true;
            return;
        }
        stdx.copy_disjoint(.exact, u8, writer.buf[writer.len..][0..bytes.len], bytes);
        writer.len += bytes.len;
    }

    fn space(writer: *Writer) void {
        if (!writer.prng.chance(PRNG.ratio(1, 6))) return;
        const spaces = [_][]const u8{ " ", "\t", "\n", "\r", "  \n " };
        writer.put(spaces[writer.prng.index(&spaces)]);
    }

    fn value(writer: *Writer, depth: u32, depth_most: u32) void {
        if (writer.full) return;
        writer.deepest = @max(writer.deepest, depth);
        writer.space();
        const container = depth < depth_most and writer.prng.chance(PRNG.ratio(2, 3));
        if (container) {
            const object = writer.prng.boolean();
            writer.put(if (object) "{" else "[");
            const count = if (depth_most > 50) 1 else writer.prng.int_inclusive(u32, 4);
            for (0..count) |index| {
                if (index > 0) writer.put(",");
                if (object) {
                    writer.space();
                    writer.string();
                    writer.space();
                    writer.put(":");
                }
                writer.value(depth + 1, depth_most);
            }
            writer.space();
            writer.put(if (object) "}" else "]");
        } else switch (writer.prng.enum_uniform(enum { string, number, literal })) {
            .string => writer.string(),
            .number => writer.number(),
            .literal => {
                const literals = [_][]const u8{ "true", "false", "null" };
                writer.put(literals[writer.prng.index(&literals)]);
            },
        }
        writer.space();
    }

    fn string(writer: *Writer) void {
        writer.put("\"");
        const plain = [_][]const u8{ "a", "charge", "ch_1", " ", "'" };
        const escapes = [_][]const u8{ "\\\"", "\\\\", "\\/", "\\b", "\\f", "\\n", "\\r", "\\t" };
        const unicode = [_][]const u8{ "\\u00e9", "\\uD83D\\uDE00" };
        const utf8 = [_][]const u8{ "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80" };
        const pieces = plain ++ escapes ++ unicode ++ utf8;
        for (0..writer.prng.int_inclusive(u32, 5)) |_| {
            writer.put(pieces[writer.prng.index(&pieces)]);
        }
        writer.put("\"");
    }

    fn number(writer: *Writer) void {
        var buf: [64]u8 = undefined;
        var len: usize = 0;
        if (writer.prng.boolean()) {
            buf[len] = '-';
            len += 1;
        }
        if (writer.prng.chance(PRNG.ratio(1, 4))) {
            buf[len] = '0';
            len += 1;
        } else {
            const int = std.fmt.bufPrint(buf[len..], "{d}", .{
                writer.prng.range_inclusive(u64, 1, std.math.maxInt(u64)),
            }) catch unreachable;
            len += int.len;
        }
        if (writer.prng.boolean()) {
            const fraction = std.fmt.bufPrint(buf[len..], ".{d}", .{
                writer.prng.int(u32),
            }) catch unreachable;
            len += fraction.len;
        }
        if (writer.prng.boolean()) {
            const signs = [_][]const u8{ "e", "E", "e+", "e-", "E-" };
            const sign = signs[writer.prng.index(&signs)];
            const exponent = std.fmt.bufPrint(buf[len..], "{s}{d}", .{
                sign,
                writer.prng.int_inclusive(u32, 400),
            }) catch unreachable;
            len += exponent.len;
        }
        writer.put(buf[0..len]);
    }
};
