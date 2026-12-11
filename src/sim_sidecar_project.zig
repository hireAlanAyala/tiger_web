//! The project of the sidecar simulation (`sim_sidecar.zig`): the
//! TypeScript example's, as `tiger-web build` wrote it, with one
//! operation given a native handler and one more operation made a cron.
//!
//! The one handler is here to dispatch a worker from Zig in a server
//! that has a sidecar to run it, a log, and a harness that can end the
//! process at a COMMIT. Every other operation has no native handler,
//! so the per-operation fork still sends it to the simulated sidecar,
//! and the worker the native handle dispatches is run and completed
//! there, as the same worker dispatched from TypeScript is.
//!
//! `cancel_order` is the operation taken: no test of the
//! simulation sends it to the sidecar.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const tiger_web = @import("host").tiger_web;
const generated = @import("project_generated");

pub const Operation = generated.Operation;
pub const Status = generated.Status;
pub const registry_checksum = generated.registry_checksum;
pub const routes = generated.routes;
pub const worker_timeouts_ms = generated.worker_timeouts_ms;

/// The crons: the example's (`purge_login_codes`, every minute), and a
/// second for the tests of two crons (`sim_sidecar_cron.zig`):
/// `list_items`, an operation the registry keeps with no handler and no
/// route, so no request reaches it. Its prefetch has no queries, and it
/// is taken for a mutation (an operation the scan has no handler for
/// is). Every two minutes, and before the example's in the table (its
/// operation value is lower): the two are due together at start, and
/// the tie goes to the table's order.
pub const cron_second: Operation = .list_items;
pub const cron_second_interval_ms = 120_000;
pub const cron_intervals_ms = intervals: {
    var intervals = generated.cron_intervals_ms;
    assert(intervals[@intFromEnum(cron_second)] == null);
    intervals[@intFromEnum(cron_second)] = cron_second_interval_ms;
    break :intervals intervals;
};

/// The body limits, declared as `tiger-web build` declares a `body_max`
/// set in `.tigerweb`, but not the default (4,096), not a multiple of
/// 16, and not equal: every test of the simulation runs with them, so
/// a use of the default, or of one limit for the other, fails one.
/// A route body may be longer than a request's body, never shorter
/// (`src/app.zig`).
pub const request_body_max = 5_000;
pub const body_max = 5_003;

/// The native operation, and the worker its handle dispatches.
pub const native_operation: Operation = .cancel_order;
pub const native_worker_operation: Operation = .charge_payment;

comptime {
    assert(!native_operation.is_worker());
    assert(native_operation.is_mutation());
    assert(native_worker_operation.is_worker());
}

/// The server runs no queries ahead of a native handler.
pub fn prefetch_specs(
    comptime PrefetchSpec: type,
) @TypeOf(generated.prefetch_specs(PrefetchSpec)) {
    var specs = generated.prefetch_specs(PrefetchSpec);
    specs[@intFromEnum(native_operation)] = null;
    return specs;
}

pub const handler_imports = struct {
    pub const cancel_order = native_handler;
};

/// What the next runs of the native handle do. Set by a test, which
/// puts it back.
pub const native_script = struct {
    /// How many times the handle calls the worker.
    pub var dispatch_count: u32 = 1;
    /// Bytes of text in each call's body.
    pub var body_text_len: usize = 0;
    /// The writes the handle makes after its row: each an update of
    /// that row's name to this many bytes of text
    /// (`native_update_sql`), to hold a handle to the write limits.
    pub var update_text_lens: []const usize = &.{};
    /// Bytes of page the render makes; zero for its usual short page.
    /// A page longer than a response carries is made after the commit,
    /// for the failure page that says the writes were saved.
    pub var render_len: usize = 0;
    /// When set, the page the render makes, written into its buffer
    /// (`render_len` is then unused): a page with line breaks, for a
    /// Datastar request's event.
    pub var render_page: ?[]const u8 = null;
    /// Whether the handle writes its row (and the updates). False for
    /// a mutation whose handle returns and changes nothing, as a
    /// refusal does: its commit keeps no write.
    pub var write_row: bool = true;
    /// The session change the handle answers.
    pub var session: tiger_web.message.SessionAction = .none;
    /// Who the last run of the handle was told is asking.
    pub var identity_seen: ?tiger_web.message.Identity = null;

    pub fn reset() void {
        dispatch_count = 1;
        body_text_len = 0;
        update_text_lens = &.{};
        render_len = 0;
        render_page = null;
        write_row = true;
        session = .none;
        identity_seen = null;
    }
};

/// The handle's writes: its row, then the updates of it the script
/// asks for. Public so a test can count what the log records of them.
pub const native_insert_sql = "INSERT INTO collections (id, name) VALUES (?1, ?2);";
pub const native_insert_name = "native";
pub const native_update_sql = "UPDATE collections SET name = ?2 WHERE id = ?1;";

/// The text an update writes: one byte more than a parameter may be.
const native_update_text = [_]u8{'b'} ** (tiger_web.protocol.cell_value_max + 1);

/// What every dispatch carries when it has no text: the id and the
/// body the simulated sidecar's handler dispatches, so that the two
/// can be compared byte for byte.
pub const native_dispatch_id: u128 = 0x0f0e0d0c0b0a09080706050403020100;
pub const native_amount: u32 = 1299;

const native_handler = struct {
    const Message = tiger_web.app.Message;
    const worker = tiger_web.app.worker;

    pub const Prefetch = struct {};

    pub const Context = tiger_web.handler.HandlerContextType(
        Prefetch,
        void,
        tiger_web.message.Identity,
        enum { ok },
    );

    /// Asked of every native handler; nothing fuzzes this project.
    pub fn gen_fuzz_message(prng: *stdx.PRNG, pools: anytype) ?Message {
        _ = pools;
        return Message.init(native_operation, prng.int(u128) | 1, {});
    }

    pub fn route(params: tiger_web.parse.RouteParams, body: []const u8) ?Message {
        _ = body;
        const id = stdx.parse_uuid(params.get("id") orelse return null) orelse
            return null;
        return Message.init(native_operation, id, {});
    }

    pub fn prefetch(storage: anytype, msg: *const Message) ?Prefetch {
        _ = storage;
        _ = msg;
        return .{};
    }

    pub fn handle(ctx: Context, db: anytype) tiger_web.state_machine.HandleResult {
        // One row per run: the write the dispatches are committed with.
        native_run += 1;
        const text = [_]u8{'a'} ** (tiger_web.worker.body_max + 1);
        assert(native_script.body_text_len <= text.len);
        for (0..native_script.dispatch_count) |_| {
            if (native_script.body_text_len == 0) {
                worker.charge_payment(native_dispatch_id, .{ .amount = native_amount });
            } else {
                worker.charge_payment(native_dispatch_id, .{
                    .text = @as([]const u8, text[0..native_script.body_text_len]),
                });
            }
        }
        native_script.identity_seen = ctx.fw.identity;
        if (!native_script.write_row) {
            assert(native_script.update_text_lens.len == 0);
            return .{ .session = native_script.session };
        }
        db.execute(native_insert_sql, .{ @as(u128, native_run), native_insert_name });
        for (native_script.update_text_lens) |text_len| {
            db.execute(native_update_sql, .{
                @as(u128, native_run),
                @as([]const u8, native_update_text[0..text_len]),
            });
        }
        return .{ .session = native_script.session };
    }

    pub fn render(ctx: Context) []const u8 {
        if (native_script.render_page) |page| {
            assert(page.len <= ctx.render_buf.len);
            stdx.copy_disjoint(.exact, u8, ctx.render_buf[0..page.len], page);
            return ctx.render_buf[0..page.len];
        }
        if (native_script.render_len == 0) return "<div>cancelled</div>";
        assert(native_script.render_len <= ctx.render_buf.len);
        @memset(ctx.render_buf[0..native_script.render_len], 'p');
        return ctx.render_buf[0..native_script.render_len];
    }
};

/// Runs of the native handle since the process began: the id of the
/// row each writes.
pub var native_run: u32 = 0;
