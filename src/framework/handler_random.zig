//! The randomness a handler is given: values derived from a seed the
//! framework gives each operation, by name. This file is the
//! specification; every SDK implements the same derivation and passes
//! the vectors this file writes (`packages/vectors/random_vectors.json`).
//! Why and what is promised: `docs/internal/decision-handler-random.md`.
//!
//! Why the framework gives it: a handler must be deterministic, so that
//! an operation's recorded CALL, run again, gives the same writes and
//! the same page (`docs/internal/decision-failure-record.md`). Its time
//! already comes from the CALL; its randomness comes from it too.
//!
//! The seed. One per operation, 32 bytes, taken with the operation's
//! reference when it takes its slot (`seed_derive`):
//!
//!   seed = HMAC-SHA256(key = the server's secret key,
//!                      message = "tiger_web.random.v1" ++ [0]
//!                                ++ reference as 16 bytes little-endian)
//!
//! Why keyed: the reference is shown to whoever is given a failure page
//! and is in every log line about the operation. A seed computed from
//! the reference alone would let anyone who saw a page compute every
//! value the operation's handlers drew (a login code, a token). The
//! server's secret key (the one cookies are signed with) is what keeps
//! the seed from following from the reference. With the development key
//! (`SECRET_KEY` unset) it does follow, as cookies can be forged.
//!
//! The derivation. A value is named, and has a kind:
//!
//!   block(kind, name, counter) = HMAC-SHA256(key = seed,
//!       message = [kind] ++ u16_be(len(name)) ++ name ++ u32_be(counter))
//!
//!   id(name)      kind 1: the first 16 bytes of block(1, name, 0), read
//!                 as a big-endian u128 (as `html.uuid` writes an id: the
//!                 32 hex digits are those 16 bytes in order). The zero
//!                 id means "no id": then counter 1, and so on to 3.
//!   bytes(name,n) kind 2: the first n bytes of block(2, name, 0) ++
//!                 block(2, name, 1) ++ ..., 1 <= n <= 256.
//!   int(name, n)  kind 3: the first 8 bytes of block(3, name, 0) as a
//!                 big-endian u64, mod n, 1 <= n <= 2^32.
//!
//! The same call gives the same value in every phase of one operation;
//! another name, another kind or another operation gives an independent
//! one. No state is kept between calls: a generator that advanced with
//! each call would make every later value depend on every earlier call,
//! and a handler that gained a call would change the values its other
//! calls gave. A name fixes a value where it is used.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// The bytes of an operation's seed: one HMAC-SHA256.
pub const seed_size = HmacSha256.mac_length;

pub const Seed = [seed_size]u8;

/// The label the seed's message begins with, and its version: a new
/// derivation would take a new label, so that the values of the two
/// are never confused. Followed by one zero byte, which ends it.
pub const seed_label = "tiger_web.random.v1";

/// The longest name, in bytes. What it bounds: the name a value is
/// derived from, hashed whole on every call. Why 64: a name says what
/// the value is for ("login_code", "order"); 64 bytes is longer than
/// any such word, and a longer one is more likely data (a body, an id
/// of the request) passed where a name was meant. What an excess gets:
/// it is a programming error, an assertion here and a throw in an SDK,
/// naming the limit. Who checks: `name_check`, and each SDK at the call.
pub const name_max = 64;

/// The most bytes `bytes` gives in one call. What it bounds: the blocks
/// one call computes, 8 HMACs at most. Why 256: a key or a token is 16
/// to 64 bytes; four times the longest is room enough, and a handler
/// that wants more wants a stream, which this is not. What an excess
/// gets: a programming error, as a name's. Who checks: `bytes`, and
/// each SDK.
pub const bytes_max = 256;

/// The largest `n` for `int`: the result fits in a u32, as it does in
/// a JavaScript number exactly. Why not more: the reduction below is
/// unbiased to within 2^-32 only for n up to 2^32.
pub const int_bound_max: u64 = 1 << 32;

/// Counters `id` tries before it gives up: the first block whose 16
/// bytes are not all zero is the id. Each try is zero with probability
/// 2^-128; four in a row do not happen. Bounded so that the loop has a
/// bound, and asserted, not handled.
const id_counters_max = 4;

/// The kind byte of each block: the same name for two kinds gives
/// independent values (`id("x")` is not `bytes("x", 16)`).
pub const Kind = enum(u8) {
    id = 1,
    bytes = 2,
    int = 3,
};

comptime {
    assert(seed_size == 32);
    assert(name_max <= std.math.maxInt(u16));
    assert(bytes_max % seed_size == 0);
    assert(bytes_max / seed_size <= std.math.maxInt(u32));
    assert(int_bound_max - 1 == std.math.maxInt(u32));
    // The seed's message has no length prefix: the label is fixed, and
    // the zero byte after it cannot be in it.
    assert(std.mem.indexOfScalar(u8, seed_label, 0) == null);
}

/// The seed of the operation whose reference is `reference`: what its
/// CALLs carry (`protocol.operation_context_size`) and what a native
/// handler's `ctx.fw.random` holds. One HMAC per operation. Keyed by
/// the server's secret key so that the reference, which failure pages
/// and log lines show, does not reveal it (see the top of this file).
pub fn seed_derive(key: *const [HmacSha256.key_length]u8, reference: u128) Seed {
    assert(reference != 0); // An idle slot's: no operation.
    var message: [seed_label.len + 1 + 16]u8 = undefined;
    stdx.copy_disjoint(.exact, u8, message[0..seed_label.len], seed_label);
    message[seed_label.len] = 0;
    std.mem.writeInt(u128, message[seed_label.len + 1 ..][0..16], reference, .little);
    var seed: Seed = undefined;
    HmacSha256.create(&seed, &message, key);
    return seed;
}

/// An operation's randomness: its seed, and the three ways of drawing
/// from it by name. Holds nothing else; copying it copies the seed.
pub const HandlerRandom = struct {
    seed: Seed,

    /// A 128-bit id, never zero: the id format, as `html.uuid` writes
    /// it (32 lowercase hex digits are the 16 bytes in order).
    pub fn id(random: *const HandlerRandom, name: []const u8) u128 {
        name_check(name);
        var counter: u32 = 0;
        while (true) : (counter += 1) {
            assert(counter < id_counters_max);
            const block_bytes = block(&random.seed, .id, name, counter);
            const value = std.mem.readInt(u128, block_bytes[0..16], .big);
            if (value != 0) return value;
        }
    }

    /// An integer in [0, bound), for 1 <= bound <= 2^32.
    ///
    /// Reduced from 64 bits: the first 8 bytes of the block, mod bound.
    /// No rejection loop. The bias of a 64-bit value mod n is below
    /// n / 2^64, at most 2^-32 here: no handler's use can see it. A
    /// rejection loop would remove it, and needs a bound on its tries
    /// and a rule for when the bound is reached; a value that is
    /// nearly uniform with no loop is the simpler correct thing.
    pub fn int(random: *const HandlerRandom, name: []const u8, bound: u64) u32 {
        name_check(name);
        assert(bound >= 1);
        assert(bound <= int_bound_max);
        const block_bytes = block(&random.seed, .int, name, 0);
        const wide = std.mem.readInt(u64, block_bytes[0..8], .big);
        const value: u32 = @intCast(wide % bound);
        assert(value < bound);
        return value;
    }

    /// Fill `target` (1 to `bytes_max` bytes) with the bytes of `name`.
    /// A shorter call is a prefix of a longer one with the same name.
    pub fn bytes(random: *const HandlerRandom, name: []const u8, target: []u8) void {
        name_check(name);
        assert(target.len >= 1);
        assert(target.len <= bytes_max);
        var filled: usize = 0;
        var counter: u32 = 0;
        while (filled < target.len) : (counter += 1) {
            assert(counter < bytes_max / seed_size);
            const block_bytes = block(&random.seed, .bytes, name, counter);
            const take = @min(seed_size, target.len - filled);
            stdx.copy_disjoint(.exact, u8, target[filled..][0..take], block_bytes[0..take]);
            filled += take;
        }
        assert(filled == target.len);
    }
};

/// A name is 1 to `name_max` bytes. Its bytes are taken as they are: an
/// SDK's name is its string as UTF-8.
fn name_check(name: []const u8) void {
    assert(name.len >= 1);
    assert(name.len <= name_max);
}

/// HMAC-SHA256(seed, [kind] ++ u16_be(len(name)) ++ name ++ u32_be(counter)).
/// The name's length prefix keeps a name and the counter after it from
/// running together: ("ab", 0) and ("a", ...) are different messages.
fn block(seed: *const Seed, kind: Kind, name: []const u8, counter: u32) [seed_size]u8 {
    assert(name.len >= 1);
    assert(name.len <= name_max);
    var mac = HmacSha256.init(seed);
    mac.update(&.{@intFromEnum(kind)});
    var name_length: [2]u8 = undefined;
    std.mem.writeInt(u16, &name_length, @intCast(name.len), .big);
    mac.update(&name_length);
    mac.update(name);
    var counter_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &counter_bytes, counter, .big);
    mac.update(&counter_bytes);
    var out: [seed_size]u8 = undefined;
    mac.final(&out);
    return out;
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

/// The key and reference the tests and the vectors derive their seed
/// from: the simulation's key (`sim_io.test_key`).
const test_key: *const [HmacSha256.key_length]u8 = "tiger-web-test-key-0123456789ab!";
const test_reference: u128 = 0x0123456789abcdef0011223344556677;

fn hex_decode(comptime size: usize, comptime text: *const [2 * size]u8) [size]u8 {
    var out: [size]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

test "handler random: known answers, computed apart from this file" {
    // Computed with Python's hmac and hashlib (python3 -I -c), from the
    // formulas at the top of this file, not from this code:
    //   seed = hmac.new(key, b"tiger_web.random.v1\x00"
    //       + ref.to_bytes(16, "little"), sha256).digest()
    //   block(k, name, c) = hmac.new(seed, bytes([k])
    //       + len(name).to_bytes(2, "big") + name + c.to_bytes(4, "big"), sha256).digest()
    const seed = seed_derive(test_key, test_reference);
    try testing.expectEqualSlices(u8, &hex_decode(32, "1566ee372ec1fe1129e05615bb8758cd" ++
        "381ccc87706ea85704f347555a216fc3"), &seed);
    const random: HandlerRandom = .{ .seed = seed };
    try testing.expectEqual(@as(u128, 0xc619b1c70fef23eb6222922a61ad50ec), random.id("order"));
    try testing.expectEqual(@as(u32, 777858), random.int("login_code", 1_000_000));
    var token: [33]u8 = undefined;
    random.bytes("token", &token);
    try testing.expectEqualSlices(u8, &hex_decode(33, "c11dd985c86e60e4b22187ffc3cc92f3" ++
        "92e9b1b9cacc88e4f0591302d7e6831384"), &token);
}

test "handler random: one name gives one value; names, kinds and seeds are apart" {
    const random: HandlerRandom = .{ .seed = seed_derive(test_key, test_reference) };
    // The same call, the same value: no state between calls.
    try testing.expectEqual(random.id("order"), random.id("order"));
    try testing.expectEqual(random.int("code", 1000), random.int("code", 1000));
    var first: [64]u8 = undefined;
    var again: [64]u8 = undefined;
    random.bytes("token", &first);
    random.bytes("token", &again);
    try testing.expectEqualSlices(u8, &first, &again);
    // A shorter call is a prefix of a longer one.
    var short: [5]u8 = undefined;
    random.bytes("token", &short);
    try testing.expectEqualSlices(u8, first[0..5], &short);

    // Another name, another value.
    try testing.expect(random.id("order") != random.id("orders"));
    try testing.expect(random.id("a") != random.id("b"));
    var other: [64]u8 = undefined;
    random.bytes("token2", &other);
    try testing.expect(!std.mem.eql(u8, &first, &other));

    // Another kind, another value: id("x") is not bytes("x", 16), and
    // int("x", 2^32) is not the first four bytes of either.
    var as_bytes: [16]u8 = undefined;
    random.bytes("x", &as_bytes);
    try testing.expect(random.id("x") != std.mem.readInt(u128, &as_bytes, .big));
    const as_int = random.int("x", int_bound_max);
    try testing.expect(as_int != std.mem.readInt(u32, as_bytes[0..4], .big));

    // Another operation, another value.
    const other_operation: HandlerRandom = .{ .seed = seed_derive(test_key, test_reference + 1) };
    try testing.expect(random.id("order") != other_operation.id("order"));
    // Another key, another seed: the reference alone does not give it.
    const other_key = seed_derive("tiger-web-dev-default-key-0!!!!!", test_reference);
    try testing.expect(!std.mem.eql(u8, &random.seed, &other_key));
}

test "handler random: the bounds" {
    const random: HandlerRandom = .{ .seed = seed_derive(test_key, test_reference) };
    // Names of 1 and of `name_max` bytes.
    _ = random.id("x");
    _ = random.id("n" ** name_max);
    try testing.expect(random.id("n" ** name_max) != random.id("n" ** (name_max - 1)));
    // n = 1 gives 0; n = 2^32 gives anything a u32 holds.
    for ([_][]const u8{ "a", "b", "c", "d" }) |name| {
        try testing.expectEqual(@as(u32, 0), random.int(name, 1));
        try testing.expect(random.int(name, 2) < 2);
        _ = random.int(name, int_bound_max);
    }
    // Byte counts at and around a block's size, and the most.
    var buffer: [bytes_max]u8 = undefined;
    for ([_]usize{ 1, 31, 32, 33, 64, 255, bytes_max }) |count| {
        random.bytes("b", buffer[0..count]);
    }
    // An int is spread over its range: 6,000 draws of a die land on
    // every face, each near a sixth of the time.
    var faces = [_]u32{0} ** 6;
    var name_buffer: [16]u8 = undefined;
    for (0..6000) |index| {
        const name = std.fmt.bufPrint(&name_buffer, "roll {d}", .{index}) catch unreachable;
        faces[random.int(name, 6)] += 1;
    }
    for (faces) |count| {
        try testing.expect(count > 850);
        try testing.expect(count < 1150);
    }
}

// The cross-language vectors: generated from this file, never written
// by hand. An SDK reads them and must give every value byte for byte.
// `zig build unit-test` writes them; the committed file must be what
// it wrote (the gates refuse a tree that is not).
test "handler random: write the cross-language vectors" {
    const seed = seed_derive(test_key, test_reference);
    const random: HandlerRandom = .{ .seed = seed };
    var buf: [16 * 1024]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    const w = stream.writer();

    const name_longest = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-_";
    comptime assert(name_longest.len == name_max);
    // "café" is five bytes of UTF-8: a name is its bytes.
    const names = [_][]const u8{ "x", "order", "login_code", "token", "caf\xc3\xa9", name_longest };

    try w.print("{{\n  \"label\": \"{s}\",\n", .{seed_label});
    try w.print("  \"key\": \"{s}\",\n", .{std.fmt.fmtSliceHexLower(test_key)});
    try w.print("  \"reference\": \"{x:0>32}\",\n", .{test_reference});
    try w.print("  \"seed\": \"{s}\",\n", .{std.fmt.fmtSliceHexLower(&seed)});
    try w.print("  \"name_max\": {d},\n  \"bytes_max\": {d},\n  \"int_bound_max\": {d},\n", .{
        name_max, bytes_max, int_bound_max,
    });

    try w.writeAll("  \"id\": [\n");
    for (names, 0..) |name, index| {
        try w.print("    {{\"name\": \"{s}\", \"id\": \"{x:0>32}\"}}{s}\n", .{
            name, random.id(name), if (index + 1 < names.len) "," else "",
        });
    }
    try w.writeAll("  ],\n");

    const int_bounds = [_]u64{ 1, 2, 6, 1_000_000, int_bound_max - 1, int_bound_max };
    try w.writeAll("  \"int\": [\n");
    var first = true;
    for (names) |name| {
        for (int_bounds) |bound| {
            if (!first) try w.writeAll(",\n");
            first = false;
            try w.print("    {{\"name\": \"{s}\", \"n\": {d}, \"value\": {d}}}", .{
                name, bound, random.int(name, bound),
            });
        }
    }
    try w.writeAll("\n  ],\n");

    const byte_counts = [_]usize{ 1, 16, 32, 33, 64, bytes_max };
    var bytes_buffer: [bytes_max]u8 = undefined;
    try w.writeAll("  \"bytes\": [\n");
    first = true;
    for (names) |name| {
        for (byte_counts) |count| {
            if (!first) try w.writeAll(",\n");
            first = false;
            random.bytes(name, bytes_buffer[0..count]);
            try w.print("    {{\"name\": \"{s}\", \"n\": {d}, \"hex\": \"{s}\"}}", .{
                name, count, std.fmt.fmtSliceHexLower(bytes_buffer[0..count]),
            });
        }
    }
    try w.writeAll("\n  ]\n}\n");

    const file = try std.fs.cwd().createFile("packages/vectors/random_vectors.json", .{});
    defer file.close();

    try file.writeAll(stream.getWritten());
}
