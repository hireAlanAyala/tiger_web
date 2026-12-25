//! The revocations of sessions, as the server keeps them in memory:
//! which signed-in cookies are refused because their user was revoked
//! after they were issued (`docs/internal/decision-sessions.md`).
//!
//! The database holds every cutoff (`tiger_web_revoked`: a user, and
//! the time at or before which a cookie of that user names nobody);
//! this keeps the newest `cache_max` of them and a floor, the newest
//! cutoff it let go of. The server is the only writer of the table, so
//! the cache is exact, not a guess:
//!
//! - a user with an entry: its cutoff is the entry's, no read;
//! - a user with none, for a cookie issued after the floor: no cutoff
//!   the cookie is at or before, no read;
//! - a user with none, for a cookie issued at or before the floor: one
//!   point read of the table (`Check.unknown`).
//!
//! It also keeps the two times a cutoff and a sign-in's stamp are
//! made from, so that a clock that steps back cannot make a new
//! sign-in look revoked, nor a cookie issued before a revoke escape it
//! (`cutoff`, `stamp`).
//!
//! A pure state machine, as `cron.zig`'s schedule is: the state
//! machine reads the table and asks it, the server tells it what
//! committed. Ours, not TigerBeetle's.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const maybe = stdx.maybe;

const constants = @import("constants.zig");

pub const Revocations = RevocationsType(constants.revocations_cache_max);

/// One user's cutoff: a cookie of `user` issued at or before
/// `before_ms` names nobody.
pub const Cutoff = struct {
    user: u128,
    before_ms: i64,
};

/// What the cache knows of a cookie of a user, issued at a time.
pub const Check = enum {
    /// Issued after the user's cutoff, or the user has none.
    valid,
    /// Issued at or before the user's cutoff.
    revoked,
    /// Not known here: the cookie was issued at or before the floor,
    /// and the user has no entry. The table is read.
    unknown,
};

/// The cutoffs a revoke deletes with its own: those older than every
/// cookie's lifetime, from what its log entry carries, so that a replay
/// of the log deletes exactly what the server did: the entry's time
/// (`EntryHeader.timestamp`, whole seconds) or the cutoff it records
/// (`before_ms`), whichever is earlier. Neither is before the clock's
/// whole second, and each can be ahead of it on its own: the time when
/// mutations have outrun the clock (`StateMachine.mutation_now_ms`), the
/// cutoff when an earlier one or a stamp was. A cookie lives by the
/// clock, so the earlier is taken. A whole second: a row is kept up to a
/// second longer, not deleted early for it.
pub fn prune_below_ms(timestamp_s: i64, before_ms: i64) i64 {
    assert(timestamp_s >= 0);
    assert(before_ms > 0);
    const second_s = @min(timestamp_s, @divFloor(before_ms, std.time.ms_per_s));
    const prune_ms = second_s * std.time.ms_per_s - constants.session_lifetime_ms;
    assert(prune_ms < before_ms);
    return prune_ms;
}

/// The revoke a log entry records after its dispatches (`wal.zig`,
/// `EntryHeader.revoke`): the user and the cutoff written, 24 bytes,
/// little-endian.
pub const record_size = 16 + 8;

pub fn record_write(buf: *[record_size]u8, cutoff: Cutoff) void {
    assert(cutoff.user != 0);
    assert(cutoff.before_ms > 0);
    std.mem.writeInt(u128, buf[0..16], cutoff.user, .little);
    std.mem.writeInt(i64, buf[16..24], cutoff.before_ms, .little);
}

/// The record read from a log, or null when it is not one a server
/// writes.
pub fn record_read(buf: *const [record_size]u8) ?Cutoff {
    const cutoff: Cutoff = .{
        .user = std.mem.readInt(u128, buf[0..16], .little),
        .before_ms = std.mem.readInt(i64, buf[16..24], .little),
    };
    if (cutoff.user == 0) return null;
    if (cutoff.before_ms <= 0) return null;
    return cutoff;
}

pub fn RevocationsType(comptime cache_max: u32) type {
    comptime assert(cache_max > 0);
    comptime assert(cache_max <= std.math.maxInt(u16));

    return struct {
        const RevocationsCache = @This();

        entries: [cache_max]Cutoff,
        count: u32,
        /// The newest cutoff let go of: a user with no entry may have a
        /// cutoff at or before it in the table, and none after it.
        /// Zero when none has been.
        floor_ms: i64,
        /// The newest cutoff known: in the cache, let go of, or deleted.
        /// A sign-in is stamped after it.
        cutoff_newest_ms: i64,
        /// The newest stamp given to a signed-in cookie by this
        /// process, or the newest cutoff at its start. A cutoff is at
        /// least it.
        issued_newest_ms: i64,

        /// The cache of a server starting: `newest` is the table's
        /// cutoffs, newest first, at most `cache_max`; `floor_ms` the
        /// newest of those left out (zero when none were).
        pub fn init(newest: []const Cutoff, floor_ms: i64) RevocationsCache {
            assert(newest.len <= cache_max);
            assert(floor_ms >= 0);
            var cache: RevocationsCache = .{
                .entries = undefined,
                .count = @intCast(newest.len),
                .floor_ms = floor_ms,
                .cutoff_newest_ms = floor_ms,
                .issued_newest_ms = 0,
            };
            for (newest, 0..) |entry, index| {
                assert(entry.user != 0);
                assert(entry.before_ms > 0);
                assert(entry.before_ms >= floor_ms);
                if (index > 0) assert(entry.before_ms <= newest[index - 1].before_ms);
                cache.entries[index] = entry;
                cache.cutoff_newest_ms = @max(cache.cutoff_newest_ms, entry.before_ms);
            }
            cache.issued_newest_ms = cache.cutoff_newest_ms;
            cache.invariants();
            return cache;
        }

        /// What the cache knows of a cookie of `user` issued at
        /// `issued_ms`. A scan of the entries: no read.
        pub fn check(cache: *const RevocationsCache, user: u128, issued_ms: i64) Check {
            assert(user != 0);
            assert(issued_ms > 0);
            if (cache.find(user)) |index| {
                const before_ms = cache.entries[index].before_ms;
                return if (issued_ms <= before_ms) .revoked else .valid;
            }
            return if (issued_ms <= cache.floor_ms) .unknown else .valid;
        }

        /// The user's cutoff as the cache holds it, or null when it has
        /// no entry (for the check against the table under
        /// `constants.verify`).
        pub fn cutoff_of(cache: *const RevocationsCache, user: u128) ?i64 {
            assert(user != 0);
            const index = cache.find(user) orelse return null;
            return cache.entries[index].before_ms;
        }

        /// The cutoff a revoke at `now_ms` writes: every cookie issued
        /// up to now is at or before it. Not less than the newest stamp
        /// this process gave: when the clock stepped back since, a
        /// cookie stamped ahead of it is still covered. Not less than
        /// the newest cutoff either: cutoffs only grow, so a user's new
        /// cutoff is never below one the table keeps for it, cached or
        /// let go of.
        pub fn cutoff(cache: *const RevocationsCache, now_ms: i64) i64 {
            assert(now_ms > 0);
            const before_ms = @max(now_ms, cache.issued_newest_ms, cache.cutoff_newest_ms);
            assert(before_ms >= now_ms);
            assert(before_ms >= cache.issued_newest_ms);
            assert(before_ms >= cache.cutoff_newest_ms);
            return before_ms;
        }

        /// The stamp of a cookie signed in at `now_ms`, after a commit:
        /// the operation's time, held strictly after the newest cutoff
        /// known, so that a clock that stepped back cannot make a new
        /// sign-in look revoked.
        pub fn stamp(cache: *RevocationsCache, now_ms: i64) i64 {
            assert(now_ms > 0);
            const issued_ms = @max(now_ms, cache.cutoff_newest_ms + 1);
            assert(issued_ms > cache.cutoff_newest_ms);
            cache.issued_newest_ms = @max(cache.issued_newest_ms, issued_ms);
            return issued_ms;
        }

        /// A revoke committed: `user`'s cutoff is now `before_ms`, from
        /// `cutoff`, so the newest of all, and the cutoffs older than
        /// `prune_ms` were deleted with it. When the cache is
        /// full, the oldest entry is let go of and the floor raised to
        /// it.
        pub fn committed(
            cache: *RevocationsCache,
            user: u128,
            before_ms: i64,
            prune_ms: i64,
        ) void {
            assert(user != 0);
            assert(before_ms > 0);
            assert(before_ms >= prune_ms);
            // Pair: `cutoff` gives no less than the newest.
            assert(before_ms >= cache.cutoff_newest_ms);
            defer if (constants.verify) cache.invariants();

            cache.prune(prune_ms);
            cache.cutoff_newest_ms = @max(cache.cutoff_newest_ms, before_ms);
            if (cache.find(user)) |index| {
                const entry = &cache.entries[index];
                assert(entry.before_ms <= before_ms);
                entry.before_ms = before_ms;
                return;
            }
            if (cache.count < cache_max) {
                cache.entries[cache.count] = .{ .user = user, .before_ms = before_ms };
                cache.count += 1;
                return;
            }
            const evicted = cache.oldest();
            const evicted_ms = cache.entries[evicted].before_ms;
            assert(evicted_ms <= before_ms);
            cache.floor_ms = @max(cache.floor_ms, evicted_ms);
            cache.entries[evicted] = .{ .user = user, .before_ms = before_ms };
        }

        fn find(cache: *const RevocationsCache, user: u128) ?u32 {
            for (cache.entries[0..cache.count], 0..) |entry, index| {
                if (entry.user == user) return @intCast(index);
            }
            return null;
        }

        fn oldest(cache: *const RevocationsCache) u32 {
            assert(cache.count > 0);
            var index_oldest: u32 = 0;
            for (cache.entries[1..cache.count], 1..) |entry, index| {
                if (entry.before_ms < cache.entries[index_oldest].before_ms) {
                    index_oldest = @intCast(index);
                }
            }
            return index_oldest;
        }

        /// The entries the table deleted with the commit. The floor
        /// stays: it only makes a check read the table, which is right.
        fn prune(cache: *RevocationsCache, prune_ms: i64) void {
            var index: u32 = 0;
            while (index < cache.count) {
                if (cache.entries[index].before_ms < prune_ms) {
                    cache.count -= 1;
                    cache.entries[index] = cache.entries[cache.count];
                } else {
                    index += 1;
                }
            }
        }

        pub fn invariants(cache: *const RevocationsCache) void {
            assert(cache.count <= cache_max);
            assert(cache.floor_ms >= 0);
            assert(cache.cutoff_newest_ms >= cache.floor_ms);
            assert(cache.issued_newest_ms >= 0);
            for (cache.entries[0..cache.count], 0..) |entry, index| {
                assert(entry.user != 0);
                assert(entry.before_ms > 0);
                assert(entry.before_ms <= cache.cutoff_newest_ms);
                for (cache.entries[0..index]) |other| assert(other.user != entry.user);
            }
        }
    };
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

test "revocations: a cookie at or before its user's cutoff is revoked, after it valid" {
    var cache = Revocations.init(&.{}, 0);
    try testing.expectEqual(Check.valid, cache.check(7, 1));
    cache.committed(7, 1_000, 0);
    try testing.expectEqual(Check.revoked, cache.check(7, 999));
    try testing.expectEqual(Check.revoked, cache.check(7, 1_000));
    try testing.expectEqual(Check.valid, cache.check(7, 1_001));
    // Another user is not touched.
    try testing.expectEqual(Check.valid, cache.check(8, 1));
    // A cutoff made at an earlier time is the newest still.
    const again_ms = cache.cutoff(500);
    try testing.expectEqual(@as(i64, 1_000), again_ms);
    cache.committed(7, again_ms, 0);
    try testing.expectEqual(Check.revoked, cache.check(7, 1_000));
}

test "revocations: a sign-in is stamped after the newest cutoff, a cutoff covers the stamps" {
    var cache = Revocations.init(&.{}, 0);
    // A sign-in with no revocation: the operation's time.
    try testing.expectEqual(@as(i64, 5_000), cache.stamp(5_000));
    // The clock steps back: a revoke still covers the stamp given.
    const before_ms = cache.cutoff(4_000);
    try testing.expectEqual(@as(i64, 5_000), before_ms);
    cache.committed(7, before_ms, 0);
    try testing.expectEqual(Check.revoked, cache.check(7, 5_000));
    // A sign-in after it, at the same time or earlier, is after it.
    const issued_ms = cache.stamp(4_000);
    try testing.expectEqual(@as(i64, 5_001), issued_ms);
    try testing.expectEqual(Check.valid, cache.check(7, issued_ms));
}

test "revocations: the cache against a model of the table, past cache_max" {
    const cache_max = 4;
    const Small = RevocationsType(cache_max);
    var prng = stdx.PRNG.from_seed_testing();
    for (0..64) |_| {
        var cache = Small.init(&.{}, 0);
        // The table: each user's cutoff, zero for none.
        var table = [_]i64{0} ** 16;
        var now_ms: i64 = 1_000_000;
        for (0..400) |_| {
            now_ms += @as(i64, @intCast(prng.range_inclusive(u64, 0, 250))) - 50;
            now_ms = @max(now_ms, 1);
            const user: u128 = prng.range_inclusive(u128, 1, table.len);
            if (prng.chance(stdx.PRNG.ratio(1, 3))) {
                const before_ms = cache.cutoff(now_ms);
                const prune_ms = now_ms - 2_000;
                const slot = &table[@intCast(user - 1)];
                slot.* = @max(slot.*, before_ms);
                for (&table) |*other| {
                    if (other.* != 0 and other.* < prune_ms) other.* = 0;
                }
                cache.committed(user, before_ms, prune_ms);
            } else if (prng.boolean()) {
                _ = cache.stamp(now_ms);
            }
            cache.invariants();
            const issued_ms: i64 = @intCast(prng.range_inclusive(u64, 1, @intCast(now_ms + 100)));
            const row = table[@intCast(user - 1)];
            const revoked = row != 0 and issued_ms <= row;
            switch (cache.check(user, issued_ms)) {
                .valid => try testing.expect(!revoked),
                .revoked => try testing.expect(revoked),
                .unknown => {
                    try testing.expect(issued_ms <= cache.floor_ms);
                    try testing.expect(cache.cutoff_of(user) == null);
                },
            }
            if (cache.cutoff_of(user)) |cached| try testing.expectEqual(row, cached);
            // A cutoff not cached is at or before the floor.
            if (cache.cutoff_of(user) == null) try testing.expect(row <= cache.floor_ms);
        }
        maybe(cache.floor_ms == 0);
    }
}

test "revocations: init keeps the newest and the floor" {
    const Small = RevocationsType(2);
    const cache = Small.init(&.{
        .{ .user = 1, .before_ms = 300 },
        .{ .user = 2, .before_ms = 200 },
    }, 100);
    try testing.expectEqual(Check.revoked, cache.check(1, 300));
    try testing.expectEqual(Check.valid, cache.check(2, 201));
    try testing.expectEqual(Check.unknown, cache.check(3, 100));
    try testing.expectEqual(Check.valid, cache.check(3, 101));
    try testing.expectEqual(@as(i64, 300), cache.cutoff_newest_ms);
    try testing.expectEqual(@as(i64, 300), cache.issued_newest_ms);
}

test "revocations: a log record round trip, a forged one refused" {
    var buf: [record_size]u8 = undefined;
    const cutoff: Cutoff = .{ .user = std.math.maxInt(u128), .before_ms = 1_700_000_000_000 };
    record_write(&buf, cutoff);
    try testing.expectEqual(cutoff, record_read(&buf).?);
    @memset(buf[0..16], 0);
    try testing.expect(record_read(&buf) == null);
    const lifetime_ms = constants.session_lifetime_ms;
    try testing.expectEqual(1_000 - lifetime_ms, prune_below_ms(1, 1_000));
    try testing.expectEqual(1_000 - lifetime_ms, prune_below_ms(1, 90_000));
    // The mutations' time is ahead of the clock: the cutoff's second.
    try testing.expectEqual(1_000 - lifetime_ms, prune_below_ms(90, 1_999));
}
