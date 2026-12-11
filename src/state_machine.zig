const std = @import("std");
const assert = std.debug.assert;
const App = @import("app.zig");
const auth = @import("framework/auth.zig");
// Tracer removed from SM — owned by server. See framework/trace.zig.
const stdx = @import("stdx");
const PRNG = stdx.PRNG;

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
/// user, or sign out; `App.SessionAction`). Only logout.zig sets one in
/// the shop; all other handlers return bare status.
///
/// Defined here (not in handlers) because it's the interface contract
/// between framework and handlers. Both native and sidecar handlers
/// return this type.
pub const HandleResult = struct {
    status: App.Status = .ok,
    session: App.SessionAction = .none,
};

/// Validate a message's body for a given operation. Dispatches to the
/// handler's `input_valid` function if it exports one, otherwise returns true.
/// Used by the fuzzer to filter random messages before calling prefetch/commit.
pub fn input_valid(msg: App.Message) bool {
    const handlers = App.handler_dispatch;
    return switch (msg.operation) {
        .root => false,
        inline else => |comptime_op| {
            const H = comptime handlers.HandlerModuleType(comptime_op);
            if (H == void) return true; // sidecar-only — no native validation
            if (@hasDecl(H, "input_valid")) return H.input_valid(msg);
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
        /// takes this value when it takes its pipeline slot and keeps it
        /// to its end (`PipelineSlot.now_ms`). Zero until the first tick.
        now_ms: i64,

        pub fn init(
            storage: *Storage,
            prng_seed: u64,
            secret_key: *const [auth.key_length]u8,
        ) StateMachine {
            return .{
                .storage = storage,
                .prng = PRNG.from_seed(prng_seed),
                .secret_key = secret_key,
                .now_ms = 0,
            };
        }

        /// Set the server's wall clock (`now_ms`). Called by the server
        /// every tick. Not clamped: the wall clock may step back, and
        /// the time is what it says.
        pub fn set_time(self: *StateMachine, now_ms: i64) void {
            assert(now_ms > 0);
            self.now_ms = now_ms;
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

        /// Resolve the request's cookie (`tiger_id`'s value, null when
        /// it sent none) → identity. Cross-cutting auth concern owned by
        /// the SM, not the handlers. A cookie that does not verify (an
        /// old format, another key, a byte changed) is no cookie: the
        /// browser is a new visitor, with nobody signed in. Called once
        /// per request; the caller keeps the identity to the request's
        /// end.
        pub fn resolve_identity(
            self: *StateMachine,
            cookie: ?[]const u8,
        ) App.Identity {
            if (cookie) |value| {
                if (auth.verify_cookie(value, self.secret_key)) |verified| {
                    assert(verified.visitor != 0);
                    return .{
                        .visitor = verified.visitor,
                        .user = verified.user,
                        .is_new_visitor = false,
                    };
                }
            }
            return .{
                .visitor = mint_visitor(&self.prng),
                .user = 0,
                .is_new_visitor = true,
            };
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
