//! The streams of live updates (`docs/internal/decision-live-updates.md`): which
//! places are taken, which stream is re-rendered next and when, which
//! needs a heartbeat, which has lived its time or takes too long to be
//! sent, which live operation is paused, and the retry a refused stream
//! request is told. A pure state machine, as `cron.zig`'s schedule is:
//! no IO, no clock, no allocation, no project types, no PRNG. The server
//! asks it and tells it, giving its tick at every call, its monotonic
//! time where a render's duration matters, the storage's `Commits` when
//! dueness matters, and a random value where a number is spread.
//! Unit-tested here, and by a model-based fuzzer (`live_fuzz.zig`),
//! without a server. Generic over the count of the project's operations
//! (`StreamsType`): an operation is a number below it.
//!
//! A stream's life, as the server tells it:
//!
//! - `open`: the engine's stream request to a live route takes a place, or is
//!   refused with the retry it is told: for no place, for its
//!   operation's pause, or for a session change it crossed. Before any
//!   handler runs.
//! - `render_start`, `render_end`: the stream's renders. Its first is
//!   the request that opened it, run as an ordinary request: it needs
//!   no admission and is not the one re-render in flight. Every later
//!   one is a re-render, started only for the stream `next` names. Both
//!   land the same way: the counter is taken when the render is
//!   dispatched (`render_start`), and the tables read, that counter and
//!   the page's checksum are kept when it ends with a page. A page with
//!   the checksum of the last one sent is not sent; one that failed
//!   moves nothing and is retried after a backoff, and after
//!   `live_rerender_failures_max` in a row the stream is ended. A first
//!   render that failed ends the stream: there is no page to keep
//!   current, and the request is told to ask again (`retry_now`), as a
//!   refusal is.
//! - `render_time_limit`: a render in flight passed the request time
//!   limit (its sidecar is killed for it): its operation is paused.
//! - `send_end`: the bytes of a page or a heartbeat are all sent.
//! - `heartbeat_next`, `heartbeat_start`: a stream quiet for
//!   `live_heartbeat_ms` is sent a comment.
//! - `expired_next`: a stream that has lived its time, for the server
//!   to end. `send_overdue_next`: one whose send has been in progress
//!   for `live_send_max_ms`, for the server to end.
//! - `close`: the stream ended, from either side. Its place is free at
//!   once, unless its render is in flight: then it is `ending` until
//!   that render ends, so that its place, and the one re-render in
//!   flight, are held exactly as long as the sidecar is busy with it.
//! - `session_changed`, `visitor_streams`: a session change committed
//!   for a visitor: its streams, to end, and the user it now has.
//!
//! The rules of admission (`next`):
//!
//! - One re-render in flight for the whole server.
//! - After a re-render that took T, from dispatch to answer, none for
//!   `live_rerender_wait_factor` × T: re-renders take at most a quarter
//!   of the sidecar's time. Measured on the monotonic clock in
//!   nanoseconds, which never wraps.
//! - A stream is due when a table it read was written after the counter
//!   it holds. The machine sees that a stream is due when it is asked
//!   (`next`, which the server calls every tick), and counts how long it
//!   has been due from then: the commit path scans no streams, and the
//!   storage keeps no time of a commit.
//! - Not while its own send is in progress, nor within
//!   `live_render_gap_ms` of its last render's end, nor within its
//!   backoff after failures, nor while its operation is paused.
//! - Round robin over the places, from the one after the stream
//!   re-rendered last.
//! - While a connection waits for a pipeline slot, only a stream due
//!   for more than `live_overdue_ms`. An overdue stream still waits for
//!   the wait after the last re-render.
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

pub fn StreamsType(comptime operations_count: u16) type {
    comptime assert(operations_count >= 1);
    return struct {
        const Streams = @This();

        entries: [streams_max]Entry,
        /// The stream whose re-render is in flight. One for the server.
        rerender: ?u8,
        /// While `rerender` is not null: the monotonic time, in
        /// nanoseconds, it was dispatched. Zero otherwise.
        rerender_dispatched_ns: u64,
        /// No re-render starts before this monotonic time: the wait
        /// after the last re-render that was answered.
        rerender_after_ns: u64,
        /// Where the next search for a stream to re-render starts: the
        /// place after the stream re-rendered last (round robin).
        cursor: u8,
        refusals: Refusals,
        /// Per operation: its pause after a time limit.
        pauses: [operations_count]Pause,
        sessions: SessionChanges,
        /// The tick of the last call: what the next call's elapsed ticks
        /// are counted from.
        tick_last: u32,

        pub const State = enum { free, open, ending };

        pub const Entry = struct {
            state: State,
            /// Who opened it: the visitor of its cookie. Never zero.
            visitor: u128,
            /// The user its cookie named when it opened; zero for nobody.
            /// A revoke of the user ends it (`user_streams`).
            user: u128,
            /// The operation its route names: a live one.
            operation: u16,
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
            /// The render in flight passed the time limit
            /// (`render_time_limit`): its end is not a failure of the
            /// stream's own, and sets no wait.
            time_limited: bool,
            /// Bytes of it are being sent: a page or a heartbeat.
            sending: bool,
            /// While `sending`: the ticks the send has been in progress,
            /// saturating.
            send_ticks: u32,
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
            /// The engine's stream of the same key that this one replaces
            /// once its first page is sent (`replace_take`): until then the
            /// old one stays open and keeps drawing, so that a new request
            /// that never gets its page leaves the page its stream. Ours.
            replaces: ?u8,
            /// Pair of `replaces`: the stream that will replace this one.
            /// Not counted toward its visitor's limit, so that the pair is
            /// never refused for it (`room`).
            replaced_by: ?u8,
        };

        pub const Pause = struct {
            /// Renders of the operation that passed the time limit since
            /// one ended with a page.
            time_limits: u32,
            /// The ticks left of its pause.
            ticks: u32,
        };

        /// What `open_decide` answers: a place, or why none.
        pub const Decision = enum {
            admit,
            /// The operation is paused.
            paused,
            /// The cookie names another user than the visitor has now.
            session,
            /// No free place, or the visitor holds all it may.
            room,
        };

        /// What `open_commit` answers.
        pub const Open = union(enum) {
            /// The place taken: the stream's index.
            stream: u8,
            /// No place: the retry to tell the browser, in milliseconds.
            /// Counted as a refusal.
            refused: u32,
            /// The operation is paused: the retry, at least what is left
            /// of the pause (up to `live_retry_max_ms`). Not counted.
            paused: u32,
            /// The visitor's session changed within
            /// `live_session_window_ms` and the cookie names another user
            /// than it has now: the retry. Not counted.
            session: u32,
        };

        /// How a render ended, as the server tells it.
        pub const Rendered = union(enum) {
            /// A page: the tables its statements read, and the checksum of
            /// the event's bytes.
            page: struct { reads: TableSet, checksum: u128 },
            /// The sidecar answered, with nothing to send: the handler
            /// threw, the page was over its limit, or the answer changed
            /// the session.
            failed,
            /// No answer: the sidecar was killed or its connection closed
            /// while the render was in flight.
            cut,
        };

        /// What the server does after a render ended.
        pub const RenderEnd = enum {
            /// Send the page: the stream's send is in progress now.
            send,
            /// The page is the last one sent: send nothing.
            unchanged,
            /// Send nothing; the stream is tried again after its backoff,
            /// or after its operation's pause.
            failed,
            /// The stream's re-renders failed `live_rerender_failures_max`
            /// times in a row: it is over, its place free; the server ends
            /// its connection's stream.
            ended,
            /// The stream is gone, its place free: it ended while the render
            /// was in flight, or its first render failed.
            closed,
        };

        /// A visitor's open streams, or a user's, in place order: one of
        /// `visitor` and `user` is zero, and the other names whose.
        /// Closing the one just named while iterating is allowed.
        pub const VisitorStreams = struct {
            streams: *const Streams,
            visitor: u128,
            user: u128,
            index: u8,

            pub fn next(iterator: *VisitorStreams) ?u8 {
                assert(iterator.index <= streams_max);
                assert((iterator.visitor == 0) != (iterator.user == 0));
                while (iterator.index < streams_max) {
                    const stream = iterator.index;
                    iterator.index += 1;
                    const entry = &iterator.streams.entries[stream];
                    if (entry.state != .open) continue;
                    if (iterator.visitor != 0 and entry.visitor == iterator.visitor) return stream;
                    if (iterator.user != 0 and entry.user == iterator.user) return stream;
                }
                return null;
            }
        };

        pub const entry_free: Entry = .{
            .state = .free,
            .visitor = 0,
            .user = 0,
            .operation = 0,
            .reads = 0,
            .counter = 0,
            .counter_dispatched = 0,
            .checksum = 0,
            .rendered = false,
            .rendering = false,
            .time_limited = false,
            .sending = false,
            .send_ticks = 0,
            .due = false,
            .due_ticks = 0,
            .wait_ticks = 0,
            .failures = 0,
            .life_ticks = 0,
            .quiet_ticks = 0,
            .replaces = null,
            .replaced_by = null,
        };

        /// No streams, at `tick`.
        pub fn init(streams: *Streams, tick: u32) void {
            streams.* = .{
                .entries = .{entry_free} ** streams_max,
                .rerender = null,
                .rerender_dispatched_ns = 0,
                .rerender_after_ns = 0,
                .cursor = 0,
                .refusals = .{
                    .buckets = .{0} ** Refusals.bucket_count,
                    .newest = 0,
                    .newest_ticks = 0,
                },
                .pauses = .{Pause{ .time_limits = 0, .ticks = 0 }} ** operations_count,
                .sessions = .{
                    .changes = .{SessionChanges.change_none} ** SessionChanges.changes_max,
                    .oldest = 0,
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
            streams.sessions.advance(elapsed);
            for (&streams.pauses) |*pause| pause.ticks -|= elapsed;
            for (&streams.entries) |*entry| {
                if (entry.state == .free) continue;
                entry.life_ticks -|= elapsed;
                entry.wait_ticks -|= elapsed;
                if (entry.due) entry.due_ticks +|= elapsed;
                if (entry.sending) entry.send_ticks +|= elapsed;
                if (entry.rendered and !entry.sending) entry.quiet_ticks +|= elapsed;
            }
        }

        /// Whether a stream request from `visitor`, whose cookie names
        /// `user`, for `operation` is given a place, and if not, why.
        /// The decision only: nothing is changed but the clock's
        /// advance, which `open_commit` makes the same. The server acts
        /// on it between the two (`ServerStreams.open`), so that what a
        /// refused request would have ended is never ended.
        ///
        /// `replacing`: an open stream of the visitor's that the new one
        /// replaces once its first page is sent (`Entry.replaces`): it
        /// keeps its place until then, and is not counted toward its
        /// visitor's limit (`constants.live_streams_per_visitor_max`
        /// says why that is bounded).
        /// `ending`: a request of the same key that still waits for its
        /// first page, the stream `replacing` is being replaced by. The
        /// server ends it when, and only when, this request is admitted:
        /// decided as if it were ended, its place still taken.
        pub fn open_decide(
            streams: *Streams,
            tick: u32,
            visitor: u128,
            user: u128,
            operation: u16,
            replacing: ?u8,
            ending: ?u8,
        ) Decision {
            assert(visitor != 0);
            assert(operation < operations_count);
            if (replacing) |old| {
                assert(old < streams_max);
                assert(streams.entries[old].state == .open);
                assert(streams.entries[old].visitor == visitor);
            }
            if (ending) |pending| {
                assert(pending < streams_max);
                assert(streams.entries[pending].state == .open);
                assert(streams.entries[pending].visitor == visitor);
                assert(!streams.entries[pending].rendered);
                assert(streams.entries[pending].replaces.? == replacing.?);
            } else if (replacing) |old| {
                assert(streams.entries[old].replaced_by == null);
            }
            streams.advance(tick);
            if (streams.pauses[operation].ticks > 0) return .paused;
            if (streams.sessions.user_now(visitor)) |user_now| {
                if (user_now != user) return .session;
            }
            const places = streams.room(visitor, replacing, ending);
            if (places.free == null) return .room;
            if (!places.visitor_free) return .room;
            return .admit;
        }

        /// A stream request that replaces nothing, decided and carried
        /// out: its place, or the retry it is told.
        pub fn open(
            streams: *Streams,
            tick: u32,
            visitor: u128,
            user: u128,
            operation: u16,
            random: u64,
        ) Open {
            const decision = streams.open_decide(tick, visitor, user, operation, null, null);
            return streams.open_commit(
                tick,
                decision,
                visitor,
                user,
                operation,
                random,
                null,
                null,
            );
        }

        /// Carry out `decision`, which `open_decide` gave for the same
        /// request at the same tick: the place taken, or the retry the
        /// refusal is told. `random` is uniformly random: it spreads the
        /// lifetime of a stream, or the retry of a refusal. Admitted,
        /// the request `open_decide` was told is `ending` has been ended
        /// (`ending` is null here); refused, nothing was.
        pub fn open_commit(
            streams: *Streams,
            tick: u32,
            decision: Decision,
            visitor: u128,
            user: u128,
            operation: u16,
            random: u64,
            replacing: ?u8,
            ending: ?u8,
        ) Open {
            // Pair: the decision is the one the table gives now. Not on
            // a hot path: once a stream request.
            assert(streams.open_decide(tick, visitor, user, operation, replacing, ending) ==
                decision);
            switch (decision) {
                .paused => {
                    const pause = &streams.pauses[operation];
                    assert(pause.time_limits > 0);
                    const retry = pause_retry_ms(
                        pause.ticks,
                        retry_ms(streams.refusals.count() + 1, random),
                        random,
                    );
                    assert(retry >= @min(
                        pause.ticks * constants.tick_ms,
                        constants.live_retry_max_ms,
                    ));
                    assert(retry <= spread_max(constants.live_retry_max_ms));
                    return .{ .paused = retry };
                },
                .session => return .{
                    .session = spread(constants.live_session_retry_ms, random),
                },
                .room => {
                    streams.refusals.add();
                    const retry = retry_ms(streams.refusals.count(), random);
                    assert(retry >= spread_min(constants.live_retry_min_ms));
                    assert(retry <= spread_max(constants.live_retry_max_ms));
                    return .{ .refused = retry };
                },
                .admit => {
                    assert(ending == null);
                    const stream = streams.room(visitor, replacing, null).free.?;
                    streams.entries[stream] = entry_free;
                    streams.entries[stream].state = .open;
                    streams.entries[stream].visitor = visitor;
                    streams.entries[stream].user = user;
                    streams.entries[stream].operation = operation;
                    streams.entries[stream].life_ticks =
                        spread(constants.live_lifetime_ticks, random);
                    if (replacing) |old| {
                        streams.entries[stream].replaces = old;
                        streams.entries[old].replaced_by = stream;
                    }
                    if (constants.verify) streams.invariants();
                    return .{ .stream = stream };
                },
            }
        }

        const Room = struct {
            /// The first free place, if any.
            free: ?u8,
            /// Whether the visitor holds fewer open streams than it may.
            visitor_free: bool,
        };

        /// The places as an open would find them, `replacing` and
        /// `ending`, when given, being replaced and about to be ended:
        /// their places still taken, and not their visitor's.
        fn room(streams: *const Streams, visitor: u128, replacing: ?u8, ending: ?u8) Room {
            var taken: u32 = 0;
            var taken_visitor: u32 = 0;
            var free: ?u8 = null;
            for (&streams.entries, 0..) |*entry, index| {
                if (entry.state == .free) {
                    if (free == null) free = @intCast(index);
                    continue;
                }
                taken += 1;
                if (replacing != null and replacing.? == index) continue;
                if (ending != null and ending.? == index) continue;
                if (visitor_counted(entry) and entry.visitor == visitor) taken_visitor += 1;
            }
            assert((free == null) == (taken == streams_max));
            assert(taken_visitor <= constants.live_streams_per_visitor_max);
            if (ending) |pending| {
                assert(visitor_counted(&streams.entries[pending]));
            } else if (replacing) |old| {
                assert(visitor_counted(&streams.entries[old]));
            }
            return .{
                .free = free,
                .visitor_free = taken_visitor < constants.live_streams_per_visitor_max,
            };
        }

        /// Counted toward its visitor's limit: open, and not on its way
        /// out for a stream of its key (`Entry.replaced_by`). An ending
        /// stream's render runs on for no connection.
        fn visitor_counted(entry: *const Entry) bool {
            return entry.state == .open and entry.replaced_by == null;
        }

        /// The first page of `stream` was sent: the stream it replaces,
        /// if any, is the server's to end now (`ServerStreams.end`). The
        /// pair is let go of here.
        pub fn replace_take(streams: *Streams, stream: u8) ?u8 {
            assert(stream < streams_max);
            const entry = &streams.entries[stream];
            assert(entry.state == .open);
            assert(entry.rendered);
            const old = entry.replaces orelse return null;
            assert(streams.entries[old].state == .open);
            assert(streams.entries[old].replaced_by.? == stream);
            entry.replaces = null;
            streams.entries[old].replaced_by = null;
            return old;
        }

        /// `stream` stops being one of a replacing pair: a stream that
        /// ends before its first page is sent leaves the one it would
        /// have replaced open and counted again; one replaced that ends
        /// first leaves the new one nothing to end.
        fn pair_release(streams: *Streams, stream: u8) void {
            const entry = &streams.entries[stream];
            if (entry.replaces) |old| {
                assert(streams.entries[old].replaced_by.? == stream);
                streams.entries[old].replaced_by = null;
                entry.replaces = null;
            }
            if (entry.replaced_by) |new| {
                assert(streams.entries[new].replaces.? == stream);
                streams.entries[new].replaces = null;
                entry.replaced_by = null;
            }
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

        /// A session change committed for `visitor`: `user` is the user it
        /// has now (zero after a sign-out). For `live_session_window_ms`, a
        /// stream request of the visitor naming another user is refused.
        /// True when the list was full and a change still in its window
        /// was dropped for this one.
        pub fn session_changed(streams: *Streams, tick: u32, visitor: u128, user: u128) bool {
            assert(visitor != 0);
            streams.advance(tick);
            return streams.sessions.add(visitor, user);
        }

        /// The stream ended, from either side: the server's (lifetime, a
        /// session change, a send overdue) or the browser's. Not called for
        /// a stream already ending; a send in progress is the connection's
        /// to finish, and `send_end` is not called for it.
        pub fn close(streams: *Streams, stream: u8, tick: u32) void {
            assert(stream < streams_max);
            streams.advance(tick);
            const entry = &streams.entries[stream];
            assert(entry.state == .open);
            streams.pair_release(stream);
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

        /// A render of `stream` is dispatched, at the monotonic `now_ns`:
        /// its first, the request that opened it, or the re-render `next`
        /// named. The commit counter now is what the stream will hold if
        /// the render ends with a page: every write it may have missed
        /// came after it.
        pub fn render_start(
            streams: *Streams,
            stream: u8,
            tick: u32,
            now_ns: u64,
            commits: *const Commits,
        ) void {
            assert(stream < streams_max);
            streams.advance(tick);
            const entry = &streams.entries[stream];
            assert(entry.state == .open);
            assert(!entry.rendering);
            assert(!entry.sending);
            assert(!entry.time_limited);
            assert(commits.counter >= entry.counter);
            if (entry.rendered) {
                // A re-render: the one `next` named, and no other.
                assert(streams.rerender == null);
                assert(entry.due);
                assert(entry.wait_ticks == 0);
                assert(streams.pauses[entry.operation].ticks == 0);
                assert(now_ns >= streams.rerender_after_ns);
                if (constants.verify) assert(due_check(entry, commits));
                streams.rerender = stream;
                streams.rerender_dispatched_ns = now_ns;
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

        /// The render of `stream` in flight passed the request time limit;
        /// its sidecar is killed, and its end (`render_end`, `.cut`) comes
        /// when the server has let go of it. Its operation is paused from
        /// now: the least pause, doubled for each time limit of the
        /// operation since a render of it ended with a page. Returns the
        /// pause, in ticks.
        pub fn render_time_limit(streams: *Streams, stream: u8, tick: u32) u32 {
            assert(stream < streams_max);
            streams.advance(tick);
            const entry = &streams.entries[stream];
            assert(entry.state != .free);
            assert(entry.rendering);
            assert(!entry.time_limited);
            entry.time_limited = true;
            const pause = &streams.pauses[entry.operation];
            pause.time_limits +|= 1;
            pause.ticks = doubled_ticks(
                pause.time_limits,
                constants.live_pause_min_ticks,
                constants.live_pause_max_ticks,
            );
            if (constants.verify) streams.invariants();
            return pause.ticks;
        }

        /// The render of `stream` in flight ended, at the monotonic
        /// `now_ns`. Says what the server does with it.
        pub fn render_end(
            streams: *Streams,
            stream: u8,
            tick: u32,
            now_ns: u64,
            rendered: Rendered,
        ) RenderEnd {
            assert(stream < streams_max);
            streams.advance(tick);
            const entry = &streams.entries[stream];
            assert(entry.state != .free);
            assert(entry.rendering);
            assert(!entry.sending);
            assert(entry.counter_dispatched >= entry.counter);
            const rerender = entry.rendered;
            const time_limited = entry.time_limited;
            if (rerender) {
                assert(streams.rerender.? == stream);
                assert(now_ns >= streams.rerender_dispatched_ns);
                // An answer: the sidecar spent the time. A render cut
                // short spent it in a process that is gone.
                if (rendered != .cut) {
                    const took_ns = now_ns - streams.rerender_dispatched_ns;
                    streams.rerender_after_ns =
                        now_ns +| took_ns *| constants.live_rerender_wait_factor;
                }
                streams.rerender = null;
                streams.rerender_dispatched_ns = 0;
            } else {
                assert(streams.rerender != stream);
            }
            entry.rendering = false;
            entry.time_limited = false;
            defer if (constants.verify) streams.invariants();

            if (rendered == .page) {
                // The operation's handler answers again: its pause, and
                // the doubling, are over.
                streams.pauses[entry.operation] = .{ .time_limits = 0, .ticks = 0 };
            }
            if (entry.state == .ending) {
                entry.* = entry_free;
                return .closed;
            }
            switch (rendered) {
                .failed, .cut => {
                    if (!rerender) {
                        streams.pair_release(stream);
                        entry.* = entry_free;
                        return .closed;
                    }
                    // Nothing moves: the stream is as due as it was, from
                    // as long ago. A time limit is not counted against the
                    // stream: its operation's pause holds it back.
                    if (time_limited) return .failed;
                    entry.failures +|= 1;
                    if (entry.failures >= constants.live_rerender_failures_max) {
                        streams.pair_release(stream);
                        entry.* = entry_free;
                        return .ended;
                    }
                    entry.wait_ticks = doubled_ticks(
                        entry.failures,
                        constants.live_backoff_min_ticks,
                        constants.live_backoff_max_ticks,
                    );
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
                    entry.send_ticks = 0;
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
            entry.send_ticks = 0;
            entry.quiet_ticks = 0;
        }

        /// The stream to re-render now, or null: none is due and free to
        /// be, a re-render is in flight, or the wait after the last one
        /// has not passed at the monotonic `now_ns`. `connection_waiting`:
        /// a connection waits for a pipeline slot (one waiting for the
        /// mutation turn does not count). Also sees which streams have
        /// become due: the server asks every tick, so that how long one has
        /// been due is counted from the tick it was.
        pub fn next(
            streams: *Streams,
            tick: u32,
            now_ns: u64,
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
            if (now_ns < streams.rerender_after_ns) return null;
            for (0..streams_max) |offset| {
                const stream: u8 = @intCast((streams.cursor + offset) % streams_max);
                if (streams.eligible(&streams.entries[stream], connection_waiting)) return stream;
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
            assert(entry.send_ticks == 0);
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

        /// A stream whose send has been in progress for
        /// `live_send_max_ms`, or null: its reader takes the bytes too
        /// slowly. The first in place order: the server ends it (`close`),
        /// so asking until null visits them all.
        pub fn send_overdue_next(streams: *Streams, tick: u32) ?u8 {
            streams.advance(tick);
            for (&streams.entries, 0..) |*entry, stream| {
                if (entry.state != .open) continue;
                if (!entry.sending) continue;
                if (entry.send_ticks >= constants.live_send_max_ticks) return @intCast(stream);
            }
            return null;
        }

        /// The open streams of `visitor`: a session change committed for it
        /// ends them all.
        pub fn visitor_streams(streams: *const Streams, visitor: u128) VisitorStreams {
            assert(visitor != 0);
            return .{ .streams = streams, .visitor = visitor, .user = 0, .index = 0 };
        }

        /// The open streams whose cookie named `user`, on any browser: a
        /// revoke of the user committed (`decision-sessions.md`).
        pub fn user_streams(streams: *const Streams, user: u128) VisitorStreams {
            assert(user != 0);
            return .{ .streams = streams, .visitor = 0, .user = user, .index = 0 };
        }

        /// The ticks left of `operation`'s pause: zero when it is not
        /// paused.
        pub fn pause_ticks(streams: *const Streams, operation: u16) u32 {
            assert(operation < operations_count);
            return streams.pauses[operation].ticks;
        }

        pub fn invariants(streams: *const Streams) void {
            assert(streams.cursor < streams_max);
            streams.refusals.invariants();
            streams.sessions.invariants();
            if (streams.rerender == null) assert(streams.rerender_dispatched_ns == 0);
            for (&streams.pauses) |*pause| {
                assert(pause.ticks <= constants.live_pause_max_ticks);
                if (pause.ticks > 0) assert(pause.time_limits > 0);
            }
            var rerender_count: u32 = 0;
            for (&streams.entries, 0..) |*entry, stream| {
                if (entry.state == .free) {
                    assert(std.meta.eql(entry.*, entry_free));
                    continue;
                }
                assert(entry.visitor != 0);
                assert(entry.operation < operations_count);
                assert(!(entry.rendering and entry.sending));
                assert(entry.life_ticks <= spread_max(constants.live_lifetime_ticks));
                assert(entry.wait_ticks <= constants.live_backoff_max_ticks);
                assert(entry.failures < constants.live_rerender_failures_max);
                if (!entry.sending) assert(entry.send_ticks == 0);
                if (entry.time_limited) assert(entry.rendering);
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
                if (entry.replaces) |old| {
                    // Rendered too, from its first page's render end to
                    // that page's send (`replace_take`).
                    assert(entry.state == .open);
                    assert(streams.entries[old].state == .open);
                    assert(streams.entries[old].visitor == entry.visitor);
                    assert(streams.entries[old].replaced_by.? == stream);
                }
                if (entry.replaced_by) |new| {
                    assert(entry.state == .open);
                    assert(streams.entries[new].replaces.? == stream);
                }
                var visitor_count: u32 = 0;
                var visitor_open: u32 = 0;
                for (&streams.entries) |*other| {
                    if (other.visitor != entry.visitor) continue;
                    if (other.state == .open) visitor_open += 1;
                    if (visitor_counted(other)) visitor_count += 1;
                }
                assert(visitor_count <= constants.live_streams_per_visitor_max);
                // The open streams not counted are being replaced, each
                // by one that is (`constants.live_streams_per_visitor_max`).
                assert(visitor_open <= constants.live_streams_per_visitor_open_max);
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
        fn eligible(streams: *const Streams, entry: *const Entry, connection_waiting: bool) bool {
            if (entry.state != .open) return false;
            if (!entry.due) return false;
            assert(entry.rendered);
            if (entry.rendering) return false;
            if (entry.sending) return false;
            if (entry.wait_ticks > 0) return false;
            if (streams.pauses[entry.operation].ticks > 0) return false;
            if (connection_waiting) return entry.due_ticks > constants.live_overdue_ticks;
            return true;
        }
    };
}

/// The session changes of the last `live_session_window_ms`
/// (`StreamsType.session_changed`): a ring of
/// `live_session_changes_max`, oldest first from `oldest`, each with
/// the ticks left of its window. Ours, not TigerBeetle's.
pub const SessionChanges = struct {
    changes: [changes_max]Change,
    /// The oldest change kept: where the next is written.
    oldest: u8,

    const changes_max = constants.live_session_changes_max;

    pub const Change = struct {
        /// Zero for a place never written.
        visitor: u128,
        /// The user the visitor has since the change: zero after a
        /// sign-out.
        user: u128,
        /// The ticks left of its window: zero once it is over.
        ticks_left: u32,
    };

    const change_none: Change = .{ .visitor = 0, .user = 0, .ticks_left = 0 };

    fn advance(sessions: *SessionChanges, elapsed: u32) void {
        for (&sessions.changes) |*change| change.ticks_left -|= elapsed;
    }

    /// Kept for the window, in the oldest's place. True when that one's
    /// window was not over: it is dropped early.
    fn add(sessions: *SessionChanges, visitor: u128, user: u128) bool {
        assert(visitor != 0);
        assert(sessions.oldest < changes_max);
        const change = &sessions.changes[sessions.oldest];
        const dropped = change.ticks_left > 0;
        change.* = .{
            .visitor = visitor,
            .user = user,
            .ticks_left = constants.live_session_window_ticks,
        };
        sessions.oldest = @intCast((@as(u32, sessions.oldest) + 1) % changes_max);
        return dropped;
    }

    /// The user `visitor` has since its newest change still in its
    /// window, or null.
    fn user_now(sessions: *const SessionChanges, visitor: u128) ?u128 {
        assert(visitor != 0);
        var user: ?u128 = null;
        // Oldest to newest: the newest that matches is the last.
        for (0..changes_max) |offset| {
            const index = (@as(u32, sessions.oldest) + offset) % changes_max;
            const change = &sessions.changes[index];
            if (change.ticks_left == 0) continue;
            if (change.visitor == visitor) user = change.user;
        }
        return user;
    }

    fn invariants(sessions: *const SessionChanges) void {
        assert(sessions.oldest < changes_max);
        for (&sessions.changes) |*change| {
            assert(change.ticks_left <= constants.live_session_window_ticks);
            if (change.visitor == 0) assert(change.ticks_left == 0);
        }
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

/// The wait after the `count`-th in a row: the `least`, doubled per one
/// after the first, up to the `most`. A failed re-render's backoff, and
/// an operation's pause after time limits.
fn doubled_ticks(count: u32, least: u32, most: u32) u32 {
    assert(count >= 1);
    assert(least >= 1);
    assert(least <= most);
    const doublings = count - 1;
    // Past 31 doublings any least is past the most.
    const wait: u64 = if (doublings > 31)
        most
    else
        @min(most, @as(u64, least) << @intCast(doublings));
    assert(wait >= least);
    assert(wait <= most);
    return @intCast(wait);
}

/// The retry told a stream request for an operation paused for
/// `pause_ticks` more: what is left of the pause, moved up to
/// `live_spread_percent` at random so that the browsers refused do not
/// all come back in the same moment, at most `live_retry_max_ms`; and
/// never less than `retry`, what a refusal now would be told.
fn pause_retry_ms(pause_ticks: u32, retry: u32, random: u64) u32 {
    assert(pause_ticks > 0);
    const left_ms = @as(u64, pause_ticks) * constants.tick_ms;
    const width = left_ms * constants.live_spread_percent / 100;
    const later = @min(left_ms + random % (width + 1), constants.live_retry_max_ms);
    return @intCast(@max(later, retry));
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

/// Two operations: the streams' rules are the same for each, but a
/// pause is one operation's.
const TestStreams = StreamsType(2);
const operation_a: u16 = 0;
const operation_b: u16 = 1;

const visitor_a: u128 = 0xa;
const visitor_b: u128 = 0xb;
const user_a: u128 = 0x1a;

/// One table, numbered 0, written by each `write`.
const table: TableSet = 1 << 0;

/// The monotonic time at `tick`, with no time inside a tick: the
/// tests that measure a render's time give their own.
fn tick_ns(tick: u32) u64 {
    return @as(u64, tick) * constants.tick_ms * std.time.ns_per_ms;
}

fn test_open(streams: *TestStreams, tick: u32, visitor: u128) u8 {
    return streams.open(tick, visitor, user_a, operation_a, 0).stream;
}

/// Open a stream of `operation` and run its first render, which reads
/// `table`; its page is sent.
fn test_open_rendered_operation(
    streams: *TestStreams,
    tick: u32,
    commits: *const Commits,
    visitor: u128,
    operation: u16,
) u8 {
    const stream = streams.open(tick, visitor, user_a, operation, 0).stream;
    streams.render_start(stream, tick, tick_ns(tick), commits);
    const ended = streams.render_end(stream, tick, tick_ns(tick), .{ .page = .{
        .reads = table,
        .checksum = 1,
    } });
    assert(ended == .send);
    streams.send_end(stream, tick);
    return stream;
}

fn test_open_rendered(streams: *TestStreams, tick: u32, commits: *const Commits, visitor: u128) u8 {
    return test_open_rendered_operation(streams, tick, commits, visitor, operation_a);
}

/// `next` at `tick`: the re-renders of these tests take no time, so
/// none waits after the last.
fn test_next(streams: *TestStreams, tick: u32, commits: *const Commits, waiting: bool) ?u8 {
    return streams.next(tick, tick_ns(tick), commits, waiting);
}

/// Run the re-render `next` names at `tick`, in no time, to `rendered`.
fn test_rerender(
    streams: *TestStreams,
    stream: u8,
    tick: u32,
    commits: *const Commits,
    rendered: TestStreams.Rendered,
) TestStreams.RenderEnd {
    streams.render_start(stream, tick, tick_ns(tick), commits);
    return streams.render_end(stream, tick, tick_ns(tick), rendered);
}

test "live: places, per visitor and in all" {
    var streams: TestStreams = undefined;
    streams.init(0);
    for (0..constants.live_streams_per_visitor_max) |_| _ = test_open(&streams, 0, visitor_a);
    try testing.expect(streams.open(0, visitor_a, user_a, operation_a, 0) == .refused);
    // Another visitor still has places.
    _ = test_open(&streams, 0, visitor_b);
    // Closing one frees it for its visitor.
    streams.close(0, 0);
    try testing.expectEqual(@as(u8, 0), test_open(&streams, 0, visitor_a));

    var visitor: u128 = 0x100;
    while (streams.open(0, visitor, user_a, operation_a, 0) == .stream) visitor += 1;
    var taken: u32 = 0;
    for (streams.entries) |entry| taken += @intFromBool(entry.state != .free);
    try testing.expectEqual(@as(u32, streams_max), taken);
    streams.invariants();
}

test "live: the retry grows with refusals in the window, within its bounds" {
    var streams: TestStreams = undefined;
    streams.init(0);
    for (0..constants.live_streams_per_visitor_max) |_| _ = test_open(&streams, 0, visitor_a);
    // Random zero: the least of the spread.
    const first = streams.open(0, visitor_a, user_a, operation_a, 0).refused;
    try testing.expectEqual(spread_min(constants.live_retry_min_ms), first);
    // 200 refusals: 10 s, spread to 8 s..12 s.
    for (0..198) |_| _ = streams.open(0, visitor_a, user_a, operation_a, 0);
    try testing.expectEqual(
        @as(u32, 8_000),
        streams.open(0, visitor_a, user_a, operation_a, 0).refused,
    );
    // 201: 10.05 s, its most by the spread's widest random.
    const widest = streams.open(0, visitor_a, user_a, operation_a, 2 * 2_010).refused;
    try testing.expectEqual(@as(u32, 12_060), widest);
    // Past the window, the count starts again.
    const later = 6 * second_ticks;
    try testing.expectEqual(
        @as(u32, 5_000),
        streams.open(later, visitor_a, user_a, operation_a, 1_000).refused,
    );
    // The most, however many.
    for (0..5_000) |_| _ = streams.open(later, visitor_a, user_a, operation_a, 0);
    const most = streams.open(
        later,
        visitor_a,
        user_a,
        operation_a,
        std.math.maxInt(u64),
    ).refused;
    try testing.expect(most <= spread_max(constants.live_retry_max_ms));
    try testing.expect(most >= spread_min(constants.live_retry_max_ms));
}

test "live: the retry after a first page not given is a refusal's now, not counted as one" {
    var streams: TestStreams = undefined;
    streams.init(0);
    // No refusals: the least, spread.
    try testing.expectEqual(spread_min(constants.live_retry_min_ms), streams.retry_now(0, 0));
    try testing.expectEqual(@as(u32, 5_000), streams.retry_now(0, 1_000));
    // Asked many times, it does not grow: none is counted.
    for (0..5_000) |_| _ = streams.retry_now(0, 0);
    try testing.expectEqual(@as(u32, 5_000), streams.retry_now(0, 1_000));
    // A refusal after it is told what the first of the window is.
    for (0..constants.live_streams_per_visitor_max) |_| _ = test_open(&streams, 0, visitor_a);
    try testing.expectEqual(
        @as(u32, 5_000),
        streams.open(0, visitor_a, user_a, operation_a, 1_000).refused,
    );
    // 200 refusals in the window: the retry now is the 201st's.
    for (0..199) |_| _ = streams.open(0, visitor_a, user_a, operation_a, 0);
    try testing.expectEqual(@as(u32, 12_060), streams.retry_now(0, 2 * 2_010));
    try testing.expectEqual(
        @as(u32, 12_060),
        streams.open(0, visitor_a, user_a, operation_a, 2 * 2_010).refused,
    );
}

test "live: due when a table read is written after the counter held" {
    var streams: TestStreams = undefined;
    streams.init(0);
    var commits: Commits = .{};
    commits.commit(table);
    const stream = test_open_rendered(&streams, 0, &commits, visitor_a);
    const gap = constants.live_render_gap_ticks;
    // Written before the render was dispatched: not due.
    try testing.expectEqual(@as(?u8, null), test_next(&streams, gap, &commits, false));
    // Another table: not due.
    commits.commit(1 << 5);
    try testing.expectEqual(@as(?u8, null), test_next(&streams, gap, &commits, false));
    commits.commit(table | 1 << 5);
    try testing.expectEqual(@as(?u8, stream), test_next(&streams, gap, &commits, false));
    // One re-render in flight.
    streams.render_start(stream, gap, tick_ns(gap), &commits);
    try testing.expectEqual(@as(?u8, null), test_next(&streams, gap, &commits, false));
    // A write during the render: due again when it ends.
    commits.commit(table);
    const page: TestStreams.Rendered = .{ .page = .{ .reads = table, .checksum = 1 } };
    try testing.expectEqual(
        TestStreams.RenderEnd.unchanged,
        streams.render_end(stream, gap, tick_ns(gap), page),
    );
    // Not within the gap.
    try testing.expectEqual(@as(?u8, null), test_next(&streams, 2 * gap - 1, &commits, false));
    try testing.expectEqual(@as(?u8, stream), test_next(&streams, 2 * gap, &commits, false));
}

test "live: a failed re-render backs off, doubling to the most, and ends the stream at the last" {
    var streams: TestStreams = undefined;
    streams.init(0);
    var commits: Commits = .{};
    const stream = test_open_rendered(&streams, 0, &commits, visitor_a);
    commits.commit(table);
    var tick: u32 = constants.live_render_gap_ticks;
    var expected = constants.live_backoff_min_ticks;
    for (1..constants.live_rerender_failures_max) |failure| {
        try testing.expectEqual(@as(?u8, stream), test_next(&streams, tick, &commits, false));
        // A sidecar killed counts as a handler that threw.
        const rendered: TestStreams.Rendered = if (failure % 2 == 0) .cut else .failed;
        try testing.expectEqual(
            TestStreams.RenderEnd.failed,
            test_rerender(&streams, stream, tick, &commits, rendered),
        );
        try testing.expectEqual(
            @as(?u8, null),
            test_next(&streams, tick + expected - 1, &commits, false),
        );
        tick += expected;
        expected = @min(2 * expected, constants.live_backoff_max_ticks);
    }
    try testing.expectEqual(constants.live_backoff_max_ticks, expected);
    // Still due, the counter where it was.
    try testing.expectEqual(@as(u64, 0), streams.entries[stream].counter);
    // A page clears the count.
    var after_page = streams;
    const page: TestStreams.Rendered = .{ .page = .{ .reads = table, .checksum = 2 } };
    try testing.expectEqual(
        TestStreams.RenderEnd.send,
        test_rerender(&after_page, stream, tick, &commits, page),
    );
    try testing.expectEqual(@as(u32, 0), after_page.entries[stream].failures);
    try testing.expectEqual(commits.counter, after_page.entries[stream].counter);
    // The last failure in a row ends the stream.
    try testing.expectEqual(
        TestStreams.RenderEnd.ended,
        test_rerender(&streams, stream, tick, &commits, .failed),
    );
    try testing.expectEqual(TestStreams.State.free, streams.entries[stream].state);
    try testing.expectEqual(@as(?u8, null), streams.rerender);
}

test "live: round robin, and the overdue rule while a connection waits" {
    var streams: TestStreams = undefined;
    streams.init(0);
    var commits: Commits = .{};
    for (0..3) |index| {
        _ = test_open_rendered(&streams, 0, &commits, visitor_a + index);
    }
    commits.commit(table);
    var tick: u32 = constants.live_render_gap_ticks;
    // A connection waits: none is overdue yet (seen due now).
    try testing.expectEqual(@as(?u8, null), test_next(&streams, tick, &commits, true));
    try testing.expectEqual(@as(?u8, 0), test_next(&streams, tick, &commits, false));
    tick += constants.live_overdue_ticks;
    try testing.expectEqual(@as(?u8, null), test_next(&streams, tick, &commits, true));
    tick += 1;
    // Round robin: each once, then 0 again.
    for ([_]u8{ 0, 1, 2 }) |expected| {
        try testing.expectEqual(@as(?u8, expected), test_next(&streams, tick, &commits, true));
        const page: TestStreams.Rendered = .{ .page = .{ .reads = table, .checksum = 1 } };
        _ = test_rerender(&streams, expected, tick, &commits, page);
    }
    commits.commit(table);
    tick += constants.live_render_gap_ticks;
    try testing.expectEqual(@as(?u8, 0), test_next(&streams, tick, &commits, false));
}

test "live: after a re-render that took T, none for three times T, overdue or not" {
    var streams: TestStreams = undefined;
    streams.init(0);
    var commits: Commits = .{};
    _ = test_open_rendered(&streams, 0, &commits, visitor_a);
    _ = test_open_rendered(&streams, 0, &commits, visitor_b);
    commits.commit(table);
    // Seen due now, within the gap: overdue at `tick`.
    try testing.expectEqual(@as(?u8, null), streams.next(0, 0, &commits, false));
    const tick = constants.live_render_gap_ticks + constants.live_overdue_ticks + 1;
    const start_ns: u64 = 1_000_000_000;
    const took_ns: u64 = 2 * std.time.ns_per_ms;
    try testing.expectEqual(@as(?u8, 0), streams.next(tick, start_ns, &commits, false));
    streams.render_start(0, tick, start_ns, &commits);
    const page: TestStreams.Rendered = .{ .page = .{ .reads = table, .checksum = 1 } };
    _ = streams.render_end(0, tick, start_ns + took_ns, page);
    const after_ns = start_ns + took_ns + 3 * took_ns;
    try testing.expectEqual(after_ns, streams.rerender_after_ns);
    // Overdue, with a connection waiting: still waits.
    try testing.expectEqual(@as(?u8, null), streams.next(tick, after_ns - 1, &commits, true));
    try testing.expectEqual(@as(?u8, null), streams.next(tick, after_ns - 1, &commits, false));
    try testing.expectEqual(@as(?u8, 1), streams.next(tick, after_ns, &commits, true));
    // A failure answered counts its time too; one cut short does not.
    streams.render_start(1, tick, after_ns, &commits);
    _ = streams.render_end(1, tick, after_ns + took_ns, .failed);
    try testing.expectEqual(after_ns + 4 * took_ns, streams.rerender_after_ns);
    commits.commit(table);
    const later = tick + constants.live_backoff_max_ticks;
    const later_ns = after_ns + std.time.ns_per_s;
    try testing.expectEqual(@as(?u8, 0), streams.next(later, later_ns, &commits, false));
    streams.render_start(0, later, later_ns, &commits);
    _ = streams.render_end(0, later, later_ns + std.time.ns_per_s, .cut);
    try testing.expectEqual(after_ns + 4 * took_ns, streams.rerender_after_ns);
}

test "live: a time limit pauses its operation, doubling to the most; a page ends it" {
    var streams: TestStreams = undefined;
    streams.init(0);
    var commits: Commits = .{};
    const stream_a = test_open_rendered_operation(&streams, 0, &commits, visitor_a, operation_a);
    const stream_b = test_open_rendered_operation(&streams, 0, &commits, visitor_b, operation_b);
    commits.commit(table);
    var tick: u32 = constants.live_render_gap_ticks;
    var expected = constants.live_pause_min_ticks;
    var round: u32 = 0;
    while (expected < constants.live_pause_max_ticks or round < 7) : (round += 1) {
        try testing.expectEqual(@as(?u8, stream_a), test_next(&streams, tick, &commits, false));
        streams.render_start(stream_a, tick, tick_ns(tick), &commits);
        try testing.expectEqual(expected, streams.render_time_limit(stream_a, tick));
        // Not a failure of the stream's own, and it stays due.
        const ended = streams.render_end(stream_a, tick, tick_ns(tick), .cut);
        try testing.expectEqual(TestStreams.RenderEnd.failed, ended);
        try testing.expectEqual(@as(u32, 0), streams.entries[stream_a].failures);
        try testing.expect(streams.entries[stream_a].due);
        // The other operation's stream is not held back.
        try testing.expectEqual(@as(?u8, stream_b), test_next(&streams, tick, &commits, false));
        const page_b: TestStreams.Rendered = .{ .page = .{ .reads = table, .checksum = 1 } };
        _ = test_rerender(&streams, stream_b, tick, &commits, page_b);
        // A stream request for it is refused, told at least what is
        // left, up to the most a retry is.
        const paused = streams.open(tick, 0xc, user_a, operation_a, 0).paused;
        try testing.expect(
            paused >= @min(expected * constants.tick_ms, constants.live_retry_max_ms),
        );
        try testing.expect(paused <= spread_max(constants.live_retry_max_ms));
        const opened_b = streams.open(tick, 0xc, user_a, operation_b, 0).stream;
        streams.close(opened_b, tick);
        try testing.expectEqual(
            @as(?u8, null),
            test_next(&streams, tick + expected - 1, &commits, false),
        );
        tick += expected;
        expected = @min(2 * expected, constants.live_pause_max_ticks);
        commits.commit(table);
    }
    try testing.expectEqual(constants.live_pause_max_ticks, expected);
    // A first render that passes the time limit pauses too; a page of
    // the operation, from a first render here, ends the pause.
    const first = streams.open(tick, 0xd, user_a, operation_a, 0).stream;
    streams.render_start(first, tick, tick_ns(tick), &commits);
    _ = streams.render_time_limit(first, tick);
    try testing.expectEqual(
        TestStreams.RenderEnd.closed,
        streams.render_end(first, tick, tick_ns(tick), .cut),
    );
    try testing.expect(streams.open(tick, 0xd, user_a, operation_a, 0) == .paused);
    try testing.expect(streams.pause_ticks(operation_a) > 0);
    var reopened = streams;
    reopened.pauses[operation_a].ticks = 0;
    const second = reopened.open(tick, 0xd, user_a, operation_a, 0).stream;
    reopened.render_start(second, tick, tick_ns(tick), &commits);
    const page: TestStreams.Rendered = .{ .page = .{ .reads = table, .checksum = 1 } };
    try testing.expectEqual(
        TestStreams.RenderEnd.send,
        reopened.render_end(second, tick, tick_ns(tick), page),
    );
    try testing.expectEqual(@as(u32, 0), reopened.pauses[operation_a].time_limits);
}

test "live: a send in progress for its most is named, never before" {
    var streams: TestStreams = undefined;
    streams.init(0);
    var commits: Commits = .{};
    const stream = test_open_rendered(&streams, 0, &commits, visitor_a);
    commits.commit(table);
    const tick = constants.live_render_gap_ticks;
    const page: TestStreams.Rendered = .{ .page = .{ .reads = table, .checksum = 2 } };
    try testing.expectEqual(@as(?u8, stream), test_next(&streams, tick, &commits, false));
    try testing.expectEqual(
        TestStreams.RenderEnd.send,
        test_rerender(&streams, stream, tick, &commits, page),
    );
    const overdue = tick + constants.live_send_max_ticks;
    try testing.expectEqual(@as(?u8, null), streams.send_overdue_next(overdue - 1));
    try testing.expectEqual(@as(?u8, stream), streams.send_overdue_next(overdue));
    // A send that ends in time starts the count again.
    streams.send_end(stream, overdue);
    try testing.expectEqual(
        @as(?u8, null),
        streams.send_overdue_next(overdue + constants.live_send_max_ticks - 1),
    );
}

test "live: a stream request crossing a session change is refused for its window" {
    var streams: TestStreams = undefined;
    streams.init(0);
    try testing.expect(!streams.session_changed(0, visitor_a, 0));
    // The old cookie names the user signed out; the new one, none.
    const stale = streams.open(1, visitor_a, user_a, operation_a, 0).session;
    try testing.expectEqual(spread_min(constants.live_session_retry_ms), stale);
    try testing.expect(streams.open(1, visitor_a, 0, operation_a, 0) == .stream);
    // Another visitor is not concerned.
    try testing.expect(streams.open(1, visitor_b, user_a, operation_a, 0) == .stream);
    // A sign-in after it: the newest change is the one that holds.
    try testing.expect(!streams.session_changed(2, visitor_a, user_a));
    try testing.expect(streams.open(2, visitor_a, 0, operation_a, 0) == .session);
    try testing.expect(streams.open(2, visitor_a, user_a, operation_a, 0) == .stream);
    // Past the window, any cookie of the visitor opens a stream.
    const after = 2 + constants.live_session_window_ticks;
    try testing.expect(streams.open(after, visitor_a, 0x77, operation_a, 0) == .stream);
    // Full: the newest takes the place of a change still in its window.
    for (0..constants.live_session_changes_max) |index| {
        try testing.expect(!streams.session_changed(after, 0x1000 + index, 0));
    }
    try testing.expect(streams.session_changed(after, visitor_b, 0));
    try testing.expect(streams.open(after, 0x1000, 0x77, operation_a, 0) == .stream);
    try testing.expect(streams.open(after, 0x1001, 0x77, operation_a, 0) == .session);
}

test "live: a stream ended while rendering holds its place until the render ends" {
    var streams: TestStreams = undefined;
    streams.init(0);
    var commits: Commits = .{};
    const stream = test_open_rendered(&streams, 0, &commits, visitor_a);
    commits.commit(table);
    const tick = constants.live_render_gap_ticks;
    streams.render_start(
        test_next(&streams, tick, &commits, false).?,
        tick,
        tick_ns(tick),
        &commits,
    );
    streams.close(stream, tick);
    try testing.expectEqual(TestStreams.State.ending, streams.entries[stream].state);
    try testing.expectEqual(@as(?u8, null), test_next(&streams, tick, &commits, false));
    const page: TestStreams.Rendered = .{ .page = .{ .reads = table, .checksum = 9 } };
    try testing.expectEqual(
        TestStreams.RenderEnd.closed,
        streams.render_end(stream, tick, tick_ns(tick), page),
    );
    try testing.expectEqual(TestStreams.State.free, streams.entries[stream].state);
    try testing.expectEqual(@as(?u8, null), streams.rerender);
    // A first render that failed ends its stream too.
    const second = test_open(&streams, tick, visitor_a);
    streams.render_start(second, tick, tick_ns(tick), &commits);
    try testing.expectEqual(
        TestStreams.RenderEnd.closed,
        streams.render_end(second, tick, tick_ns(tick), .failed),
    );
    try testing.expectEqual(TestStreams.State.free, streams.entries[second].state);
}

test "live: heartbeat after quiet, expiry after the lifetime, across the wrap" {
    const start: u32 = std.math.maxInt(u32) - 100;
    var streams: TestStreams = undefined;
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
    var streams: TestStreams = undefined;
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
    try testing.expectEqual(TestStreams.State.open, streams.entries[1].state);
}
