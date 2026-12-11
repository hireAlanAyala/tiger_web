//! The streams of live updates (`docs/internal/decision-live-updates.md`): which
//! places are taken, which stream is re-rendered next and when, which
//! needs a heartbeat, which has lived its time, and the retry a refused
//! stream request is told. A pure state machine, as `cron.zig`'s
//! schedule is: no IO, no clock, no allocation, no project types, no
//! PRNG. The server asks it and tells it, giving its tick at every call,
//! the storage's `Commits` when dueness matters, and a random value
//! where a number is spread. Unit-tested here, and by a model-based
//! fuzzer (`live_fuzz.zig`), without a server.
//!
//! A stream's life, as the server tells it:
//!
//! - `open`: a Datastar GET to a live route takes a place, or is
//!   refused with the retry it is told. Before any handler runs.
//! - `render_start`, `render_end`: the stream's renders. Its first is
//!   the request that opened it, run as an ordinary request: it needs
//!   no admission and is not the one re-render in flight. Every later
//!   one is a re-render, started only for the stream `next` names. Both
//!   land the same way: the counter is taken when the render is
//!   dispatched (`render_start`), and the tables read, that counter and
//!   the page's checksum are kept when it ends with a page. A page with
//!   the checksum of the last one sent is not sent; one that failed
//!   moves nothing and is retried after a backoff. A first render that
//!   failed ends the stream: there is no page to keep current, and the
//!   request is told to ask again (`retry_now`), as a refusal is.
//! - `send_end`: the bytes of a page or a heartbeat are all sent.
//! - `heartbeat_next`, `heartbeat_start`: a stream quiet for
//!   `live_heartbeat_ms` is sent a comment.
//! - `expired_next`: a stream that has lived its time, for the server
//!   to end.
//! - `close`: the stream ended, from either side. Its place is free at
//!   once, unless its render is in flight: then it is `ending` until
//!   that render ends, so that its place, and the one re-render in
//!   flight, are held exactly as long as the sidecar is busy with it.
//! - `visitor_streams`: a visitor's streams, for a session change.
//!
//! The rules of admission (`next`):
//!
//! - One re-render in flight for the whole server.
//! - A stream is due when a table it read was written after the counter
//!   it holds. The machine sees that a stream is due when it is asked
//!   (`next`, which the server calls every tick), and counts how long it
//!   has been due from then: the commit path scans no streams, and the
//!   storage keeps no time of a commit.
//! - Not while its own send is in progress, nor within
//!   `live_render_gap_ms` of its last render's end, nor within its
//!   backoff after failures.
//! - Round robin over the places, from the one after the stream
//!   re-rendered last.
//! - While a connection waits for a pipeline slot, only a stream due
//!   for more than `live_overdue_ms`.
//!
//! Time is the server's tick, a `u32` that wraps. As in `cron.zig`, no
//! two ticks are ever compared: every duration is a countdown or a count
//! of ticks moved on by the ticks elapsed between two calls (`advance`),
//! which are far below half the range.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const storage = @import("storage.zig");

const TableSet = storage.TableSet;
const Commits = storage.Commits;

const streams_max = constants.live_streams_max;

pub const Streams = struct {
    entries: [streams_max]Entry,
    /// The stream whose re-render is in flight. One for the server.
    rerender: ?u8,
    /// Where the next search for a stream to re-render starts: the
    /// place after the stream re-rendered last (round robin).
    cursor: u8,
    refusals: Refusals,
    /// The tick of the last call: what the next call's elapsed ticks
    /// are counted from.
    tick_last: u32,

    pub const State = enum { free, open, ending };

    pub const Entry = struct {
        state: State,
        /// Who opened it: the visitor of its cookie. Never zero.
        visitor: u128,
        /// The tables its last render read, of those that ended with a
        /// page. None before its first render ended.
        reads: TableSet,
        /// The commit counter when that render was dispatched: the
        /// stream is due when a table in `reads` was written after it.
        counter: u64,
        /// While `rendering`: the commit counter when this render was
        /// dispatched, kept as `counter` if it ends with a page.
        counter_dispatched: u64,
        /// The checksum of the last page sent, as the server computed
        /// it. Holds once `rendered`.
        checksum: u128,
        /// Its first render ended with a page, which was sent. Before
        /// that, the stream waits for or runs its first render, the
        /// request that opened it.
        rendered: bool,
        /// A render of it is in flight.
        rendering: bool,
        /// Bytes of it are being sent: a page or a heartbeat.
        sending: bool,
        /// `next` saw it due. Cleared when a render ends with a page.
        due: bool,
        /// While `due`: the ticks it has been due, saturating.
        due_ticks: u32,
        /// The ticks before it may be rendered again: the gap after its
        /// last render ended, or the backoff after one that failed.
        wait_ticks: u32,
        /// Re-renders in a row that failed.
        failures: u32,
        /// The ticks left of its lifetime.
        life_ticks: u32,
        /// Once `rendered`: the ticks since its last send ended, not
        /// counted while one is in progress.
        quiet_ticks: u32,
    };

    /// What `open` answers.
    pub const Open = union(enum) {
        /// The place taken: the stream's index.
        stream: u8,
        /// No place: the retry to tell the browser, in milliseconds.
        refused: u32,
    };

    /// How a render ended, as the server tells it.
    pub const Rendered = union(enum) {
        /// A page: the tables its statements read, and the checksum of
        /// the event's bytes.
        page: struct { reads: TableSet, checksum: u128 },
        /// Nothing to send: the handler threw, the sidecar was killed,
        /// the time limit passed, the page was over its limit, or the
        /// answer changed the session.
        failed,
    };

    /// What the server does after a render ended.
    pub const RenderEnd = enum {
        /// Send the page: the stream's send is in progress now.
        send,
        /// The page is the last one sent: send nothing.
        unchanged,
        /// Send nothing; the stream is tried again after its backoff.
        failed,
        /// The stream is gone, its place free: it ended while the render
        /// was in flight, or its first render failed.
        closed,
    };

    /// A visitor's open streams, in place order. Closing the one just
    /// named while iterating is allowed.
    pub const VisitorStreams = struct {
        streams: *const Streams,
        visitor: u128,
        index: u8,

        pub fn next(iterator: *VisitorStreams) ?u8 {
            assert(iterator.index <= streams_max);
            while (iterator.index < streams_max) {
                const stream = iterator.index;
                iterator.index += 1;
                const entry = &iterator.streams.entries[stream];
                if (entry.state != .open) continue;
                if (entry.visitor == iterator.visitor) return stream;
            }
            return null;
        }
    };

    const entry_free: Entry = .{
        .state = .free,
        .visitor = 0,
        .reads = 0,
        .counter = 0,
        .counter_dispatched = 0,
        .checksum = 0,
        .rendered = false,
        .rendering = false,
        .sending = false,
        .due = false,
        .due_ticks = 0,
        .wait_ticks = 0,
        .failures = 0,
        .life_ticks = 0,
        .quiet_ticks = 0,
    };

    /// No streams, at `tick`.
    pub fn init(streams: *Streams, tick: u32) void {
        streams.* = .{
            .entries = .{entry_free} ** streams_max,
            .rerender = null,
            .cursor = 0,
            .refusals = .{
                .buckets = .{0} ** Refusals.bucket_count,
                .newest = 0,
                .newest_ticks = 0,
            },
            .tick_last = tick,
        };
        streams.invariants();
    }

    /// Count the ticks since the last call into every countdown and
    /// count. The server calls it every tick, so that a long time with
    /// nothing else asked never adds up to half the range of the
    /// counter; every other call calls it first.
    pub fn advance(streams: *Streams, tick: u32) void {
        const elapsed = tick -% streams.tick_last;
        // Ticks only move forward, and each call is at most a few ticks
        // after the last. Far below half the range: a tick before the
        // last would read as nearly all of it.
        assert(elapsed < 1 << 31);
        streams.tick_last = tick;
        if (elapsed == 0) return;
        streams.refusals.advance(elapsed);
        for (&streams.entries) |*entry| {
            if (entry.state == .free) continue;
            entry.life_ticks -|= elapsed;
            entry.wait_ticks -|= elapsed;
            if (entry.due) entry.due_ticks +|= elapsed;
            if (entry.rendered and !entry.sending) entry.quiet_ticks +|= elapsed;
        }
    }

    /// A stream request from `visitor`: its place, or the retry it is
    /// told. `random` is uniformly random: it spreads the lifetime of
    /// a stream, or the retry of a refusal.
    pub fn open(streams: *Streams, tick: u32, visitor: u128, random: u64) Open {
        assert(visitor != 0);
        streams.advance(tick);
        var taken: u32 = 0;
        var taken_visitor: u32 = 0;
        var free: ?u8 = null;
        for (&streams.entries, 0..) |*entry, index| {
            if (entry.state == .free) {
                if (free == null) free = @intCast(index);
            } else {
                taken += 1;
                if (entry.visitor == visitor) taken_visitor += 1;
            }
        }
        assert((free == null) == (taken == streams_max));
        assert(taken_visitor <= constants.live_streams_per_visitor_max);
        if (taken < streams_max) {
            if (taken_visitor < constants.live_streams_per_visitor_max) {
                const stream = free.?;
                streams.entries[stream] = entry_free;
                streams.entries[stream].state = .open;
                streams.entries[stream].visitor = visitor;
                streams.entries[stream].life_ticks =
                    spread(constants.live_lifetime_ticks, random);
                if (constants.verify) streams.invariants();
                return .{ .stream = stream };
            }
        }
        streams.refusals.add();
        const retry = retry_ms(streams.refusals.count(), random);
        assert(retry >= spread_min(constants.live_retry_min_ms));
        assert(retry <= spread_max(constants.live_retry_max_ms));
        return .{ .refused = retry };
    }

    /// The retry told a stream request that took a place and could not
    /// be given its first page (its first render failed, or its stream
    /// was ended before that page was sent): what a refusal now would
    /// be told, the refusals of the window and one more, but not counted
    /// as one. Ours, not a rule of a refusal: such a request was let in,
    /// and a failing sidecar must not lengthen the waits of the requests
    /// refused for no place. `random` spreads it, as a refusal's.
    pub fn retry_now(streams: *Streams, tick: u32, random: u64) u32 {
        streams.advance(tick);
        const refusals = streams.refusals.count();
        const retry = retry_ms(refusals + 1, random);
        assert(retry >= spread_min(constants.live_retry_min_ms));
        assert(retry <= spread_max(constants.live_retry_max_ms));
        // Pair: nothing was counted.
        assert(streams.refusals.count() == refusals);
        return retry;
    }

    /// The stream ended, from either side: the server's (lifetime, a
    /// session change) or the browser's. Not called for a stream
    /// already ending; a send in progress is the connection's to
    /// finish, and `send_end` is not called for it.
    pub fn close(streams: *Streams, stream: u8, tick: u32) void {
        assert(stream < streams_max);
        streams.advance(tick);
        const entry = &streams.entries[stream];
        assert(entry.state == .open);
        if (entry.rendering) {
            assert(!entry.sending);
            // The render runs on: its place, and the re-render in
            // flight if it is one, are held until it ends.
            entry.state = .ending;
        } else {
            entry.* = entry_free;
        }
        if (constants.verify) streams.invariants();
    }

    /// A render of `stream` is dispatched: its first, the request that
    /// opened it, or the re-render `next` named. The commit counter now
    /// is what the stream will hold if the render ends with a page:
    /// every write it may have missed came after it.
    pub fn render_start(streams: *Streams, stream: u8, tick: u32, commits: *const Commits) void {
        assert(stream < streams_max);
        streams.advance(tick);
        const entry = &streams.entries[stream];
        assert(entry.state == .open);
        assert(!entry.rendering);
        assert(!entry.sending);
        assert(commits.counter >= entry.counter);
        if (entry.rendered) {
            // A re-render: the one `next` named, and no other.
            assert(streams.rerender == null);
            assert(entry.due);
            assert(entry.wait_ticks == 0);
            if (constants.verify) assert(due_check(entry, commits));
            streams.rerender = stream;
            streams.cursor = @intCast((@as(u32, stream) + 1) % streams_max);
        } else {
            // The first: it read nothing yet, and needs no admission.
            assert(entry.reads == 0);
            assert(!entry.due);
            assert(entry.failures == 0);
        }
        entry.rendering = true;
        entry.counter_dispatched = commits.counter;
        if (constants.verify) streams.invariants();
    }

    /// The render of `stream` in flight ended. Says what the server
    /// does with it.
    pub fn render_end(streams: *Streams, stream: u8, tick: u32, rendered: Rendered) RenderEnd {
        assert(stream < streams_max);
        streams.advance(tick);
        const entry = &streams.entries[stream];
        assert(entry.state != .free);
        assert(entry.rendering);
        assert(!entry.sending);
        assert(entry.counter_dispatched >= entry.counter);
        const rerender = entry.rendered;
        if (rerender) {
            assert(streams.rerender.? == stream);
            streams.rerender = null;
        } else {
            assert(streams.rerender != stream);
        }
        entry.rendering = false;
        defer if (constants.verify) streams.invariants();

        if (entry.state == .ending) {
            entry.* = entry_free;
            return .closed;
        }
        switch (rendered) {
            .failed => {
                if (!rerender) {
                    entry.* = entry_free;
                    return .closed;
                }
                // Nothing moves: the stream is as due as it was, from
                // as long ago.
                entry.failures +|= 1;
                entry.wait_ticks = backoff_ticks(entry.failures);
                return .failed;
            },
            .page => |page| {
                const unchanged = rerender and entry.checksum == page.checksum;
                entry.reads = page.reads;
                entry.counter = entry.counter_dispatched;
                entry.checksum = page.checksum;
                entry.rendered = true;
                entry.due = false;
                entry.due_ticks = 0;
                entry.failures = 0;
                entry.wait_ticks = constants.live_render_gap_ticks;
                if (unchanged) return .unchanged;
                entry.sending = true;
                return .send;
            },
        }
    }

    /// The send in progress on `stream` ended: its bytes are all sent.
    pub fn send_end(streams: *Streams, stream: u8, tick: u32) void {
        assert(stream < streams_max);
        streams.advance(tick);
        const entry = &streams.entries[stream];
        assert(entry.state == .open);
        assert(entry.rendered);
        assert(entry.sending);
        assert(!entry.rendering);
        entry.sending = false;
        entry.quiet_ticks = 0;
    }

    /// The stream to re-render now, or null: none is due and free to be,
    /// or a re-render is in flight. `connection_waiting`: a connection
    /// waits for a pipeline slot (one waiting for the mutation turn
    /// does not count). Also sees which streams have become due: the
    /// server asks every tick, so that how long one has been due is
    /// counted from the tick it was.
    pub fn next(
        streams: *Streams,
        tick: u32,
        commits: *const Commits,
        connection_waiting: bool,
    ) ?u8 {
        streams.advance(tick);
        for (&streams.entries) |*entry| {
            if (entry.state != .open) continue;
            if (!entry.rendered) continue;
            assert(commits.counter >= entry.counter);
            if (entry.due) {
                // Due stays due until a render ends with a page: the
                // counters only grow.
                if (constants.verify) assert(due_check(entry, commits));
            } else if (due_check(entry, commits)) {
                entry.due = true;
                entry.due_ticks = 0;
            }
        }
        if (streams.rerender != null) return null;
        for (0..streams_max) |offset| {
            const stream: u8 = @intCast((streams.cursor + offset) % streams_max);
            if (eligible(&streams.entries[stream], connection_waiting)) return stream;
        }
        return null;
    }

    /// A stream quiet for the heartbeat's period, with no render in
    /// flight (a page may be about to be sent), or null. The first in
    /// place order: each heartbeat started makes its stream quiet no
    /// more, so asking until null visits them all.
    pub fn heartbeat_next(streams: *Streams, tick: u32) ?u8 {
        streams.advance(tick);
        for (&streams.entries, 0..) |*entry, stream| {
            if (entry.state != .open) continue;
            if (!entry.rendered) continue;
            if (entry.sending) continue;
            if (entry.rendering) continue;
            if (entry.quiet_ticks >= constants.live_heartbeat_ticks) return @intCast(stream);
        }
        return null;
    }

    /// The heartbeat of `stream`, the one `heartbeat_next` named, is
    /// being sent.
    pub fn heartbeat_start(streams: *Streams, stream: u8, tick: u32) void {
        assert(stream < streams_max);
        streams.advance(tick);
        const entry = &streams.entries[stream];
        assert(entry.state == .open);
        assert(entry.rendered);
        assert(!entry.sending);
        assert(!entry.rendering);
        assert(entry.quiet_ticks >= constants.live_heartbeat_ticks);
        entry.sending = true;
    }

    /// A stream that has lived its time, or null. The first in place
    /// order: the server ends it (`close`), so asking until null visits
    /// them all.
    pub fn expired_next(streams: *Streams, tick: u32) ?u8 {
        streams.advance(tick);
        for (&streams.entries, 0..) |*entry, stream| {
            if (entry.state != .open) continue;
            if (entry.life_ticks == 0) return @intCast(stream);
        }
        return null;
    }

    /// The open streams of `visitor`: a session change committed for it
    /// ends them all.
    pub fn visitor_streams(streams: *const Streams, visitor: u128) VisitorStreams {
        assert(visitor != 0);
        return .{ .streams = streams, .visitor = visitor, .index = 0 };
    }

    pub fn invariants(streams: *const Streams) void {
        assert(streams.cursor < streams_max);
        streams.refusals.invariants();
        var rerender_count: u32 = 0;
        for (&streams.entries, 0..) |*entry, stream| {
            if (entry.state == .free) {
                assert(std.meta.eql(entry.*, entry_free));
                continue;
            }
            assert(entry.visitor != 0);
            assert(!(entry.rendering and entry.sending));
            assert(entry.life_ticks <= spread_max(constants.live_lifetime_ticks));
            assert(entry.wait_ticks <= constants.live_backoff_max_ticks);
            if (entry.state == .ending) assert(entry.rendering);
            if (entry.rendering) assert(entry.counter_dispatched >= entry.counter);
            if (!entry.due) assert(entry.due_ticks == 0);
            if (entry.due) assert(entry.rendered);
            if (entry.failures > 0) assert(entry.rendered);
            if (!entry.rendered) {
                assert(entry.reads == 0);
                assert(entry.counter == 0);
                assert(!entry.sending);
                assert(entry.quiet_ticks == 0);
            }
            if (entry.rendering and entry.rendered) {
                assert(streams.rerender.? == stream);
                rerender_count += 1;
            }
            var visitor_count: u32 = 0;
            for (&streams.entries) |*other| {
                if (other.state == .free) continue;
                if (other.visitor == entry.visitor) visitor_count += 1;
            }
            assert(visitor_count <= constants.live_streams_per_visitor_max);
        }
        assert(rerender_count <= 1);
        assert((rerender_count == 1) == (streams.rerender != null));
    }

    /// A table the stream read was written after the counter it holds.
    fn due_check(entry: *const Entry, commits: *const Commits) bool {
        assert(entry.rendered);
        assert(commits.counter >= entry.counter);
        var rest = entry.reads;
        while (rest != 0) : (rest &= rest - 1) {
            if (commits.written_at[@ctz(rest)] > entry.counter) return true;
        }
        return false;
    }

    /// The stream may be re-rendered now.
    fn eligible(entry: *const Entry, connection_waiting: bool) bool {
        if (entry.state != .open) return false;
        if (!entry.due) return false;
        assert(entry.rendered);
        if (entry.rendering) return false;
        if (entry.sending) return false;
        if (entry.wait_ticks > 0) return false;
        if (connection_waiting) return entry.due_ticks > constants.live_overdue_ticks;
        return true;
    }
};

/// The stream requests refused, counted by time: how many in the last
/// `live_refusal_window_ms`, for the retry. Why buckets: the retry
/// needs the count only to a bucket's precision (`constants.zig`,
/// `live_refusal_bucket_ms`). The exact count costs more: a counter per
/// tick of the window (500), or the time of each refusal up to the most
/// that changes the retry (1,200), against 11 counters here, each
/// refusal one add and each call at most 11 steps. The count covers the
/// newest bucket, begun `newest_ticks` ago, and the ones before it
/// filling the window: every refusal of the last 5 s, and some of the
/// 0.5 s before, never more. Saturating: past 65,535 in one bucket the
/// retry is at its most long before.
const Refusals = struct {
    buckets: [bucket_count]u16,
    /// The bucket refusals are counted into now.
    newest: u8,
    /// The ticks since the newest bucket began.
    newest_ticks: u32,

    const bucket_count = constants.live_refusal_window_ms / constants.live_refusal_bucket_ms + 1;
    const bucket_ticks = constants.live_refusal_bucket_ticks;

    comptime {
        assert(bucket_count >= 2);
        assert(bucket_count <= std.math.maxInt(u8));
    }

    fn advance(refusals: *Refusals, elapsed: u32) void {
        assert(refusals.newest_ticks < bucket_ticks);
        const ticks = refusals.newest_ticks + elapsed;
        const shifts = ticks / bucket_ticks;
        refusals.newest_ticks = ticks % bucket_ticks;
        if (shifts >= bucket_count) {
            @memset(&refusals.buckets, 0);
            return;
        }
        for (0..shifts) |_| {
            refusals.newest = @intCast((refusals.newest + 1) % bucket_count);
            refusals.buckets[refusals.newest] = 0;
        }
    }

    fn add(refusals: *Refusals) void {
        assert(refusals.newest < bucket_count);
        refusals.buckets[refusals.newest] +|= 1;
    }

    fn count(refusals: *const Refusals) u32 {
        var total: u32 = 0;
        for (refusals.buckets) |bucket| total += bucket;
        assert(total <= bucket_count * std.math.maxInt(u16));
        return total;
    }

    fn invariants(refusals: *const Refusals) void {
        assert(refusals.newest < bucket_count);
        assert(refusals.newest_ticks < bucket_ticks);
    }
};

/// The retry told for a refusal, the `refusals`-th of the window: 50 ms
/// each, at least 5 s, at most 60 s, spread.
fn retry_ms(refusals: u32, random: u64) u32 {
    assert(refusals >= 1);
    // Past this many, the most: and no overflow.
    const counted_max = constants.live_retry_max_ms / constants.live_retry_per_refusal_ms;
    const counted = @min(refusals, counted_max);
    const base = std.math.clamp(
        counted * constants.live_retry_per_refusal_ms,
        constants.live_retry_min_ms,
        constants.live_retry_max_ms,
    );
    return spread(base, random);
}

/// The wait after the `failures`-th re-render in a row that failed: the
/// least backoff, doubled per failure after the first, up to the most.
fn backoff_ticks(failures: u32) u32 {
    assert(failures >= 1);
    const doublings = failures - 1;
    const most: u64 = constants.live_backoff_max_ticks;
    // Past 31 doublings any least backoff is past the most.
    const wait: u64 = if (doublings > 31)
        most
    else
        @min(most, @as(u64, constants.live_backoff_min_ticks) << @intCast(doublings));
    assert(wait >= constants.live_backoff_min_ticks);
    assert(wait <= most);
    return @intCast(wait);
}

/// `value` moved up to `live_spread_percent` either way, by `random`.
fn spread(value: u32, random: u64) u32 {
    const width = @as(u64, value) * constants.live_spread_percent / 100;
    const result = value - width + random % (2 * width + 1);
    assert(result >= spread_min(value));
    assert(result <= spread_max(value));
    return @intCast(result);
}

fn spread_min(value: u32) u32 {
    return value - value * constants.live_spread_percent / 100;
}

fn spread_max(value: u32) u32 {
    return value + value * constants.live_spread_percent / 100;
}

// =====================================================================
// Tests. Every rule of the module's doc comment, without a server.
// =====================================================================

const testing = std.testing;
const second_ticks: u32 = 1_000 / constants.tick_ms;

const visitor_a: u128 = 0xa;
const visitor_b: u128 = 0xb;

/// One table, numbered 0, written by each `write`.
const table: TableSet = 1 << 0;

fn test_open(streams: *Streams, tick: u32, visitor: u128) u8 {
    return streams.open(tick, visitor, 0).stream;
}

/// Open a stream and run its first render, which reads `table`; its page
/// is sent.
fn test_open_rendered(streams: *Streams, tick: u32, commits: *const Commits, visitor: u128) u8 {
    const stream = test_open(streams, tick, visitor);
    streams.render_start(stream, tick, commits);
    const ended = streams.render_end(stream, tick, .{ .page = .{ .reads = table, .checksum = 1 } });
    assert(ended == .send);
    streams.send_end(stream, tick);
    return stream;
}

test "live: places, per visitor and in all" {
    var streams: Streams = undefined;
    streams.init(0);
    for (0..constants.live_streams_per_visitor_max) |_| _ = test_open(&streams, 0, visitor_a);
    try testing.expect(streams.open(0, visitor_a, 0) == .refused);
    // Another visitor still has places.
    _ = test_open(&streams, 0, visitor_b);
    // Closing one frees it for its visitor.
    streams.close(0, 0);
    try testing.expectEqual(@as(u8, 0), test_open(&streams, 0, visitor_a));

    var visitor: u128 = 0x100;
    while (streams.open(0, visitor, 0) == .stream) visitor += 1;
    var taken: u32 = 0;
    for (streams.entries) |entry| taken += @intFromBool(entry.state != .free);
    try testing.expectEqual(@as(u32, streams_max), taken);
    streams.invariants();
}

test "live: the retry grows with refusals in the window, within its bounds" {
    var streams: Streams = undefined;
    streams.init(0);
    for (0..constants.live_streams_per_visitor_max) |_| _ = test_open(&streams, 0, visitor_a);
    // Random zero: the least of the spread.
    const first = streams.open(0, visitor_a, 0).refused;
    try testing.expectEqual(spread_min(constants.live_retry_min_ms), first);
    // 200 refusals: 10 s, spread to 8 s..12 s.
    for (0..198) |_| _ = streams.open(0, visitor_a, 0);
    try testing.expectEqual(@as(u32, 8_000), streams.open(0, visitor_a, 0).refused);
    // 201: 10.05 s, its most by the spread's widest random.
    try testing.expectEqual(@as(u32, 12_060), streams.open(0, visitor_a, 2 * 2_010).refused);
    // Past the window, the count starts again.
    const later = 6 * second_ticks;
    try testing.expectEqual(@as(u32, 5_000), streams.open(later, visitor_a, 1_000).refused);
    // The most, however many.
    for (0..5_000) |_| _ = streams.open(later, visitor_a, 0);
    const most = streams.open(later, visitor_a, std.math.maxInt(u64)).refused;
    try testing.expect(most <= spread_max(constants.live_retry_max_ms));
    try testing.expect(most >= spread_min(constants.live_retry_max_ms));
}

test "live: the retry after a first page not given is a refusal's now, not counted as one" {
    var streams: Streams = undefined;
    streams.init(0);
    // No refusals: the least, spread.
    try testing.expectEqual(spread_min(constants.live_retry_min_ms), streams.retry_now(0, 0));
    try testing.expectEqual(@as(u32, 5_000), streams.retry_now(0, 1_000));
    // Asked many times, it does not grow: none is counted.
    for (0..5_000) |_| _ = streams.retry_now(0, 0);
    try testing.expectEqual(@as(u32, 5_000), streams.retry_now(0, 1_000));
    // A refusal after it is told what the first of the window is.
    for (0..constants.live_streams_per_visitor_max) |_| _ = test_open(&streams, 0, visitor_a);
    try testing.expectEqual(@as(u32, 5_000), streams.open(0, visitor_a, 1_000).refused);
    // 200 refusals in the window: the retry now is the 201st's.
    for (0..199) |_| _ = streams.open(0, visitor_a, 0);
    try testing.expectEqual(@as(u32, 12_060), streams.retry_now(0, 2 * 2_010));
    try testing.expectEqual(@as(u32, 12_060), streams.open(0, visitor_a, 2 * 2_010).refused);
}

test "live: due when a table read is written after the counter held" {
    var streams: Streams = undefined;
    streams.init(0);
    var commits: Commits = .{};
    commits.commit(table);
    const stream = test_open_rendered(&streams, 0, &commits, visitor_a);
    const gap = constants.live_render_gap_ticks;
    // Written before the render was dispatched: not due.
    try testing.expectEqual(@as(?u8, null), streams.next(gap, &commits, false));
    // Another table: not due.
    commits.commit(1 << 5);
    try testing.expectEqual(@as(?u8, null), streams.next(gap, &commits, false));
    commits.commit(table | 1 << 5);
    try testing.expectEqual(@as(?u8, stream), streams.next(gap, &commits, false));
    // One re-render in flight.
    streams.render_start(stream, gap, &commits);
    try testing.expectEqual(@as(?u8, null), streams.next(gap, &commits, false));
    // A write during the render: due again when it ends.
    commits.commit(table);
    const page: Streams.Rendered = .{ .page = .{ .reads = table, .checksum = 1 } };
    try testing.expectEqual(Streams.RenderEnd.unchanged, streams.render_end(stream, gap, page));
    // Not within the gap.
    try testing.expectEqual(@as(?u8, null), streams.next(2 * gap - 1, &commits, false));
    try testing.expectEqual(@as(?u8, stream), streams.next(2 * gap, &commits, false));
}

test "live: a failed re-render backs off, doubling to the most" {
    var streams: Streams = undefined;
    streams.init(0);
    var commits: Commits = .{};
    const stream = test_open_rendered(&streams, 0, &commits, visitor_a);
    commits.commit(table);
    var tick: u32 = constants.live_render_gap_ticks;
    var expected = constants.live_backoff_min_ticks;
    for (0..12) |_| {
        try testing.expectEqual(@as(?u8, stream), streams.next(tick, &commits, false));
        streams.render_start(stream, tick, &commits);
        const ended = streams.render_end(stream, tick, .failed);
        try testing.expectEqual(Streams.RenderEnd.failed, ended);
        try testing.expectEqual(@as(?u8, null), streams.next(tick + expected - 1, &commits, false));
        tick += expected;
        expected = @min(2 * expected, constants.live_backoff_max_ticks);
    }
    try testing.expectEqual(constants.live_backoff_max_ticks, expected);
    // Still due, the counter where it was.
    try testing.expectEqual(@as(u64, 0), streams.entries[stream].counter);
    streams.render_start(stream, tick, &commits);
    const page: Streams.Rendered = .{ .page = .{ .reads = table, .checksum = 2 } };
    try testing.expectEqual(Streams.RenderEnd.send, streams.render_end(stream, tick, page));
    try testing.expectEqual(@as(u32, 0), streams.entries[stream].failures);
    try testing.expectEqual(commits.counter, streams.entries[stream].counter);
}

test "live: round robin, and the overdue rule while a connection waits" {
    var streams: Streams = undefined;
    streams.init(0);
    var commits: Commits = .{};
    for (0..3) |index| {
        _ = test_open_rendered(&streams, 0, &commits, visitor_a + index);
    }
    commits.commit(table);
    var tick: u32 = constants.live_render_gap_ticks;
    // A connection waits: none is overdue yet (seen due now).
    try testing.expectEqual(@as(?u8, null), streams.next(tick, &commits, true));
    try testing.expectEqual(@as(?u8, 0), streams.next(tick, &commits, false));
    tick += constants.live_overdue_ticks;
    try testing.expectEqual(@as(?u8, null), streams.next(tick, &commits, true));
    tick += 1;
    // Round robin: each once, then 0 again.
    for ([_]u8{ 0, 1, 2 }) |expected| {
        try testing.expectEqual(@as(?u8, expected), streams.next(tick, &commits, true));
        streams.render_start(expected, tick, &commits);
        const page: Streams.Rendered = .{ .page = .{ .reads = table, .checksum = 1 } };
        _ = streams.render_end(expected, tick, page);
    }
    commits.commit(table);
    tick += constants.live_render_gap_ticks;
    try testing.expectEqual(@as(?u8, 0), streams.next(tick, &commits, false));
}

test "live: a stream ended while rendering holds its place until the render ends" {
    var streams: Streams = undefined;
    streams.init(0);
    var commits: Commits = .{};
    const stream = test_open_rendered(&streams, 0, &commits, visitor_a);
    commits.commit(table);
    const tick = constants.live_render_gap_ticks;
    streams.render_start(streams.next(tick, &commits, false).?, tick, &commits);
    streams.close(stream, tick);
    try testing.expectEqual(Streams.State.ending, streams.entries[stream].state);
    try testing.expectEqual(@as(?u8, null), streams.next(tick, &commits, false));
    const page: Streams.Rendered = .{ .page = .{ .reads = table, .checksum = 9 } };
    try testing.expectEqual(Streams.RenderEnd.closed, streams.render_end(stream, tick, page));
    try testing.expectEqual(Streams.State.free, streams.entries[stream].state);
    try testing.expectEqual(@as(?u8, null), streams.rerender);
    // A first render that failed ends its stream too.
    const second = test_open(&streams, tick, visitor_a);
    streams.render_start(second, tick, &commits);
    try testing.expectEqual(Streams.RenderEnd.closed, streams.render_end(second, tick, .failed));
    try testing.expectEqual(Streams.State.free, streams.entries[second].state);
}

test "live: heartbeat after quiet, expiry after the lifetime, across the wrap" {
    const start: u32 = std.math.maxInt(u32) - 100;
    var streams: Streams = undefined;
    streams.init(start);
    const commits: Commits = .{};
    const stream = test_open_rendered(&streams, start, &commits, visitor_a);
    const beat = start +% constants.live_heartbeat_ticks;
    try testing.expect(beat < start);
    try testing.expectEqual(@as(?u8, null), streams.heartbeat_next(beat -% 1));
    try testing.expectEqual(@as(?u8, stream), streams.heartbeat_next(beat));
    streams.heartbeat_start(stream, beat);
    try testing.expectEqual(@as(?u8, null), streams.heartbeat_next(beat +% 1));
    streams.send_end(stream, beat +% 1);
    // Random zero: the shortest lifetime.
    const life = spread_min(constants.live_lifetime_ticks);
    const last = start +% (life - 1);
    var tick = beat +% 1;
    while (tick != last) {
        tick +%= @min(1_000, last -% tick);
        try testing.expectEqual(@as(?u8, null), streams.expired_next(tick));
    }
    try testing.expectEqual(@as(?u8, stream), streams.expired_next(last +% 1));
}

test "live: a visitor's streams" {
    var streams: Streams = undefined;
    streams.init(0);
    _ = test_open(&streams, 0, visitor_a);
    _ = test_open(&streams, 0, visitor_b);
    _ = test_open(&streams, 0, visitor_a);
    var iterator = streams.visitor_streams(visitor_a);
    var closed: u32 = 0;
    while (iterator.next()) |stream| {
        streams.close(stream, 0);
        closed += 1;
    }
    try testing.expectEqual(@as(u32, 2), closed);
    try testing.expectEqual(Streams.State.open, streams.entries[1].state);
}
