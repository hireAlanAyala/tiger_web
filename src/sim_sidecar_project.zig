//! The project of the sidecar simulation (`sim_sidecar.zig`): the
//! TypeScript example's, as `tiger-web build` wrote it, with one
//! operation given a native handler, one more operation made a cron,
//! and two reads made live beside the example's own.
//!
//! The one handler is here to dispatch a worker from Zig in a server
//! that has a sidecar to run it, a log, and a harness that can end the
//! process at a COMMIT. Every other operation has no native handler,
//! so the per-operation fork still sends it to the simulated sidecar,
//! and the operation submitted for the end of the worker the native
//! handle dispatches is run there, as for the same worker dispatched
//! from TypeScript. Two of the workers' tables are changed too
//! (`worker_failures`, `worker_operations`), each for a test that says
//! why.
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
pub const build_digest = generated.build_digest;
pub const routes = generated.routes;
pub const schema = generated.schema;
pub const worker_timeouts_ms = generated.worker_timeouts_ms;
/// The second cron has no handler, and the simulated sidecar answers it.
pub const operation_statuses = statuses: {
    var statuses = generated.operation_statuses;
    assert(statuses[@intFromEnum(cron_second)].len == 0);
    statuses[@intFromEnum(cron_second)] = &.{.ok};
    break :statuses statuses;
};
pub const prefetch_keys = keys: {
    var keys = generated.prefetch_keys;
    keys[@intFromEnum(cron_second)] = &.{"newest"};
    break :keys keys;
};

/// The workers' failure operations: the example's, but that
/// `send_order_email` fails to the operation `charge_payment` fails
/// to, for the test of two workers with one failure operation
/// (`sim_sidecar_workers.zig`): rule 4 lets several name one.
pub const worker_failure_shared_by: Operation = .send_order_email;
pub const worker_failures = failures: {
    var failures = generated.worker_failures;
    const shared = failures[@intFromEnum(native_worker_operation)].?;
    assert(failures[@intFromEnum(worker_failure_shared_by)] != null);
    failures[@intFromEnum(worker_failure_shared_by)] = shared;
    break :failures failures;
};

/// What each worker may name: the example's, and `charge_payment`
/// names `create_product` too, an operation a request also reaches by
/// its route (`POST /products`, the harness's own request), for the
/// test of one operation in both roles: requested, it renders for its
/// visitor; submitted, it has none and does not render. In value
/// order, each once (`worker_operations_check`).
pub const worker_named_routed: Operation = .create_product;
pub const worker_operations = operations: {
    var operations = generated.worker_operations;
    const named = operations[@intFromEnum(native_worker_operation)];
    var with: [named.len + 1]Operation = undefined;
    var count: usize = 0;
    var placed = false;
    for (named) |operation| {
        assert(operation != worker_named_routed);
        if (!placed and @intFromEnum(worker_named_routed) < @intFromEnum(operation)) {
            with[count] = worker_named_routed;
            count += 1;
            placed = true;
        }
        with[count] = operation;
        count += 1;
    }
    if (!placed) {
        with[count] = worker_named_routed;
        count += 1;
    }
    assert(count == with.len);
    const final = with;
    operations[@intFromEnum(native_worker_operation)] = &final;
    break :operations operations;
};

/// The live operations, for the tests of streams
/// (`sim_sidecar_streams.zig`): the example's own live page, the order's,
/// and a read the example does not make live, neither sent by any other
/// test of the simulation; and a third for the mutation turn fuzzer's
/// streams. `live_operation` has the server's own queries, one trip;
/// `live_operation_two_trips` has none here (`prefetch_specs`), so it
/// takes two, and its queries are the ones the sidecar declares.
pub const live_operation: Operation = .get_order;
pub const live_operation_two_trips: Operation = .get_collection;
/// For the streams that watch an account in `mutation_turn_fuzz.zig`:
/// the read of one account, which that fuzzer's reads also send as a
/// plain GET (answered once, as before).
pub const live_operation_account: Operation = .get_product_inventory;
pub const live_operations = live: {
    var live = generated.live_operations;
    // The example's (`examples/ecommerce-ts/handlers/get_order.ts`).
    assert(live[@intFromEnum(live_operation)]);
    const operations = [_]Operation{
        live_operation_two_trips,
        live_operation_account,
    };
    for (operations) |operation| {
        assert(!live[@intFromEnum(operation)]);
        live[@intFromEnum(operation)] = true;
    }
    break :live live;
};

/// The browser engine (`src/app.zig`, `engine_build`): declared here,
/// as the build is to declare it in a project file, so that every test
/// of the simulation runs with a server whose pages may use the engine.
/// A request with no `Kissly-Request` is answered as before, but a
/// navigation of one of `engine_pages`: the login page, which no other
/// test navigates to, and `live_operation_two_trips`, a live page,
/// which the stream tests ask for only as the engine.
pub const engine_build: u128 = 0x0123456789abcdef0011223344556677;
pub const engine_page: Operation = .page_load_login;
pub const engine_pages = pages: {
    var pages = [_]bool{false} ** live_operations.len;
    pages[@intFromEnum(engine_page)] = true;
    pages[@intFromEnum(live_operation_two_trips)] = true;
    break :pages pages;
};

/// The files the server of the simulation serves
/// (`framework/files.zig`; `sim_sidecar_files.zig` asks for them), as a
/// build writes them into a project file: the engine's file, at the
/// address of `engine_build`, and seven of a project's own. Their sizes
/// are the cases: nothing, a few bytes, more than a connection's send
/// buffer (64 KiB), more than a borrowed one (128 KiB), and the most a
/// file may be (4 MiB). Their digests are not their bytes': a server
/// checks that when it starts (`files.verify`), which no simulation
/// does, and a digest of 4 MiB is not made at compile time.
pub const file_engine_size = 81_337;
pub const file_large_size = 200_003;
pub const file_huge_size = 4 * 1024 * 1024;
pub const file_small_bytes = "body { margin: 0 }\n";
/// The most of a file one send takes (`connection_files.piece_max`,
/// asserted equal where the files are asked for): three files are of
/// that size, one byte less and one more.
pub const file_piece_size = 64 * 1024;
pub fn files(comptime File: type) []const File {
    return comptime &[_]File{
        .{
            .path = "/assets/empty.000000000000000000000000000000e0.css",
            .content_type = "text/css; charset=utf-8",
            .digest = 0xe0,
            .bytes = "",
        },
        .{
            .path = "/assets/fonts/huge.000000000000000000000000000000f4.woff2",
            .content_type = "font/woff2",
            .digest = 0xf4,
            .bytes = file_pattern(file_huge_size, 3),
        },
        .{
            .path = "/assets/large.000000000000000000000000000000f2.png",
            .content_type = "image/png",
            .digest = 0xf2,
            .bytes = file_pattern(file_large_size, 2),
        },
        .{
            .path = "/assets/piece/exact.000000000000000000000000000000a1.txt",
            .content_type = "text/plain; charset=utf-8",
            .digest = 0xa1,
            .bytes = file_pattern(file_piece_size, 5),
        },
        .{
            .path = "/assets/piece/less.000000000000000000000000000000a0.txt",
            .content_type = "text/plain; charset=utf-8",
            .digest = 0xa0,
            .bytes = file_pattern(file_piece_size - 1, 4),
        },
        .{
            .path = "/assets/piece/more.000000000000000000000000000000a2.txt",
            .content_type = "text/plain; charset=utf-8",
            .digest = 0xa2,
            .bytes = file_pattern(file_piece_size + 1, 6),
        },
        .{
            .path = "/assets/small.000000000000000000000000000000f1.css",
            .content_type = "text/css; charset=utf-8",
            .digest = 0xf1,
            .bytes = file_small_bytes,
        },
        .{
            .path = std.fmt.comptimePrint("/kissly-{x:0>32}.js", .{engine_build}),
            .content_type = "text/javascript; charset=utf-8",
            .digest = engine_build,
            .bytes = file_pattern(file_engine_size, 1),
        },
    };
}

/// `size` bytes no piece of which is the piece before it: a block of a
/// prime length, repeated, so that a byte lost, sent twice or sent out
/// of place at any boundary of a buffer changes what is received. A
/// block and not `size` steps: compile time is paid by every build of
/// the simulation.
fn file_pattern(comptime size: usize, comptime salt: u8) []const u8 {
    comptime {
        const block_size = 4099;
        @setEvalBranchQuota(block_size * 8);
        var block: [block_size]u8 = undefined;
        for (&block, 0..) |*byte, index| {
            byte.* = @truncate((index *% 2654435761) >> 7 ^ (index >> 3) ^ salt);
        }
        const whole = block ** (size / block_size) ++ block[0 .. size % block_size].*;
        assert(whole.len == size);
        const bytes = whole;
        return &bytes;
    }
}

/// The crons: the example's (`purge_login_codes`, every minute), and a
/// second for the tests of two crons (`sim_sidecar_cron.zig`):
/// `list_items`, an operation the registry keeps with no handler and no
/// route, so no request reaches it. Its prefetch is one query for one
/// row (`cron_second_sql`), for the test of one that finds two, and it
/// is taken for a mutation (an operation the scan has no handler for
/// is). Every two minutes, and before the example's in the table (its
/// operation value is lower): the two are due together at start, and
/// the tie goes to the table's order.
pub const cron_second: Operation = .list_items;
pub const cron_second_interval_ms = 120_000;
pub const cron_second_sql = "SELECT id FROM collections";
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
    assert(specs[@intFromEnum(live_operation)] != null);
    specs[@intFromEnum(live_operation_two_trips)] = null;
    specs[@intFromEnum(cron_second)] = .{ .queries = &.{.{
        .sql = cron_second_sql,
        .mode = .query,
        .params = &.{},
        .key = "newest",
    }} };
    return specs;
}

/// The native operation's entry in the table of native handlers,
/// written as the scanner writes one (`handlers` in a project file):
/// each phase is the function under its annotation, wherever it is and
/// whatever it is called. `native_handler` also has a `handle`, bound to
/// nothing, which would end every native test of the simulation if the
/// framework ever called a phase by its name.
pub const handlers = struct {
    pub const cancel_order = struct {
        pub const route = native_handler.cancel_accept;
        pub const prefetch = native_handler.cancel_load;
        pub const handle = native_handler.cancel_commit;
        pub const render = native_handler.cancel_page;
    };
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
    /// (`render_len` is then unused): a page with line breaks, for an
    /// event's data lines.
    pub var render_page: ?[]const u8 = null;
    /// Whether the handle writes its row (and the updates). False for
    /// a mutation whose handle returns and changes nothing, as a
    /// refusal does: its commit keeps no write.
    pub var write_row: bool = true;
    /// The session change the handle answers.
    pub var session: tiger_web.message.SessionChange = .none;
    /// Who the last run of the handle was told is asking.
    pub var identity_seen: ?tiger_web.message.Identity = null;
    /// The time (`ctx.fw.now`, seconds) the last run's handle and render had.
    pub var now_handle: i64 = 0;
    pub var now_render: i64 = 0;
    /// The seed of the last run's `ctx.fw.random`, and the id it gave
    /// for "native" in the handle and in the render.
    pub var random_seed_seen: ?[32]u8 = null;
    pub var random_id_handle: u128 = 0;
    pub var random_id_render: u128 = 0;
    /// When set, the handle is a read-modify-write of one account, for
    /// the mutation turn's fuzzer (`mutation_turn_fuzz.zig`): the
    /// prefetch reads a row of `products`, the handle writes its
    /// version plus one and who wrote it (`native_rmw_sql`), and the
    /// render shows the version it read. Nothing else of the script
    /// applies, and nothing is dispatched.
    pub var read_modify_write: bool = false;

    pub fn reset() void {
        dispatch_count = 1;
        body_text_len = 0;
        update_text_lens = &.{};
        render_len = 0;
        render_page = null;
        write_row = true;
        session = .none;
        identity_seen = null;
        now_handle = 0;
        now_render = 0;
        random_seed_seen = null;
        random_id_handle = 0;
        random_id_render = 0;
        read_modify_write = false;
    }
};

/// The read-modify-write mode's request: its id is the account's id in
/// the high 64 bits (an account's id has none in the low ones) and the
/// request's tag in the low 64 bits, so that what the log records of
/// the write names the request it came from. Both are written as 32
/// lowercase hex digits, as the server gives a sidecar an id.
pub const native_rmw_tag_mask: u128 = std.math.maxInt(u64);
pub const native_rmw_read_sql = "SELECT inventory, version FROM products WHERE id = ?1;";
pub const native_rmw_sql = "UPDATE products SET version = ?2, description = ?3 WHERE id = ?1;";

/// The page the read-modify-write render shows: the tag and the
/// version it read, each as 32 hex digits.
pub const native_rmw_page_head = "<div>native ";
pub const native_rmw_page_len = native_rmw_page_head.len + 32 + 1 + 32 + "</div>".len;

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

    /// Empty but in the read-modify-write mode.
    pub const Prefetch = struct {
        rmw: ?struct {
            account_id: u128,
            tag: u64,
            /// Null when no account has the id.
            row: ?RmwRow,
        } = null,
    };

    const RmwRow = struct { inventory: i64, version: i64 };

    pub const Context = tiger_web.handler.HandlerContextType(
        Prefetch,
        void,
        tiger_web.message.Identity,
        enum { ok },
    );

    pub fn cancel_accept(params: tiger_web.parse.RouteParams, body: []const u8) ?Message {
        _ = body;
        const id = stdx.parse_uuid(params.get("id") orelse return null) orelse
            return null;
        return Message.init(native_operation, id, {});
    }

    pub fn cancel_load(storage: anytype, msg: *const Message) ?Prefetch {
        if (!native_script.read_modify_write) return .{};
        const account_id = msg.id & ~native_rmw_tag_mask;
        const tag: u64 = @intCast(msg.id & native_rmw_tag_mask);
        assert(account_id != 0);
        assert(tag != 0);
        var id_hex: [32]u8 = undefined;
        stdx.write_uuid_to_buf(&id_hex, account_id);
        return .{ .rmw = .{
            .account_id = account_id,
            .tag = tag,
            .row = storage.query(RmwRow, native_rmw_read_sql, .{@as([]const u8, &id_hex)}),
        } };
    }

    /// The version read, plus one, and the request's tag as who wrote
    /// it: the new value is a function of the value read.
    fn handle_read_modify_write(ctx: Context, db: anytype) tiger_web.state_machine.HandleResult {
        assert(native_script.dispatch_count == 0);
        const rmw = ctx.prefetched.rmw.?;
        const row = rmw.row orelse return .{};
        assert(row.version >= 1);
        var id_hex: [32]u8 = undefined;
        stdx.write_uuid_to_buf(&id_hex, rmw.account_id);
        var tag_hex: [32]u8 = undefined;
        stdx.write_uuid_to_buf(&tag_hex, rmw.tag);
        db.execute(native_rmw_sql, .{
            @as([]const u8, &id_hex),
            row.version + 1,
            @as([]const u8, &tag_hex),
        });
        return .{};
    }

    fn render_read_modify_write(ctx: Context) []const u8 {
        const rmw = ctx.prefetched.rmw.?;
        const row = rmw.row orelse return "<div>native missing</div>";
        const page = ctx.render_buf[0..native_rmw_page_len];
        var pos: usize = 0;
        stdx.copy_disjoint(.exact, u8, page[0..native_rmw_page_head.len], native_rmw_page_head);
        pos += native_rmw_page_head.len;
        stdx.write_uuid_to_buf(page[pos..][0..32], rmw.tag);
        pos += 32;
        page[pos] = ' ';
        pos += 1;
        stdx.write_uuid_to_buf(page[pos..][0..32], @as(u128, @intCast(row.version)));
        pos += 32;
        stdx.copy_disjoint(.exact, u8, page[pos..], "</div>");
        return page;
    }

    pub fn cancel_commit(ctx: Context, db: anytype) tiger_web.state_machine.HandleResult {
        if (native_script.read_modify_write) return handle_read_modify_write(ctx, db);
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
        native_script.now_handle = ctx.fw.now;
        native_script.random_seed_seen = ctx.fw.random.seed;
        native_script.random_id_handle = ctx.fw.random.id("native");
        if (!native_script.write_row) {
            assert(native_script.update_text_lens.len == 0);
            return .{ .session = native_script.session };
        }
        db.execute(native_insert_sql, .{ @as(u128, native_run), native_insert_name });
        native_changes += 1;
        for (native_script.update_text_lens) |text_len| {
            db.execute(native_update_sql, .{
                @as(u128, native_run),
                @as([]const u8, native_update_text[0..text_len]),
            });
            native_changes += 1;
        }
        return .{ .session = native_script.session };
    }

    pub fn cancel_page(ctx: Context) []const u8 {
        if (native_script.read_modify_write) return render_read_modify_write(ctx);
        native_script.random_id_render = ctx.fw.random.id("native");
        native_script.now_render = ctx.fw.now;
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

    /// A decoy: named as the phase, and bound to nothing (`handlers`
    /// binds `cancel_commit`). The framework calls the function the
    /// table binds, never one by its name.
    pub fn handle(ctx: Context, db: anytype) tiger_web.state_machine.HandleResult {
        _ = ctx;
        _ = db;
        @panic("native_handler.handle is bound to no phase, and was called");
    }
};

/// Runs of the native handle since the process began: the id of the
/// row each writes.
pub var native_run: u32 = 0;

/// Rows the native handle's statements changed since the process began,
/// committed or rolled back: each statement changes its one row (the
/// insert a new id's, an update that row). What SQLite's
/// `total_changes()` moved by for them, for a test that accounts for
/// every change.
pub var native_changes: u64 = 0;
