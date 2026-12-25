const std = @import("std");
const assert = std.debug.assert;
const App = @import("app.zig");
const auth = @import("framework/auth.zig");
const constants = @import("framework/constants.zig");
const revocations = @import("framework/revocations.zig");
const Revocations = revocations.Revocations;
// Tracer removed from SM — owned by server. See framework/trace.zig.
const stdx = @import("stdx");
const PRNG = stdx.PRNG;

const marks = @import("framework/marks.zig");
const log = marks.wrap_log(std.log.scoped(.state_machine));

/// Storage result — the availability contract between framework and database.
///
/// This is NOT a domain result. It answers "did the storage cooperate?" not
/// "was the business logic correct?" Domain outcomes (insufficient inventory,
/// duplicate email, invalid state transition) are expressed in handler return
/// values, not storage results.
///
/// Both production and test builds use SqliteStorage (with :memory: for tests).
/// Fault injection is at the prefetch dispatch level (app.zig), not storage.
pub const StorageResult = enum { ok, not_found, err, busy, corruption };

/// Handler's decision — status + optional session change (sign in as a
/// user, or sign out; `App.SessionChange`). Only logout.zig sets one in
/// the shop; all other handlers return bare status.
///
/// Defined here (not in handlers) because it's the interface contract
/// between framework and handlers. Both native and sidecar handlers
/// return this type.
pub const HandleResult = struct {
    status: App.Status = .ok,
    session: App.SessionChange = .none,
};

/// Validate a message's body for a given operation: the `input_valid`
/// of the operation's entry in the project's `fuzz_hooks`
/// (`fuzz_messages.zig`), where it has one, otherwise true. Used by the
/// fuzzer and the benchmark to filter random messages before calling
/// prefetch/commit. Only they call it, so only a project with
/// `fuzz_messages` compiles it: a project with no Zig code has none.
pub fn input_valid(msg: App.Message) bool {
    return switch (msg.operation) {
        .root => false,
        inline else => |comptime_op| {
            // Sidecar-only — no native validation.
            if (comptime App.handler_dispatch.is_sidecar_operation(comptime_op)) return true;
            const fuzz_hooks = @import("project").fuzz_messages.fuzz_hooks;
            const hooks = @field(fuzz_hooks, @tagName(comptime_op));
            if (@hasDecl(hooks, "input_valid")) return hooks.input_valid(msg);
            return true; // no custom validation
        },
    };
}

/// State machine — framework services for the request pipeline.
///
/// Owns auth (credential resolution), transactions (begin/commit batch),
/// storage pointer, tracer, and PRNG.
///
/// Does NOT own handlers or per-request state. Those live per-slot on
/// the server. This separation is load-bearing:
///   - Handlers are per-slot so concurrent slots don't share state.
///   - Per-request state (cache, identity) lives on PipelineSlot so
///     slot.* = .{} resets everything.
///   - Adding a handlers field here would re-introduce the pointer-
///     swapping bug (one handler instance shared across slots).
///   - Adding per-request fields here would break concurrent dispatch
///     (prefetch on slot 0 clobbers slot 1's cache).
pub fn StateMachineType(comptime Storage: type) type {
    // Storage must define its own read/write split.
    @import("framework/read_only_storage.zig").assertReadView(Storage);

    return struct {
        const StateMachine = @This();

        storage: *Storage,
        prng: PRNG,
        secret_key: *const [auth.key_length]u8,

        /// The server's wall clock, in milliseconds since the Unix epoch,
        /// as of its last tick (`update_time` in `server.zig`, every tick,
        /// whatever is in flight). Not an operation's time: an operation
        /// takes this value when it takes its pipeline slot, or a later
        /// one when it may write (`mutation_now_ms`), and keeps it to
        /// its end (`PipelineSlot.now_ms`). Zero until the first tick.
        now_ms: i64,

        /// The time of the last mutation that committed; at a start, the
        /// latest the log allows it to have been (`mutations_resume`).
        /// Every later mutation's is after it. Zero before the first.
        mutation_last_ms: i64,
        /// The mutations' time is said to be ahead of the clock
        /// (`mutation_now_ms`): said once, until the clock catches up.
        mutation_ahead_logged: bool,

        /// The revocations of sessions, cached from the database's
        /// `tiger_web_revoked` (`revocations.zig`): read at `init`,
        /// told each revoke after its commit by the server.
        revocations: Revocations,

        pub fn init(
            storage: *Storage,
            prng_seed: u64,
            secret_key: *const [auth.key_length]u8,
        ) StateMachine {
            var newest: [constants.revocations_cache_max]revocations.Cutoff = undefined;
            const loaded = storage.revoked_load(&newest);
            return .{
                .storage = storage,
                .prng = PRNG.from_seed(prng_seed),
                .secret_key = secret_key,
                .now_ms = 0,
                .mutation_last_ms = 0,
                .mutation_ahead_logged = false,
                .revocations = Revocations.init(newest[0..loaded.count], loaded.floor_ms),
            };
        }

        /// Set the server's wall clock (`now_ms`). Called by the server
        /// every tick. Not clamped: the wall clock may step back, and
        /// the time is what it says. A mutation's is clamped
        /// (`mutation_now_ms`).
        pub fn set_time(self: *StateMachine, now_ms: i64) void {
            assert(now_ms > 0);
            self.now_ms = now_ms;
        }

        /// The time of a mutation that starts now: the clock's, or one
        /// millisecond after the last committed mutation's, whichever is
        /// later, so that the times mutations record only go forward
        /// (`docs/internal/decision-operation-time.md`, decision 4).
        /// Taken with the mutation turn: no other mutation commits before
        /// this one ends. The same until one does.
        ///
        /// Not capped: while the clock is behind the last mutation's
        /// time, a mutation's moves on by one millisecond each. Past
        /// `constants.mutation_ahead_log_ms` that is said, once.
        pub fn mutation_now_ms(self: *StateMachine) i64 {
            assert(self.now_ms > 0);
            assert(self.mutation_last_ms >= 0);
            const now_ms = @max(self.now_ms, self.mutation_last_ms + 1);
            assert(now_ms > self.mutation_last_ms);
            const ahead_ms = now_ms - self.now_ms;
            if (ahead_ms == 0) {
                self.mutation_ahead_logged = false;
            } else if (ahead_ms > constants.mutation_ahead_log_ms and
                !self.mutation_ahead_logged)
            {
                self.mutation_ahead_logged = true;
                log.mark.warn("mutation time: {d} ms ahead of the clock. The time of an " ++
                    "action that writes (ctx.now) never goes back: it moves on by 1 ms for " ++
                    "each until the clock catches up. The clock was set back, or more than " ++
                    "1,000 writes a second have kept on. A read has the clock's time. Said " ++
                    "once until the clock has caught up", .{ahead_ms});
            }
            return now_ms;
        }

        /// A mutation of the time `now_ms` committed.
        pub fn mutation_committed(self: *StateMachine, now_ms: i64) void {
            assert(!self.storage.in_transaction());
            // Pair: it was given a time after the last one's
            // (`mutation_now_ms`), and none has committed since.
            assert(now_ms > self.mutation_last_ms);
            self.mutation_last_ms = now_ms;
        }

        /// A server starts on a log whose last mutation was in the second
        /// `timestamp_s` (`Wal.mutation_timestamp_s`; 0: it holds none).
        /// The log keeps whole seconds, so the last millisecond of that
        /// one is taken: the first mutation's time is after every one the
        /// log holds, by a second at most more than it had to be.
        pub fn mutations_resume(self: *StateMachine, timestamp_s: i64) void {
            assert(timestamp_s >= 0);
            assert(timestamp_s < @divFloor(std.math.maxInt(i64), std.time.ms_per_s) - 1);
            if (timestamp_s == 0) return;
            const last_ms = timestamp_s * std.time.ms_per_s + (std.time.ms_per_s - 1);
            self.mutation_last_ms = @max(self.mutation_last_ms, last_ms);
            assert(@divFloor(self.mutation_last_ms, std.time.ms_per_s) >= timestamp_s);
        }

        /// Transaction boundary for tick-level batching. The server wraps
        /// the entire process_inbox loop in begin_batch/commit_batch so all
        /// writes in a tick share one SQLite transaction (one fsync).
        pub fn begin_batch(self: *StateMachine) void {
            self.storage.begin();
        }

        pub fn commit_batch(self: *StateMachine) void {
            self.storage.commit();
        }

        /// Ends the transaction `begin_batch` opened, undoing every
        /// write made in it.
        pub fn rollback_batch(self: *StateMachine) void {
            self.storage.rollback();
        }

        /// Resolve the request's cookie (`__Host-tiger_id`'s value, null when
        /// it sent none) → identity, at the server's clock (`now_ms`,
        /// the tick the request was dispatched in). Cross-cutting auth
        /// concern owned by the SM, not the handlers. A cookie that does
        /// not verify (an old format, another key, a byte changed) is no
        /// cookie: the browser is a new visitor, with nobody signed in.
        /// One that verifies and names a user whose session is over
        /// (`session_over`) keeps its visitor, names nobody, and is
        /// rewritten so (`user_ended`). Called once per request; the
        /// caller keeps the identity to the request's end.
        pub fn resolve_identity(
            self: *StateMachine,
            cookie: ?[]const u8,
        ) App.Identity {
            // A cookie written for this request is stamped now; zero
            // before the first tick, which no request precedes.
            const issued_ms = @max(self.now_ms, 1);
            if (cookie) |value| {
                if (auth.verify_cookie(value, self.secret_key)) |verified| {
                    assert(verified.visitor != 0);
                    assert(verified.issued_ms > 0);
                    const over = verified.user != 0 and self.session_over(verified);
                    return .{
                        .visitor = verified.visitor,
                        .user = if (over) 0 else verified.user,
                        .is_new_visitor = false,
                        .user_ended = over,
                        .issued_ms = issued_ms,
                    };
                }
            }
            return .{
                .visitor = mint_visitor(&self.prng),
                .user = 0,
                .is_new_visitor = true,
                .issued_ms = issued_ms,
            };
        }

        /// The session a signed-in cookie names is over: it was issued
        /// more than `session_lifetime_ms` before now, more than
        /// `session_issued_ahead_max_ms` after now (the clock stepped
        /// back since), or at or before its user's cutoff (revoked).
        fn session_over(self: *StateMachine, cookie: auth.CookieIdentity) bool {
            assert(cookie.user != 0);
            const now_ms = self.now_ms;
            if (cookie.issued_ms > now_ms + constants.session_issued_ahead_max_ms) {
                log.mark.debug("session: issued ahead of the clock", .{});
                return true;
            }
            if (now_ms - cookie.issued_ms > constants.session_lifetime_ms) {
                log.mark.debug("session: expired", .{});
                return true;
            }
            if (self.revoked(cookie.user, cookie.issued_ms)) {
                log.mark.debug("session: revoked", .{});
                return true;
            }
            return false;
        }

        /// A cookie of `user` issued at `issued_ms` is at or before the
        /// user's cutoff: from the cache, or one point read when it
        /// cannot tell (`Revocations.Check.unknown`). Under
        /// `constants.verify` the table is read every time and the cache
        /// must agree with it.
        fn revoked(self: *StateMachine, user: u128, issued_ms: i64) bool {
            const result = switch (self.revocations.check(user, issued_ms)) {
                .valid => false,
                .revoked => true,
                .unknown => unknown: {
                    const before_ms = self.storage.revoked_read(user);
                    break :unknown before_ms != null and issued_ms <= before_ms.?;
                },
            };
            if (constants.verify) {
                const before_ms = self.storage.revoked_read(user);
                assert(result == (before_ms != null and issued_ms <= before_ms.?));
                if (self.revocations.cutoff_of(user)) |cached| assert(cached == before_ms.?);
            }
            return result;
        }

        /// The revocation a handle's session change makes, made when the
        /// server's clock says `now_ms`, or null when it revokes nobody.
        /// The clock, and not the operation's time, which can be ahead of
        /// it (`mutation_now_ms`): a cookie is judged by the clock
        /// (`session_over`).
        /// The same before and after the commit: nothing else changes
        /// the cache in between (`Revocations.cutoff`).
        pub fn revoke_cutoff(
            self: *const StateMachine,
            session: App.SessionChange,
            now_ms: i64,
        ) ?revocations.Cutoff {
            assert(now_ms > 0);
            const user = session.revokes() orelse return null;
            assert(user != 0);
            return .{ .user = user, .before_ms = self.revocations.cutoff(now_ms) };
        }

        /// Write a revocation in the handle's transaction, before its
        /// log entry. `timestamp_s` is the entry's
        /// (`revocations.prune_below_ms`).
        /// False: the write failed, and the caller rolls back.
        pub fn revoke_write(
            self: *StateMachine,
            cutoff: revocations.Cutoff,
            timestamp_s: i64,
        ) bool {
            assert(self.storage.in_transaction());
            assert(cutoff.user != 0);
            return self.storage.revoke_write(
                cutoff.user,
                cutoff.before_ms,
                revocations.prune_below_ms(timestamp_s, cutoff.before_ms),
            );
        }

        /// A revocation's transaction committed: the cache takes it,
        /// with the same pruning the table did.
        pub fn revoke_committed(
            self: *StateMachine,
            cutoff: revocations.Cutoff,
            timestamp_s: i64,
        ) void {
            assert(!self.storage.in_transaction());
            self.revocations.committed(
                cutoff.user,
                cutoff.before_ms,
                revocations.prune_below_ms(timestamp_s, cutoff.before_ms),
            );
            if (constants.verify) {
                assert(self.storage.revoked_read(cutoff.user).? == cutoff.before_ms);
            }
        }

        /// The stamp of a cookie a committed sign-in writes, when the
        /// server's clock says `now_ms` (`Revocations.stamp`; the clock,
        /// as for `revoke_cutoff`).
        pub fn sign_in_stamp(self: *StateMachine, now_ms: i64) i64 {
            assert(now_ms > 0);
            return self.revocations.stamp(now_ms);
        }

        fn mint_visitor(prng: *PRNG) u128 {
            while (true) {
                const id = prng.int(u128);
                stdx.maybe(id == 0);
                if (id != 0) return id;
            }
        }
    };
}
