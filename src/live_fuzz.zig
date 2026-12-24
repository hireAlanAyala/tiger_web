//! Live streams fuzzer: the streams' bookkeeping (`framework/live.zig`)
//! against a model of its rules (`docs/internal/decision-live-updates.md`), written
//! the plain way.
//!
//! The model keeps time as absolute ticks in 64 bits: when each stream
//! opened, may be rendered again, was first seen due, last finished a
//! send, and when each refusal was. The machine keeps countdowns and
//! counts moved on by ticks of 32 bits that wrap, and a run starts near
//! the wrap now and then. Where the machine asks the storage's commit
//! counters whether a stream is due, the model is told every commit and
//! keeps, per stream, the tables written since the counter it holds.
//!
//! The monotonic clock a re-render's time is measured on is kept apart,
//! in nanoseconds: it moves on by a little at most steps and by much
//! now and then, independently of the ticks, as the two clocks of a
//! server may.
//!
//! Each step moves time on (not at all, a tick, up to past a lifetime),
//! then does one thing a server does: open a stream for one of a few
//! visitors of one of a few operations, with a cookie naming one of a
//! few users (so the caps are hit, and a session change is crossed),
//! close one, change a visitor's session (ending its streams), commit
//! to random tables, run a first render, ask which stream to re-render
//! and start it or fail to send it, pass the time limit of a render in
//! flight, end a render (a page, the same page, a failure answered, or
//! one cut short), end a send, send a heartbeat, end a stream that has
//! lived its time or whose send is overdue, and turn on or off a
//! connection waiting for a slot. After every step the machine's state
//! must be the model's. Checked besides:
//!
//! - Places: a request is refused exactly when the caps are full, and
//!   its retry is within what the refusals of the window allow. A
//!   request whose first render ended without a page is told the retry
//!   of one refusal more (`retry_now`), and no refusal is counted.
//! - A request for an operation paused is refused, told at least what
//!   is left of the pause (up to the most a retry is), and not counted;
//!   one whose cookie names a user other than the one a session change
//!   of the last 5 s set is refused, and not counted. A pause starts at
//!   a time limit, doubles with each, and ends at a page.
//! - `next`: one re-render in flight at most; none within three times
//!   the last answered re-render's time of its answer; the stream named
//!   may be re-rendered now (due, not sending, past its gap or backoff,
//!   its operation not paused, and overdue while a connection waits);
//!   one is named whenever one may be; and round robin: while a stream
//!   may be re-rendered, no other is started twice before it.
//! - Failures: a re-render's failure (not a time limit) backs off; the
//!   eighth in a row ends the stream.
//! - Heartbeats, expiry, sends overdue: named when due, never before.
//! - Quiet: with no more writes and renders that succeed, every stream
//!   ends up holding a counter past the last write to each table it
//!   read, within a bounded time.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("framework/constants.zig");
const live = @import("framework/live.zig");
const storage = @import("framework/storage.zig");
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const PRNG = @import("stdx").PRNG;

const log = std.log.scoped(.fuzz);

/// A few operations: a pause is one operation's.
const operations_count = 3;
const Streams = live.StreamsType(operations_count);
const TableSet = storage.TableSet;
const streams_max = constants.live_streams_max;
const tick_ns = constants.tick_ms * std.time.ns_per_ms;
/// The users a request's cookie names, and a session change sets.
const users_count = 3;

/// The streams the machine could have, apart from it.
const Model = struct {
    streams: [streams_max]Stream,
    rerender: ?u8,
    /// Commits so far: what the machine's counter must be.
    counter: u64,
    /// The newest refusals' ticks, a ring. Only counts up to the most
    /// that changes the retry matter, and one more.
    refusals: [refusal_ring_size]u64,
    refusals_count: u64,
    /// While a re-render is in flight: the monotonic time it started.
    rerender_dispatched_ns: u64,
    /// No re-render starts before this monotonic time.
    rerender_after_ns: u64,
    pauses: [operations_count]Pause,
    /// Every session change, the newest `live_session_changes_max` in a
    /// ring.
    sessions: [constants.live_session_changes_max]Session,
    sessions_count: u64,

    const Pause = struct { time_limits: u32, end: u64 };
    const Session = struct { visitor: u128, user: u128, at: u64 };

    const refusal_ring_size = constants.live_retry_max_ms / constants.live_retry_per_refusal_ms + 1;

    const Stream = struct {
        state: Streams.State,
        visitor: u128,
        operation: u16,
        /// Its render in flight passed the time limit.
        time_limited: bool,
        /// While `sending`: the tick the send began.
        send_started: u64,
        opened_at: u64,
        /// The tick its lifetime ends, as the machine set it at open.
        life_end: u64,
        rendered: bool,
        rendering: bool,
        sending: bool,
        reads: TableSet,
        /// The commits the stream holds, and those at its render's
        /// dispatch while one is in flight.
        counter_held: u64,
        counter_dispatch: u64,
        /// Tables written since the counter it holds; since dispatch.
        dirty: TableSet,
        dirty_dispatch: TableSet,
        checksum: u128,
        failures: u32,
        /// The tick from which it may be rendered again.
        render_after: u64,
        /// The tick `next` first saw it due.
        due_since: ?u64,
        last_send_end: u64,
        /// Streams started while this one could have been, since it last
        /// could not be or was started: one started twice is unfair.
        passed: u64,
        /// The stream of its key it replaces once its first page is
        /// sent, and its pair (`Streams.Entry.replaces`).
        replaces: ?u8,
        replaced_by: ?u8,
    };

    const stream_free: Stream = .{
        .state = .free,
        .visitor = 0,
        .operation = 0,
        .time_limited = false,
        .send_started = 0,
        .opened_at = 0,
        .life_end = 0,
        .rendered = false,
        .rendering = false,
        .sending = false,
        .reads = 0,
        .counter_held = 0,
        .counter_dispatch = 0,
        .dirty = 0,
        .dirty_dispatch = 0,
        .checksum = 0,
        .failures = 0,
        .render_after = 0,
        .due_since = null,
        .last_send_end = 0,
        .passed = 0,
        .replaces = null,
        .replaced_by = null,
    };

    /// `index` stops being one of a replacing pair (`Streams.pair_release`).
    fn pair_release(model: *Model, index: u8) void {
        const stream = &model.streams[index];
        if (stream.replaces) |old| {
            assert(model.streams[old].replaced_by.? == index);
            model.streams[old].replaced_by = null;
            stream.replaces = null;
        }
        if (stream.replaced_by) |new| {
            assert(model.streams[new].replaces.? == index);
            model.streams[new].replaces = null;
            stream.replaced_by = null;
        }
    }

    fn due(stream: *const Stream) bool {
        return stream.rendered and stream.dirty & stream.reads != 0;
    }

    fn eligible(model: *const Model, stream: *const Stream, now: u64, waiting: bool) bool {
        if (stream.state != .open) return false;
        if (!due(stream)) return false;
        if (stream.rendering or stream.sending) return false;
        if (now < stream.render_after) return false;
        if (now < model.pauses[stream.operation].end) return false;
        if (waiting) return now - stream.due_since.? > constants.live_overdue_ticks;
        return true;
    }

    /// The wait after the `count`-th in a row: no loop.
    fn doubled(count: u32, min: u64, max: u64) u64 {
        assert(count >= 1);
        if (count > 20) return max;
        return @min(max, min * std.math.pow(u64, 2, count - 1));
    }

    fn backoff(failures: u32) u64 {
        return doubled(
            failures,
            constants.live_backoff_min_ticks,
            constants.live_backoff_max_ticks,
        );
    }

    /// The user `visitor` has since a session change of the window, if
    /// any: the newest of those kept.
    fn session_user(model: *const Model, visitor: u128, now: u64) ?u128 {
        const kept = @min(model.sessions_count, model.sessions.len);
        var user: ?u128 = null;
        var newest_at: ?u64 = null;
        // The ring's order is lost here; the times are not, and a later
        // change in the same tick is the later in the ring.
        for (0..kept) |age| {
            // Oldest first.
            const index = (model.sessions_count - kept + age) % model.sessions.len;
            const session = &model.sessions[index];
            if (session.visitor != visitor) continue;
            if (now - session.at >= constants.live_session_window_ticks) continue;
            if (newest_at) |at| assert(session.at >= at);
            newest_at = session.at;
            user = session.user;
        }
        return user;
    }

    /// The retry's bounds for the refusals in the window, as the model
    /// counts them: those surely counted, at most 5 s old, and those
    /// that may be, under 5.5 s old (one bucket more); and `uncounted`
    /// more, now: the request told to ask again after its first page
    /// was not given (`Streams.retry_now`) is reckoned as one.
    fn retry_bounds(model: *const Model, now: u64, uncounted: u32) struct { min: u32, max: u32 } {
        assert(uncounted <= 1);
        const window = constants.live_refusal_window_ms / constants.tick_ms;
        const bucket = constants.live_refusal_bucket_ticks;
        var surely: u32 = uncounted;
        var maybe: u32 = uncounted;
        const held = @min(model.refusals_count, refusal_ring_size);
        for (model.refusals[0..held]) |at| {
            if (now - at <= window) surely += 1;
            if (now - at < window + bucket) maybe += 1;
        }
        return .{ .min = retry_base(surely) * 4 / 5, .max = retry_base(maybe) * 6 / 5 };
    }

    /// The bounds of the retry told a request for an operation paused
    /// `left` ticks more: what is left, spread up and capped at the most a
    /// retry is, and never less than a refusal now would be told.
    fn pause_retry_bounds(model: *const Model, now: u64, left: u64) struct { min: u32, max: u32 } {
        const left_ms = left * constants.tick_ms;
        const retry = model.retry_bounds(now, 1);
        const later_min = @min(left_ms, constants.live_retry_max_ms);
        const later_max = @min(left_ms * 6 / 5, constants.live_retry_max_ms);
        return .{
            .min = @intCast(@max(later_min, retry.min)),
            .max = @intCast(@max(later_max, retry.max)),
        };
    }

    fn retry_base(refusals: u32) u32 {
        const wanted = @as(u64, refusals) * constants.live_retry_per_refusal_ms;
        const bounded = @min(constants.live_retry_max_ms, wanted);
        return @intCast(@max(constants.live_retry_min_ms, bounded));
    }
};

const Stats = struct {
    steps: u64 = 0,
    opens: u64 = 0,
    refused_visitor: u64 = 0,
    refused_all: u64 = 0,
    floods: u64 = 0,
    closed_rendering: u64 = 0,
    first_failed: u64 = 0,
    first_retries: u64 = 0,
    sent: u64 = 0,
    unchanged: u64 = 0,
    failed: u64 = 0,
    backoff_capped: u64 = 0,
    rerenders: u64 = 0,
    rerenders_overdue: u64 = 0,
    fairness_checks: u64 = 0,
    heartbeats: u64 = 0,
    expired: u64 = 0,
    sessions: u64 = 0,
    sessions_dropped: u64 = 0,
    quiet: u64 = 0,
    refused_paused: u64 = 0,
    refused_session: u64 = 0,
    time_limits: u64 = 0,
    pause_capped: u64 = 0,
    pauses_ended_by_page: u64 = 0,
    ended_failing: u64 = 0,
    send_overdue: u64 = 0,
    budget_waits: u64 = 0,
    cut: u64 = 0,
    replaced: u64 = 0,
    replace_admitted: u64 = 0,
    replace_pending_ended: u64 = 0,
    replace_pending_kept: u64 = 0,
    replace_refused: u64 = 0,
    replace_refused_room: u64 = 0,
};

/// What a run is for, beside everything else it does.
const Mode = enum {
    /// Few visitors: one's cap is hit.
    visitors_few,
    /// Many visitors: every place is taken.
    visitors_many,
    /// Every re-render fails, for one visitor's streams, closed only by
    /// their lifetime and their failures: the backoff reaches its most
    /// only after six failures in a row, the eighth ends the stream, and
    /// the streams due take turns.
    failing,
};

const Action = enum {
    open,
    close,
    session,
    commit,
    render_first,
    rerender,
    render_end,
    time_limit,
    send_end,
    heartbeat,
    expire,
    send_overdue,
    waiting,
    flood,
    session_flood,
    /// A request of an open stream's key (the engine's): it replaces
    /// the stream only when it would then be given a place
    /// (`Streams.open_decide`).
    replace,
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    _ = allocator;
    const events_max = args.events_max orelse 100_000;
    var prng = PRNG.from_seed(args.seed);
    var stats: Stats = .{};

    var run_index: u32 = 0;
    while (stats.steps < events_max) : (run_index += 1) {
        // The modes in turn, so that a smoke run of three or four runs
        // has each.
        const mode: Mode = @enumFromInt(run_index % @typeInfo(Mode).@"enum".fields.len);
        var harness: Harness = undefined;
        harness.init(&prng, &stats, mode);
        // Short runs: many sets of weights, each from an empty table.
        harness.run(@min(events_max - stats.steps, prng.range_inclusive(u64, 2_000, 3_000)));
    }
    log.info("live fuzz: steps={d} opens={d} refused_visitor={d} refused_all={d} " ++
        "sent={d} unchanged={d} failed={d} capped={d} rerenders={d} overdue={d} " ++
        "fairness={d} closed_rendering={d} first_failed={d} first_retries={d} heartbeats={d} " ++
        "expired={d} sessions={d} quiet={d} floods={d} refused_paused={d} " ++
        "refused_session={d} time_limits={d} pause_capped={d} pauses_ended={d} " ++
        "ended_failing={d} send_overdue={d} budget_waits={d} cut={d} " ++
        "sessions_dropped={d}", .{
        stats.steps,             stats.opens,            stats.refused_visitor,
        stats.refused_all,       stats.sent,             stats.unchanged,
        stats.failed,            stats.backoff_capped,   stats.rerenders,
        stats.rerenders_overdue, stats.fairness_checks,  stats.closed_rendering,
        stats.first_failed,      stats.first_retries,    stats.heartbeats,
        stats.expired,           stats.sessions,         stats.quiet,
        stats.floods,            stats.refused_paused,   stats.refused_session,
        stats.time_limits,       stats.pause_capped,     stats.pauses_ended_by_page,
        stats.ended_failing,     stats.send_overdue,     stats.budget_waits,
        stats.cut,               stats.sessions_dropped,
    });
    log.info("live fuzz: replaced={d} replace_admitted={d} replace_pending_ended={d} " ++
        "replace_pending_kept={d} replace_refused={d} replace_refused_room={d}", .{
        stats.replaced,
        stats.replace_admitted,
        stats.replace_pending_ended,
        stats.replace_pending_kept,
        stats.replace_refused,
        stats.replace_refused_room,
    });
    if (events_max >= 10_000) {
        // The steps reached what they are for.
        assert(stats.refused_visitor > 0);
        assert(stats.refused_all > 0);
        assert(stats.floods > 0);
        assert(stats.sent > 0);
        assert(stats.unchanged > 0);
        assert(stats.failed > 0);
        assert(stats.backoff_capped > 0);
        assert(stats.rerenders_overdue > 0);
        assert(stats.fairness_checks > 0);
        assert(stats.closed_rendering > 0);
        assert(stats.first_failed > 0);
        assert(stats.first_retries > 0);
        assert(stats.heartbeats > 0);
        assert(stats.expired > 0);
        assert(stats.sessions > 0);
        assert(stats.quiet > 0);
        assert(stats.refused_paused > 0);
        assert(stats.refused_session > 0);
        assert(stats.time_limits > 0);
        assert(stats.send_overdue > 0);
        assert(stats.budget_waits > 0);
        assert(stats.cut > 0);
        assert(stats.replaced > 0);
    }
    if (events_max >= 50_000) {
        // Rarer: eight failures in a row take a minute and a half of
        // backoff, a full list a flood of session changes, and a pause
        // ended by a page a render of the operation already in flight
        // when the pause began, and a request of a stream's key refused
        // (its operation paused, its visitor's session changed or no
        // place) while the stream is open: a run of a smoke's size may
        // not have them.
        assert(stats.ended_failing > 0);
        assert(stats.replace_refused > 0);
        assert(stats.pauses_ended_by_page > 0);
        assert(stats.sessions_dropped > 0);
    }
}

const Harness = struct {
    prng: *PRNG,
    stats: *Stats,
    streams: Streams,
    model: Model,
    commits: storage.Commits,
    now: u64,
    now_ns: u64,
    waiting: bool,
    visitors_count: u32,
    mode: Mode,
    weights: std.enums.EnumFieldStruct(Action, u64, null),

    fn init(harness: *Harness, prng: *PRNG, stats: *Stats, mode: Mode) void {
        // The first tick is near the wrap, now and then: the machine's
        // ticks wrap there, and the model's do not.
        const tick_first: u32 = if (prng.boolean())
            std.math.maxInt(u32) - prng.int_inclusive(u32, 100_000)
        else
            prng.int(u32);
        harness.* = .{
            .prng = prng,
            .stats = stats,
            .streams = undefined,
            .model = .{
                .streams = .{Model.stream_free} ** streams_max,
                .rerender = null,
                .counter = 0,
                .refusals = undefined,
                .refusals_count = 0,
                .rerender_dispatched_ns = 0,
                .rerender_after_ns = 0,
                .pauses = .{Model.Pause{ .time_limits = 0, .end = 0 }} ** operations_count,
                .sessions = undefined,
                .sessions_count = 0,
            },
            .commits = .{},
            .now = tick_first,
            .now_ns = prng.int(u32),
            .waiting = false,
            .visitors_count = switch (mode) {
                .visitors_few => prng.range_inclusive(u32, 1, 8),
                .visitors_many => prng.range_inclusive(u32, 17, 100),
                .failing => 1,
            },
            .mode = mode,
            .weights = .{
                .open = prng.range_inclusive(u64, 5, 30),
                .close = prng.range_inclusive(u64, 0, 5),
                .session = prng.range_inclusive(u64, 1, 3),
                .commit = prng.range_inclusive(u64, 1, 20),
                .render_first = prng.range_inclusive(u64, 1, 20),
                .rerender = prng.range_inclusive(u64, 1, 30),
                .render_end = prng.range_inclusive(u64, 1, 30),
                .time_limit = prng.range_inclusive(u64, 1, 3),
                .send_end = prng.range_inclusive(u64, 1, 30),
                .heartbeat = prng.range_inclusive(u64, 1, 5),
                .expire = prng.range_inclusive(u64, 1, 5),
                .send_overdue = prng.range_inclusive(u64, 1, 5),
                .waiting = prng.range_inclusive(u64, 1, 5),
                .flood = 1,
                .session_flood = prng.int_inclusive(u64, 1),
                // Not in a run for failures: a replacement ends the
                // stream whose failures in a row the run counts.
                .replace = if (mode == .failing) 0 else prng.range_inclusive(u64, 1, 5),
            },
        };
        harness.streams.init(tick_first);
        harness.agree();
    }

    fn tick(harness: *const Harness) u32 {
        return @truncate(harness.now);
    }

    fn run(harness: *Harness, steps: u64) void {
        // Of re-renders: all in a failing run.
        const failure_ratio = if (harness.mode == .failing)
            PRNG.ratio(1, 1)
        else
            PRNG.ratio(harness.prng.int_inclusive(u64, 8), 10);
        switch (harness.mode) {
            .visitors_few => {},
            // Places are taken faster than they are freed.
            .visitors_many => {
                harness.weights.open += 20;
                harness.weights.close = 0;
            },
            // Each due stream fails again as soon as it may.
            .failing => {
                harness.weights.close = 0;
                harness.weights.session = 0;
                harness.weights.session_flood = 0;
                harness.weights.time_limit = 0;
                harness.weights.send_overdue = 0;
                harness.weights.rerender += 20;
                harness.weights.render_end += 20;
            },
        }
        for (0..steps) |_| {
            harness.stats.steps += 1;
            harness.time_move(harness.elapsed());
            harness.streams.advance(harness.tick());
            harness.agree();
            switch (harness.prng.enum_weighted(Action, harness.weights)) {
                .open => harness.step_open(),
                .close => harness.step_close(),
                .session => harness.step_session(),
                .commit => harness.step_commit(),
                .render_first => harness.step_render_first(),
                .rerender => harness.step_next(true),
                .render_end => harness.step_render_end(failure_ratio),
                .time_limit => harness.step_time_limit(),
                .send_end => harness.step_send_end(),
                .heartbeat => harness.step_heartbeat(),
                .expire => harness.step_expire(),
                .send_overdue => harness.step_send_overdue(),
                .waiting => harness.waiting = !harness.waiting,
                .flood => harness.step_flood(),
                .session_flood => harness.step_session_flood(),
                .replace => harness.step_replace(),
            }
            // The server asks every tick: the stream named is not
            // always started.
            harness.step_next(false);
            harness.agree();
            if (harness.prng.chance(PRNG.ratio(1, 2_000))) harness.quiet();
        }
        harness.quiet();
    }

    /// Move both clocks on: the ticks by `ticks`, the monotonic clock by
    /// a little, and by much now and then, apart from them.
    fn time_move(harness: *Harness, ticks: u64) void {
        harness.now += ticks;
        const prng = harness.prng;
        // A failing run's renders take no time, and no wait after one
        // (a quiet's renders took some) stands between it and the
        // backoff's most.
        if (harness.mode == .failing) {
            harness.now_ns = @max(harness.now_ns, harness.model.rerender_after_ns);
            return;
        }
        // While a re-render is in flight the clock moves little, so that
        // the wait after it (three times its time) is mostly short; else
        // as much as the ticks, or less.
        if (harness.model.rerender != null) {
            harness.now_ns += prng.int_inclusive(u64, 2 * std.time.ns_per_ms);
            return;
        }
        harness.now_ns += switch (prng.int_inclusive(u8, 3)) {
            0 => 0,
            1 => prng.int_inclusive(u64, 3 * std.time.ns_per_ms),
            2, 3 => ticks * tick_ns,
            else => unreachable,
        };
    }

    fn elapsed(harness: *Harness) u64 {
        const prng = harness.prng;
        return switch (prng.int_inclusive(u8, 9)) {
            0, 1 => 0,
            2, 3 => 1,
            4, 5 => prng.range_inclusive(u64, 1, 60),
            6 => prng.range_inclusive(u64, 1, 600),
            7 => prng.range_inclusive(u64, 1, 4_000),
            8 => if (prng.chance(PRNG.ratio(1, 20)))
                prng.range_inclusive(u64, 1, 2 * constants.live_lifetime_ticks)
            else
                prng.range_inclusive(u64, 1, 100),
            9 => constants.live_overdue_ticks + prng.int_inclusive(u64, 2),
            else => unreachable,
        };
    }

    /// A random place in the given state, by the model.
    fn pick(harness: *Harness, comptime predicate: fn (*const Model.Stream) bool) ?u8 {
        var chosen: ?u8 = null;
        var seen: u64 = 0;
        for (&harness.model.streams, 0..) |*stream, index| {
            if (!predicate(stream)) continue;
            seen += 1;
            // Reservoir sampling: each is chosen with chance 1/seen.
            if (harness.prng.int_inclusive(u64, seen - 1) == 0) chosen = @intCast(index);
        }
        return chosen;
    }

    fn step_open(harness: *Harness) void {
        harness.open(harness.prng.range_inclusive(u32, 1, harness.visitors_count));
    }

    /// Many requests in a few hundred ticks: refusals enough that their
    /// count in the window moves the retry off its least, and now and
    /// then to its most.
    fn step_flood(harness: *Harness) void {
        const requests = harness.prng.range_inclusive(u32, 50, 1_500);
        const spacing_max = harness.prng.range_inclusive(u64, 0, 4);
        for (0..requests) |_| {
            harness.time_move(harness.prng.int_inclusive(u64, spacing_max));
            harness.open(harness.prng.range_inclusive(u32, 1, harness.visitors_count));
        }
        harness.stats.floods += 1;
    }

    fn random_spread(harness: *Harness) u64 {
        return switch (harness.prng.int_inclusive(u8, 3)) {
            0 => 0,
            1 => std.math.maxInt(u64),
            else => harness.prng.int(u64),
        };
    }

    /// Session changes faster than the list keeps them for their window:
    /// the oldest is dropped early, and its visitor's check with it.
    fn step_session_flood(harness: *Harness) void {
        const changes = harness.prng.range_inclusive(u32, 100, 400);
        for (0..changes) |_| {
            harness.time_move(harness.prng.int_inclusive(u64, 2));
            // Mostly visitors with no streams: the list fills, and the
            // streams open stay open.
            if (harness.prng.chance(PRNG.ratio(1, 20))) {
                harness.step_session();
            } else {
                harness.session(0x1_0000 + harness.prng.int_inclusive(u32, 1_000));
            }
            if (harness.prng.chance(PRNG.ratio(1, 4))) harness.step_open();
        }
    }

    fn open(harness: *Harness, visitor: u128) void {
        const operation = harness.prng.int_inclusive(u16, operations_count - 1);
        const user: u128 = harness.prng.int_inclusive(u32, users_count - 1);
        harness.open_as(visitor, user, operation, null, null);
    }

    /// A request of the key of an open stream: its visitor and
    /// operation, a user drawn (one across a session change is
    /// refused). For a key whose newest request still waits for its
    /// first page, it replaces the stream that request would have, and
    /// that request is ended, but only when this one is admitted. The
    /// model says whether it is, and why not: not paused, its user the
    /// visitor's now, a free place (the replaced stream keeps its own
    /// until the new one's first page), and room for the visitor, the
    /// replaced stream and the waiting request not counted. Admitted:
    /// it opens as the replaced stream's pair. Not: it is refused, the
    /// stream and the waiting request as they were.
    fn step_replace(harness: *Harness) void {
        const held = harness.pick(is_replaceable) orelse return;
        const model = &harness.model;
        var index = held;
        var ending: ?u8 = null;
        if (!model.streams[held].rendered) {
            if (model.streams[held].replaces) |older| {
                index = older;
                ending = held;
            }
        }
        const stream = model.streams[index];
        assert(stream.state == .open);
        if (ending == null) assert(stream.replaced_by == null);
        const user: u128 = harness.prng.int_inclusive(u32, users_count - 1);
        const paused = harness.now < model.pauses[stream.operation].end;
        const session_ok = if (model.session_user(stream.visitor, harness.now)) |user_now|
            user_now == user
        else
            true;
        var taken: u32 = 0;
        var taken_visitor: u32 = 0;
        for (&model.streams, 0..) |*other, other_index| {
            if (other.state == .free) continue;
            taken += 1;
            if (other_index == index) continue;
            if (ending != null and ending.? == other_index) continue;
            if (counted(other) and other.visitor == stream.visitor) taken_visitor += 1;
        }
        const room = taken < streams_max and
            taken_visitor < constants.live_streams_per_visitor_max;
        const expected: Streams.Decision = if (paused)
            .paused
        else if (!session_ok)
            .session
        else if (!room)
            .room
        else
            .admit;
        const decision = harness.streams.open_decide(
            harness.tick(),
            stream.visitor,
            user,
            stream.operation,
            index,
            ending,
        );
        assert(decision == expected);
        if (decision == .admit) {
            if (ending) |pending| {
                harness.stats.replace_pending_ended += 1;
                harness.close(pending);
            }
            harness.stats.replace_admitted += 1;
            harness.open_as(stream.visitor, user, stream.operation, index, null);
        } else {
            harness.stats.replace_refused += 1;
            if (decision == .room) harness.stats.replace_refused_room += 1;
            harness.open_as(stream.visitor, user, stream.operation, index, ending);
            // Refused: the request that waits is as it was, the
            // stream's pair still.
            if (ending) |pending| {
                harness.stats.replace_pending_kept += 1;
                assert(harness.streams.entries[pending].state == .open);
                assert(harness.streams.entries[pending].replaces.? == index);
                assert(harness.streams.entries[index].replaced_by.? == pending);
            }
        }
        // Admitted or not, the stream is open until a first page ends it.
        assert(harness.streams.entries[index].state == .open);
    }

    /// One stream request, as the server makes it: decided, then
    /// carried out (`ServerStreams.open`).
    fn open_call(
        harness: *Harness,
        visitor: u128,
        user: u128,
        operation: u16,
        random: u64,
        replacing: ?u8,
        ending: ?u8,
    ) Streams.Open {
        const tick_now = harness.tick();
        const decision = harness.streams.open_decide(
            tick_now,
            visitor,
            user,
            operation,
            replacing,
            ending,
        );
        return harness.streams.open_commit(
            tick_now,
            decision,
            visitor,
            user,
            operation,
            random,
            replacing,
            ending,
        );
    }

    /// Counted toward its visitor's limit (`Streams.visitor_counted`).
    fn counted(stream: *const Model.Stream) bool {
        return stream.state == .open and stream.replaced_by == null;
    }

    fn is_replaceable(stream: *const Model.Stream) bool {
        return stream.state == .open and stream.replaced_by == null;
    }

    fn open_as(
        harness: *Harness,
        visitor: u128,
        user: u128,
        operation: u16,
        replacing: ?u8,
        ending: ?u8,
    ) void {
        const random = harness.random_spread();
        const model = &harness.model;
        const pause = &model.pauses[operation];
        if (harness.now < pause.end) {
            const left = pause.end - harness.now;
            const result = harness.open_call(visitor, user, operation, random, replacing, ending);
            const bounds = model.pause_retry_bounds(harness.now, left);
            assert(result.paused >= bounds.min);
            assert(result.paused <= bounds.max);
            harness.stats.refused_paused += 1;
            return;
        }
        if (model.session_user(visitor, harness.now)) |user_now| {
            if (user_now != user) {
                const result =
                    harness.open_call(visitor, user, operation, random, replacing, ending);
                const retry = constants.live_session_retry_ms;
                assert(result.session >= retry * 4 / 5);
                assert(result.session <= retry * 6 / 5);
                harness.stats.refused_session += 1;
                return;
            }
        }
        var taken: u32 = 0;
        var taken_visitor: u32 = 0;
        var free: ?u8 = null;
        for (&harness.model.streams, 0..) |*stream, index| {
            if (stream.state == .free) {
                if (free == null) free = @intCast(index);
                continue;
            }
            taken += 1;
            // An ending stream is not its visitor's (`Streams.room`), nor
            // one being replaced, nor the request waiting to replace it.
            if (replacing != null and replacing.? == index) continue;
            if (ending != null and ending.? == index) continue;
            if (counted(stream) and stream.visitor == visitor) taken_visitor += 1;
        }
        const result = harness.open_call(visitor, user, operation, random, replacing, ending);
        harness.stats.opens += 1;
        if (taken == streams_max or taken_visitor == constants.live_streams_per_visitor_max) {
            if (taken == streams_max) harness.stats.refused_all += 1;
            if (taken < streams_max) harness.stats.refused_visitor += 1;
            model.refusals[model.refusals_count % Model.refusal_ring_size] = harness.now;
            model.refusals_count += 1;
            const bounds = model.retry_bounds(harness.now, 0);
            assert(result.refused >= bounds.min);
            assert(result.refused <= bounds.max);
            return;
        }
        assert(taken_visitor < constants.live_streams_per_visitor_max);
        const index = result.stream;
        assert(index == free.?);
        const life = harness.streams.entries[index].life_ticks;
        assert(life >= constants.live_lifetime_ticks * 4 / 5);
        assert(life <= constants.live_lifetime_ticks * 6 / 5);
        harness.model.streams[index] = Model.stream_free;
        harness.model.streams[index].state = .open;
        harness.model.streams[index].visitor = visitor;
        harness.model.streams[index].operation = operation;
        harness.model.streams[index].opened_at = harness.now;
        harness.model.streams[index].life_end = harness.now + life;
        if (replacing) |old| {
            harness.model.streams[index].replaces = old;
            harness.model.streams[old].replaced_by = index;
        }
    }

    fn is_open(stream: *const Model.Stream) bool {
        return stream.state == .open;
    }

    fn step_close(harness: *Harness) void {
        const index = harness.pick(is_open) orelse return;
        harness.close(index);
    }

    fn close(harness: *Harness, index: u8) void {
        const stream = &harness.model.streams[index];
        assert(stream.state == .open);
        harness.streams.close(index, harness.tick());
        harness.model.pair_release(index);
        if (stream.rendering) {
            harness.stats.closed_rendering += 1;
            stream.state = .ending;
        } else {
            harness.release(index);
        }
    }

    /// The place is free, or another stream's soon: it was passed by no
    /// one, and passed no one.
    fn release(harness: *Harness, index: u8) void {
        harness.model.pair_release(index);
        harness.model.streams[index] = Model.stream_free;
        for (&harness.model.streams) |*other| other.passed &= ~(@as(u64, 1) << @intCast(index));
    }

    fn step_session(harness: *Harness) void {
        harness.session(harness.prng.range_inclusive(u32, 1, harness.visitors_count));
    }

    fn session(harness: *Harness, visitor: u128) void {
        const user: u128 = harness.prng.int_inclusive(u32, users_count - 1);
        const model = &harness.model;
        // The one this change takes the place of, if the ring is full.
        const ring = model.sessions.len;
        const dropped_expected = model.sessions_count >= ring and
            harness.now - model.sessions[model.sessions_count % ring].at <
                constants.live_session_window_ticks;
        const dropped = harness.streams.session_changed(harness.tick(), visitor, user);
        assert(dropped == dropped_expected);
        if (dropped) harness.stats.sessions_dropped += 1;
        model.sessions[model.sessions_count % ring] = .{
            .visitor = visitor,
            .user = user,
            .at = harness.now,
        };
        model.sessions_count += 1;
        var expected: u64 = 0;
        for (&harness.model.streams, 0..) |*stream, index| {
            if (stream.state == .open and stream.visitor == visitor) {
                expected |= @as(u64, 1) << @intCast(index);
            }
        }
        var named: u64 = 0;
        var iterator = harness.streams.visitor_streams(visitor);
        while (iterator.next()) |index| {
            named |= @as(u64, 1) << @intCast(index);
            harness.close(index);
        }
        assert(named == expected);
        harness.stats.sessions += 1;
    }

    fn step_commit(harness: *Harness) void {
        const tables = harness.tables_random();
        if (tables == 0) return;
        harness.commits.commit(tables);
        harness.model.counter += 1;
        for (&harness.model.streams) |*stream| {
            if (stream.state == .free) continue;
            stream.dirty |= tables;
            if (stream.rendering) stream.dirty_dispatch |= tables;
        }
    }

    /// Of eight tables, and now and then the shared bit or every one.
    fn tables_random(harness: *Harness) TableSet {
        const prng = harness.prng;
        if (prng.chance(PRNG.ratio(1, 50))) return storage.tables_all;
        var tables: TableSet = prng.int(u8);
        if (prng.chance(PRNG.ratio(1, 3))) tables = @as(TableSet, 1) << prng.int_inclusive(u6, 7);
        if (prng.chance(PRNG.ratio(1, 20))) tables |= storage.table_overflow;
        return tables;
    }

    fn is_unrendered(stream: *const Model.Stream) bool {
        return stream.state == .open and !stream.rendered and !stream.rendering;
    }

    fn step_render_first(harness: *Harness) void {
        const index = harness.pick(is_unrendered) orelse return;
        harness.streams.render_start(index, harness.tick(), harness.now_ns, &harness.commits);
        harness.dispatched(index);
    }

    fn dispatched(harness: *Harness, index: u8) void {
        const stream = &harness.model.streams[index];
        stream.rendering = true;
        stream.counter_dispatch = harness.model.counter;
        stream.dirty_dispatch = 0;
    }

    /// Ask which stream to re-render, check the answer, and start it
    /// when `start`.
    fn step_next(harness: *Harness, start: bool) void {
        const model = &harness.model;
        // What `next` sees: the streams due from now.
        for (&model.streams) |*stream| {
            if (stream.state != .open) continue;
            if (Model.due(stream) and stream.due_since == null) stream.due_since = harness.now;
        }
        var eligible: u64 = 0;
        for (&model.streams, 0..) |*stream, index| {
            if (model.eligible(stream, harness.now, harness.waiting)) {
                eligible |= @as(u64, 1) << @intCast(index);
            }
        }
        const named = harness.streams.next(
            harness.tick(),
            harness.now_ns,
            &harness.commits,
            harness.waiting,
        );
        if (model.rerender != null) {
            assert(named == null);
            return;
        }
        if (harness.now_ns < model.rerender_after_ns) {
            assert(named == null);
            if (eligible != 0) harness.stats.budget_waits += 1;
            return;
        }
        // One is named whenever one may be, and only one that may be.
        assert((named == null) == (eligible == 0));
        const index = named orelse return;
        assert(eligible & (@as(u64, 1) << @intCast(index)) != 0);
        if (!start) return;
        harness.fairness(index, eligible);
        harness.streams.render_start(index, harness.tick(), harness.now_ns, &harness.commits);
        harness.dispatched(index);
        model.rerender = index;
        model.rerender_dispatched_ns = harness.now_ns;
        harness.stats.rerenders += 1;
        if (harness.waiting) harness.stats.rerenders_overdue += 1;
    }

    /// Round robin: a stream that could have been started at every start
    /// since it last could not is passed by no other stream twice.
    fn fairness(harness: *Harness, started: u8, eligible: u64) void {
        const bit = @as(u64, 1) << @intCast(started);
        for (&harness.model.streams, 0..) |*stream, index| {
            if (index == started or eligible & (@as(u64, 1) << @intCast(index)) == 0) {
                stream.passed = 0;
                continue;
            }
            assert(stream.passed & bit == 0);
            stream.passed |= bit;
            harness.stats.fairness_checks += 1;
        }
    }

    fn is_rendering(stream: *const Model.Stream) bool {
        return stream.state != .free and stream.rendering;
    }

    fn step_render_end(harness: *Harness, failure_ratio: PRNG.Ratio) void {
        const index = harness.pick(is_rendering) orelse return;
        // A first render fails now and then, whatever the run's ratio:
        // a stream whose first render failed is gone.
        const failure = if (harness.model.streams[index].rendered)
            failure_ratio
        else
            PRNG.ratio(1, 10);
        const rendered: Streams.Rendered = if (harness.model.streams[index].time_limited and
            harness.prng.chance(PRNG.ratio(9, 10)))
            .cut
        else if (harness.prng.chance(failure))
            (if (harness.prng.boolean()) .failed else .cut)
        else
            .{ .page = .{
                .reads = harness.tables_random() & harness.tables_random(),
                .checksum = harness.prng.int_inclusive(u128, 2),
            } };
        harness.render_end(index, rendered);
    }

    fn is_rendering_in_time(stream: *const Model.Stream) bool {
        return stream.state != .free and stream.rendering and !stream.time_limited;
    }

    /// A render in flight passes the time limit: its operation is paused,
    /// for twice as long as the last time, up to the most.
    fn step_time_limit(harness: *Harness) void {
        const index = harness.pick(is_rendering_in_time) orelse return;
        const stream = &harness.model.streams[index];
        const pause = &harness.model.pauses[stream.operation];
        pause.time_limits += 1;
        const wait = Model.doubled(
            pause.time_limits,
            constants.live_pause_min_ticks,
            constants.live_pause_max_ticks,
        );
        pause.end = harness.now + wait;
        stream.time_limited = true;
        const ticks = harness.streams.render_time_limit(index, harness.tick());
        assert(ticks == wait);
        harness.stats.time_limits += 1;
        if (wait == constants.live_pause_max_ticks) harness.stats.pause_capped += 1;
    }

    fn render_end(harness: *Harness, index: u8, rendered: Streams.Rendered) void {
        const model = &harness.model;
        const stream = &model.streams[index];
        const rerender = stream.rendered;
        if (rerender) {
            assert(model.rerender.? == index);
            model.rerender = null;
            if (rendered != .cut) {
                const took = harness.now_ns - model.rerender_dispatched_ns;
                model.rerender_after_ns = harness.now_ns + 3 * took;
            }
            model.rerender_dispatched_ns = 0;
        }
        if (rendered == .cut) harness.stats.cut += 1;
        const time_limited = stream.time_limited;
        stream.time_limited = false;
        if (rendered == .page) {
            const pause = &model.pauses[stream.operation];
            if (harness.now < pause.end) harness.stats.pauses_ended_by_page += 1;
            pause.* = .{ .time_limits = 0, .end = 0 };
        }
        const ended = harness.streams.render_end(index, harness.tick(), harness.now_ns, rendered);
        stream.rendering = false;
        if (stream.state == .ending or (!rerender and rendered != .page)) {
            if (stream.state == .open) harness.stats.first_failed += 1;
            assert(ended == .closed);
            harness.release(index);
            // Its request is told to ask again, as a refusal now would
            // be, and is not counted as one.
            if (!rerender) harness.retry_now();
            return;
        }
        switch (rendered) {
            .failed, .cut => {
                harness.stats.failed += 1;
                if (time_limited) {
                    // Its operation's pause holds it back; not counted.
                    assert(ended == .failed);
                    return;
                }
                stream.failures += 1;
                if (stream.failures == constants.live_rerender_failures_max) {
                    assert(ended == .ended);
                    harness.stats.ended_failing += 1;
                    harness.release(index);
                    return;
                }
                assert(ended == .failed);
                const wait = Model.backoff(stream.failures);
                if (wait == constants.live_backoff_max_ticks) harness.stats.backoff_capped += 1;
                stream.render_after = harness.now + wait;
            },
            .page => |page| {
                const unchanged = rerender and page.checksum == stream.checksum;
                assert(ended == if (unchanged) Streams.RenderEnd.unchanged else .send);
                if (unchanged) harness.stats.unchanged += 1 else harness.stats.sent += 1;
                stream.rendered = true;
                stream.sending = !unchanged;
                stream.send_started = harness.now;
                stream.reads = page.reads;
                stream.checksum = page.checksum;
                stream.counter_held = stream.counter_dispatch;
                stream.dirty = stream.dirty_dispatch;
                stream.failures = 0;
                stream.due_since = null;
                stream.render_after = harness.now + constants.live_render_gap_ticks;
                if (!rerender) harness.replace_end(index);
            },
        }
    }

    /// The first page of `index` is sent: the stream it replaces ends
    /// (`ServerStreams.replaced_end`).
    fn replace_end(harness: *Harness, index: u8) void {
        const expected = harness.model.streams[index].replaces;
        const taken = harness.streams.replace_take(index);
        assert(taken == expected);
        const old = taken orelse return;
        harness.model.streams[index].replaces = null;
        harness.model.streams[old].replaced_by = null;
        harness.stats.replaced += 1;
        harness.close(old);
    }

    /// The retry told a request whose first page was not given: within
    /// the bounds of the refusals of the window and one more, and the
    /// machine's count of refusals as it was.
    fn retry_now(harness: *Harness) void {
        const random: u64 = switch (harness.prng.int_inclusive(u8, 3)) {
            0 => 0,
            1 => std.math.maxInt(u64),
            else => harness.prng.int(u64),
        };
        harness.streams.advance(harness.tick());
        const refusals = harness.streams.refusals;
        const retry = harness.streams.retry_now(harness.tick(), random);
        assert(std.meta.eql(harness.streams.refusals, refusals));
        const bounds = harness.model.retry_bounds(harness.now, 1);
        assert(retry >= bounds.min);
        assert(retry <= bounds.max);
        harness.stats.first_retries += 1;
    }

    fn is_sending(stream: *const Model.Stream) bool {
        return stream.state == .open and stream.sending;
    }

    fn step_send_end(harness: *Harness) void {
        const index = harness.pick(is_sending) orelse return;
        harness.streams.send_end(index, harness.tick());
        harness.model.streams[index].sending = false;
        harness.model.streams[index].last_send_end = harness.now;
    }

    fn step_heartbeat(harness: *Harness) void {
        var expected: ?u8 = null;
        for (&harness.model.streams, 0..) |*stream, index| {
            if (stream.state != .open or !stream.rendered) continue;
            if (stream.sending or stream.rendering) continue;
            if (harness.now - stream.last_send_end < constants.live_heartbeat_ticks) continue;
            expected = @intCast(index);
            break;
        }
        const named = harness.streams.heartbeat_next(harness.tick());
        assert(named == expected);
        const index = named orelse return;
        harness.streams.heartbeat_start(index, harness.tick());
        harness.model.streams[index].sending = true;
        harness.model.streams[index].send_started = harness.now;
        harness.stats.heartbeats += 1;
    }

    fn step_send_overdue(harness: *Harness) void {
        var expected: ?u8 = null;
        for (&harness.model.streams, 0..) |*stream, index| {
            if (stream.state != .open or !stream.sending) continue;
            if (harness.now - stream.send_started < constants.live_send_max_ticks) continue;
            expected = @intCast(index);
            break;
        }
        const named = harness.streams.send_overdue_next(harness.tick());
        assert(named == expected);
        const index = named orelse return;
        harness.close(index);
        harness.stats.send_overdue += 1;
    }

    fn step_expire(harness: *Harness) void {
        var expected: ?u8 = null;
        for (&harness.model.streams, 0..) |*stream, index| {
            if (stream.state != .open) continue;
            if (harness.now < stream.life_end) continue;
            assert(harness.now - stream.opened_at >= constants.live_lifetime_ticks * 4 / 5);
            expected = @intCast(index);
            break;
        }
        // Past the longest lifetime, every stream has been named.
        for (&harness.model.streams) |*stream| {
            if (stream.state != .open) continue;
            if (harness.now - stream.opened_at >= constants.live_lifetime_ticks * 6 / 5) {
                assert(expected != null);
            }
        }
        const named = harness.streams.expired_next(harness.tick());
        assert(named == expected);
        const index = named orelse return;
        harness.close(index);
        harness.stats.expired += 1;
    }

    /// No more writes, no connection waiting, every render ends with a
    /// page and every send ends: within a bounded time no stream is due,
    /// and each holds a counter past the last write to every table it
    /// read.
    fn quiet(harness: *Harness) void {
        harness.waiting = false;
        harness.stats.quiet += 1;
        // Every stream once, each after at most the longest backoff, or
        // its operation's longest pause.
        const iterations_max = 4 * @as(u32, streams_max) + 2 * constants.live_backoff_max_ticks +
            constants.live_pause_max_ticks;
        for (0..iterations_max) |_| {
            // Nothing in flight: a pause, a backoff or a gap is waited
            // out faster, by more ticks at a step.
            harness.now += if (harness.quiet_idle()) 50 else 1;
            // Re-renders here take a tick, so wait three: the monotonic
            // clock moves as the ticks do, and never waits on a render
            // that took long before the quiet began.
            harness.now_ns = @max(harness.now_ns + tick_ns, harness.model.rerender_after_ns);
            for (0..streams_max) |index_usize| {
                const index: u8 = @intCast(index_usize);
                const stream = &harness.model.streams[index];
                if (stream.state == .free) continue;
                if (stream.rendering) harness.render_end(index, .{ .page = .{
                    .reads = harness.tables_random(),
                    .checksum = harness.prng.int_inclusive(u128, 2),
                } });
                if (stream.state == .open and stream.sending) {
                    harness.streams.send_end(index, harness.tick());
                    stream.sending = false;
                    stream.last_send_end = harness.now;
                }
                if (is_unrendered(stream)) {
                    harness.streams.render_start(
                        index,
                        harness.tick(),
                        harness.now_ns,
                        &harness.commits,
                    );
                    harness.dispatched(index);
                }
            }
            harness.step_next(true);
            harness.agree();
            if (harness.quiet_done()) break;
        } else unreachable;
        for (&harness.streams.entries) |*entry| {
            if (entry.state != .open) continue;
            var rest = entry.reads;
            while (rest != 0) : (rest &= rest - 1) {
                assert(harness.commits.written_at[@ctz(rest)] <= entry.counter);
            }
        }
    }

    fn quiet_idle(harness: *const Harness) bool {
        if (harness.model.rerender != null) return false;
        for (&harness.model.streams) |*stream| {
            if (stream.state == .free) continue;
            if (stream.rendering or stream.sending or !stream.rendered) return false;
        }
        return true;
    }

    fn quiet_done(harness: *const Harness) bool {
        for (&harness.model.streams) |*stream| {
            if (stream.state == .free) continue;
            if (stream.rendering or stream.sending) return false;
            if (!stream.rendered) return false;
            if (Model.due(stream)) return false;
        }
        return true;
    }

    /// Each stream's state in the machine is the model's, now.
    fn agree(harness: *const Harness) void {
        const streams = &harness.streams;
        const model = &harness.model;
        const now = harness.now;
        streams.invariants();
        assert(streams.rerender == model.rerender);
        assert(streams.rerender_dispatched_ns == model.rerender_dispatched_ns);
        assert(streams.rerender_after_ns == model.rerender_after_ns);
        for (&streams.pauses, &model.pauses) |*pause, *expected| {
            assert(pause.time_limits == expected.time_limits);
            assert(pause.ticks == expected.end -| now);
        }
        for (&streams.entries, &model.streams) |*entry, *stream| {
            assert(entry.state == stream.state);
            if (stream.state == .free) continue;
            assert(entry.visitor == stream.visitor);
            assert(entry.operation == stream.operation);
            assert(entry.rendering == stream.rendering);
            assert(entry.time_limited == stream.time_limited);
            assert(entry.replaces == stream.replaces);
            assert(entry.replaced_by == stream.replaced_by);
            if (stream.state == .ending) continue;
            assert(entry.rendered == stream.rendered);
            assert(entry.sending == stream.sending);
            if (stream.sending) {
                assert(entry.send_ticks == @min(now - stream.send_started, std.math.maxInt(u32)));
            }
            assert(entry.failures == stream.failures);
            assert(entry.counter == stream.counter_held);
            if (stream.rendering) assert(entry.counter_dispatched == stream.counter_dispatch);
            assert(entry.wait_ticks == stream.render_after -| now);
            assert(entry.life_ticks == stream.life_end -| now);
            if (stream.rendered) {
                assert(entry.reads == stream.reads);
                assert(entry.checksum == stream.checksum);
            }
            assert(entry.due == (stream.due_since != null));
            if (stream.due_since) |since| {
                assert(Model.due(stream));
                assert(entry.due_ticks == @min(now - since, std.math.maxInt(u32)));
            }
            if (stream.rendered and !stream.sending) {
                assert(entry.quiet_ticks == @min(now - stream.last_send_end, std.math.maxInt(u32)));
            }
        }
    }
};
