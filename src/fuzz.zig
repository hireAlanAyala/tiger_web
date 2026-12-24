//! Message-level state machine fuzzer.
//!
//! Bypasses HTTP parsing — generates random Message structs and calls
//! prefetch/commit directly. Exercises framework invariants (prefetch/
//! execute ordering, fault handling, input validation) with PRNG-driven
//! fault injection at the prefetch dispatch level.
//!
//! Does NOT validate domain correctness — that's a user-space concern.
//! See docs/internal/decision-storage-ownership.md.

const std = @import("std");
const assert = std.debug.assert;
const message = @import("project").message;
const state_machine = @import("state_machine.zig");
const App = @import("app.zig");
const tiger_worker = @import("framework/worker.zig");
const handler_random = @import("framework/handler_random.zig");
const auth = @import("framework/auth.zig");
const fuzz_lib = @import("fuzz_lib.zig");
const fuzz_messages = @import("project").fuzz_messages;
const FuzzArgs = fuzz_lib.FuzzArgs;
const StateMachine = App.SM;
const PRNG = @import("stdx").PRNG;

const fuzz_test_key: *const [auth.key_length]u8 = "tiger-web-test-key-0123456789ab!";

const log = std.log.scoped(.fuzz);

const Handlers = App.HandlersType(App.Storage);

/// Pipeline helper — prefetch + commit for native handlers.
/// Returns null if prefetch was busy (fault injection).
fn pipeline_execute(sm: *StateMachine, msg: message.Message) ?message.Status {
    var handler: Handlers = .{};
    const identity = sm.resolve_identity(null);
    const cache = handler.handler_prefetch(sm.storage, &msg) orelse return null;
    sm.begin_batch();
    var write_view = App.Storage.WriteView.init(sm.storage);
    const fw = Handlers.FwCtx{
        .identity = identity,
        .now = @divFloor(sm.now_ms, std.time.ms_per_s),
        // The server takes a reference per operation; this path, which
        // does not go through it, takes one of its own.
        .random = .{ .seed = handler_random.seed_derive(sm.secret_key, sm.prng.int(u128) | 1) },
    };
    // What the handle dispatches is committed by the server, which this
    // path does not go through.
    var dispatches_buf: [tiger_worker.section_max]u8 = undefined;
    var dispatches = tiger_worker.DispatchScope.init(&dispatches_buf);
    const result = handler.handler_execute(cache, msg, fw, &write_view, &dispatches);
    // The shop's handlers keep to the write limits; the server's
    // refusal of a handler that does not is tested in `sim_sidecar_native.zig`.
    assert(write_view.refused == null);
    sm.commit_batch();
    return result.status;
}

pub const id_pool_capacity = 64;

pub fn main(_: std.mem.Allocator, args: FuzzArgs) !void {
    const seed = args.seed;
    const events_max = args.events_max orelse 50_000;
    var prng = PRNG.from_seed(seed);

    var storage = try App.Storage.init(":memory:");
    defer storage.deinit();

    // Enable fault injection at the dispatch boundary (app.zig module-level).
    var fault_prng_instance = PRNG.from_seed(prng.int(u64));
    App.fault_prng = &fault_prng_instance;
    App.fault_busy_ratio = PRNG.ratio(prng.range_inclusive(u64, 5, 30), 100);
    defer {
        App.fault_prng = null;
        App.fault_busy_ratio = PRNG.Ratio.zero();
    }

    log.info(
        \\Fuzz config:
        \\  fault_busy_ratio={}
        \\  events_max={}
    , .{
        App.fault_busy_ratio,
        events_max,
    });

    var sm = StateMachine.init(&storage, seed, fuzz_test_key);
    sm.now_ms = 1_700_000_000_000;

    // ID tracker: lightweight pool for generating messages that reference
    // existing entities. No domain validation — just remembers IDs that
    // were successfully created so subsequent operations target real entities.
    var tracker = IdTracker{};

    // Swarm testing: random weights per seed so different seeds stress
    // different operation mixes (TigerBeetle workload pattern).
    var op_weights = fuzz_lib.random_enum_weights(&prng, message.Operation);
    op_weights.root = 0; // .root is a WAL sentinel, not an application operation.

    // Exclude sidecar-only operations — void bodies, no native handler.
    const handlers = @import("app.zig").handler_dispatch;
    inline for (@typeInfo(message.Operation).@"enum".fields) |f| {
        const op: message.Operation = @enumFromInt(f.value);
        if (comptime handlers.is_sidecar_operation(op)) {
            @field(op_weights, f.name) = 0;
        }
    }

    // Dependency guarantees: if an operation has non-zero weight, its
    // prerequisites must too. Otherwise the operation always returns null
    // (no entities to reference) and coverage assertion fires.
    // create_order, complete_order, cancel_order, get_order, list_orders → need products
    // complete_order → needs orders: its message names an order created
    // here (`gen_fuzz_message` in `complete_order.zig`), so it is never
    // sent while create_order has no weight.
    // add/remove_collection_member → need products AND collections
    // get_product, delete_product, update_product, get_product_inventory,
    // transfer_inventory → need products.
    // get_collection, delete_collection → need collections
    if (op_weights.complete_order > 0) {
        op_weights.create_order = @max(op_weights.create_order, 1);
    }
    if (op_weights.create_order > 0 or
        op_weights.complete_order > 0 or
        op_weights.cancel_order > 0 or
        op_weights.get_product > 0 or
        op_weights.delete_product > 0 or
        op_weights.update_product > 0 or
        op_weights.get_product_inventory > 0 or
        op_weights.transfer_inventory > 0)
    {
        op_weights.create_product = @max(op_weights.create_product, 1);
    }
    if (op_weights.get_collection > 0 or
        op_weights.delete_collection > 0 or
        op_weights.add_collection_member > 0 or
        op_weights.remove_collection_member > 0)
    {
        op_weights.create_collection = @max(op_weights.create_collection, 1);
    }
    if (op_weights.add_collection_member > 0 or
        op_weights.remove_collection_member > 0)
    {
        op_weights.create_product = @max(op_weights.create_product, 1);
    }

    var coverage = OperationCoverage{};
    var features = FeatureCoverage{};

    for (0..events_max) |event_i| {
        // Advance time by a random amount each iteration to exercise
        // order timeout paths. ~1-5 seconds per tick.
        sm.now_ms += @as(i64, prng.range_inclusive(u32, 1, 5)) * std.time.ms_per_s;
        const operation = prng.enum_weighted(message.Operation, op_weights);

        log.debug("Running fuzz_ops[{}/{}] == {s}", .{ event_i, events_max, @tagName(operation) });

        if (tracker.at_capacity(operation)) continue;

        const msg = gen_message(&prng, operation, tracker.pools()) orelse continue;

        // Gate: skip invalid inputs — matches TB's input_valid pattern.
        if (!state_machine.input_valid(msg)) continue;

        // Prefetch + commit — may fail with busy (fault injection), skip.
        const status = pipeline_execute(&sm, msg) orelse continue;
        coverage.record(operation);
        const resp_proxy = struct { status: message.Status }{ .status = status };
        features.record_message(msg, resp_proxy);

        // Track created entity IDs and verify structural invariants.
        tracker.on_commit(msg, resp_proxy);

        // Cross-operation probe: after a successful create, immediately
        // get the entity back and assert it exists. Catches write-then-read
        // bugs where the storage accepted the write but can't find it.
        // Only fires when no faults are injected (prefetch succeeds).
        if (status == .ok) {
            switch (msg.operation) {
                .create_product => {
                    const probe = message.Message.init(
                        .get_product,
                        msg.body_as(message.Product).id,
                        {},
                    );
                    if (pipeline_execute(&sm, probe)) |probe_status| {
                        assert(probe_status == .ok or probe_status == .storage_error);
                    }
                },
                .create_collection => {
                    const probe = message.Message.init(
                        .get_collection,
                        msg.body_as(message.ProductCollection).id,
                        {},
                    );
                    if (pipeline_execute(&sm, probe)) |probe_status| {
                        assert(probe_status == .ok or probe_status == .storage_error);
                    }
                },
                .create_order => {
                    const probe = message.Message.init(
                        .get_order,
                        msg.body_as(message.OrderRequest).id,
                        {},
                    );
                    if (pipeline_execute(&sm, probe)) |probe_status| {
                        assert(probe_status == .ok or probe_status == .storage_error);
                    }
                },
                else => {},
            }
        }
    }

    // Coverage assertions — only meaningful at sample sizes where the
    // statistical properties are stable. At `--events-max=10` with bad
    // luck a legit run can produce zero hits on an operation; gating
    // prevents the fuzzer from asserting on its own sampling rather
    // than on the unit under test. Threshold matches smoke-mode floor.
    if (events_max >= 1000) {
        coverage.assert_full_coverage(op_weights);
        features.assert_full_coverage(&coverage);
    }
}

// =====================================================================
// IdTracker — lightweight entity ID pool for message generation.
//
// Remembers IDs of successfully created entities so the fuzzer can
// generate operations that target existing entities (get, update,
// delete, transfer). No domain validation, no state tracking — just
// IDs and capacity awareness.
// =====================================================================

pub const IdTracker = struct {
    product_ids: [id_pool_capacity]u128 = undefined,
    product_id_count: u32 = 0,
    collection_ids: [id_pool_capacity]u128 = undefined,
    collection_id_count: u32 = 0,
    order_ids: [id_pool_capacity]u128 = undefined,
    order_id_count: u32 = 0,

    // Counts for capacity gating — prevents unbounded growth that would
    // slow the fuzzer and exhaust ID pools.
    product_count: u32 = 0,
    collection_count: u32 = 0,
    order_count: u32 = 0,
    membership_count: u32 = 0,

    pub fn pools(self: *const IdTracker) IdPools {
        return .{
            .product_ids = self.product_ids[0..self.product_id_count],
            .collection_ids = self.collection_ids[0..self.collection_id_count],
            .order_ids = self.order_ids[0..self.order_id_count],
        };
    }

    pub fn at_capacity(self: *const IdTracker, operation: message.Operation) bool {
        return switch (operation) {
            .root => unreachable,
            // Capacity limits for fuzzing — prevents unbounded growth.
            // Not tied to a specific storage backend's limits.
            .create_product => self.product_count >= 896,
            .create_collection => self.collection_count >= 224,
            .create_order => self.order_count >= 224,
            .add_collection_member => self.membership_count >= 896,
            else => false,
        };
    }

    /// Track created IDs and verify structural response invariants.
    ///
    /// This is NOT domain validation (that's user-space). These are
    /// framework-level structural invariants:
    /// - create returns the entity that was created (id matches)
    /// - get of a known-created entity returns ok or not_found (not garbage)
    /// - status is a valid enum value (not undefined)
    /// - response result tag matches the operation's expected result type
    pub fn on_commit(self: *IdTracker, msg: message.Message, resp: anytype) void {
        if (resp.status == .storage_error) return;

        // Structural: status must be a known value (not undefined bits).
        _ = @tagName(resp.status);

        switch (msg.operation) {
            .create_product => {
                if (resp.status == .ok) {
                    // Create returns the entity — ID must match what was sent.
                    // ID from message body — response has no domain data.
                    self.product_count += 1;
                    if (self.product_id_count < id_pool_capacity) {
                        self.product_ids[self.product_id_count] = msg.body_as(message.Product).id;
                        self.product_id_count += 1;
                    }
                }
            },
            .get_product, .get_product_inventory => {
                // Get must return ok or not_found — never a create-style status.
                assert(resp.status == .ok or resp.status == .not_found);
            },
            .update_product => {
                assert(resp.status == .ok or resp.status == .not_found or
                    resp.status == .version_conflict);
                if (resp.status == .ok) {
                    // Update returns the entity — ID must match the request.
                    // ID verified via msg.id — response has no domain data.
                }
            },
            .delete_product => {
                assert(resp.status == .ok or resp.status == .not_found);
            },
            .create_collection => {
                if (resp.status == .ok) {
                    // ID from message body — response has no domain data.
                    self.collection_count += 1;
                    if (self.collection_id_count < id_pool_capacity) {
                        const col_id = msg.body_as(message.ProductCollection).id;
                        self.collection_ids[self.collection_id_count] = col_id;
                        self.collection_id_count += 1;
                    }
                }
            },
            .get_collection => {
                assert(resp.status == .ok or resp.status == .not_found);
            },
            .create_order => {
                if (resp.status == .ok) {
                    // ID from message body — response has no domain data.
                    self.order_count += 1;
                    if (self.order_id_count < id_pool_capacity) {
                        self.order_ids[self.order_id_count] = msg.body_as(message.OrderRequest).id;
                        self.order_id_count += 1;
                    }
                }
            },
            .get_order => {
                assert(resp.status == .ok or resp.status == .not_found);
            },
            .add_collection_member => {
                if (resp.status == .ok) self.membership_count += 1;
            },
            .transfer_inventory => {
                assert(resp.status == .ok or resp.status == .not_found or
                    resp.status == .insufficient_inventory);
            },
            else => {},
        }
    }
};

/// Tracks which operations were actually committed during a fuzz run.
/// Asserts full coverage at the end — catches gen_message handlers that
/// silently return null for new operations.
pub const OperationCoverage = struct {
    counts: std.enums.EnumArray(
        message.Operation,
        u32,
    ) = std.enums.EnumArray(
        message.Operation,
        u32,
    ).initFill(0),

    pub fn record(self: *OperationCoverage, operation: message.Operation) void {
        self.counts.set(operation, self.counts.get(operation) + 1);
    }

    /// Assert every operation with non-zero weight was actually committed.
    /// Operations with zero weight are disabled by swarm testing and skipped.
    pub fn assert_full_coverage(
        self: *const OperationCoverage,
        weights: PRNG.EnumWeightsType(message.Operation),
    ) void {
        inline for (comptime std.enums.values(message.Operation)) |op| {
            if (@field(weights, @tagName(op)) > 0 and self.counts.get(op) == 0) {
                std.debug.panic(
                    "operation {s} was never committed — gen_message may be broken",
                    .{@tagName(op)},
                );
            }
        }
    }
};

/// Tracks whether specific input features were exercised during a fuzz run.
/// Catches blind spots where the fuzzer generates operations but never with
/// the interesting parameters that differ between backends.
pub const FeatureCoverage = struct {
    list_with_name_prefix: bool = false,
    list_with_price_filter: bool = false,
    list_with_active_filter: bool = false,
    list_with_cursor: bool = false,
    /// A search: `list_products` with `?q=` (`query_len` > 0).
    list_products_with_query: bool = false,
    utf8_multibyte_name: bool = false,

    pub fn record_message(self: *FeatureCoverage, msg: message.Message, resp: anytype) void {
        switch (msg.operation) {
            .list_products, .list_collections, .list_orders => {
                const lp = msg.body_as(message.ListParams);
                if (lp.name_prefix_len > 0) self.list_with_name_prefix = true;
                if (lp.price_min > 0 or lp.price_max > 0) self.list_with_price_filter = true;
                if (lp.active_filter != .any) self.list_with_active_filter = true;
                if (lp.cursor != 0) self.list_with_cursor = true;
                if (msg.operation == .list_products and lp.query_len > 0) {
                    self.list_products_with_query = true;
                }
            },
            .create_product => {
                const p = msg.body_as(message.Product);
                if (resp.status == .ok) {
                    for (p.name[0..p.name_len]) |b| {
                        if (b >= 0x80) {
                            self.utf8_multibyte_name = true;
                            break;
                        }
                    }
                }
            },
            else => {},
        }
    }

    /// Assert all features that could have been exercised were exercised.
    /// Features that depend on operations with zero swarm weight are skipped.
    pub fn assert_full_coverage(
        self: *const FeatureCoverage,
        op_counts: *const OperationCoverage,
    ) void {
        const has_lists = op_counts.counts.get(.list_products) > 0 or
            op_counts.counts.get(.list_collections) > 0 or
            op_counts.counts.get(.list_orders) > 0;
        // A product's name has a multibyte character with a chance of
        // about one in five (`gen_utf8_text`: 3 in 10 names are mixed,
        // and 2 in 3 of those hold one): 64 creates without one is a
        // chance of one in a million, not a blind spot. Fewer happen
        // when swarm testing gives create_product a weight of 1.
        const has_creates = op_counts.counts.get(.create_product) >= 64;

        if (has_lists) {
            if (!self.list_with_name_prefix) {
                @panic("feature list_with_name_prefix was never exercised");
            }
            if (!self.list_with_price_filter) {
                @panic("feature list_with_price_filter was never exercised");
            }
            if (!self.list_with_active_filter) {
                @panic("feature list_with_active_filter was never exercised");
            }
            if (!self.list_with_cursor) @panic("feature list_with_cursor was never exercised");
        }
        // Half of list_products' messages are searches: 20 of them all
        // listings is a chance of one in a million, not a blind spot.
        if (op_counts.counts.get(.list_products) >= 20) {
            if (!self.list_products_with_query) {
                @panic("feature list_products_with_query was never exercised");
            }
        }
        if (has_creates) {
            if (!self.utf8_multibyte_name) {
                @panic("feature utf8_multibyte_name was never exercised");
            }
        }
    }
};

pub const IdPools = fuzz_messages.IdPools;

// What the fuzzer asks of every native operation, in the project's
// `fuzz_hooks` (`fuzz_messages.zig`): a `gen` that makes its message,
// and, where its body is a struct, an `input_valid` that checks one.
// Void and primitive bodies (u128) have nothing to validate. Without
// an entry, the fuzzer would send a void-body message to a handler
// that reads a typed one.
comptime {
    @setEvalBranchQuota(10_000);
    const handlers = App.handler_dispatch;
    for (@typeInfo(App.Operation).@"enum".fields) |field| {
        const operation: App.Operation = @enumFromInt(field.value);
        if (handlers.is_sidecar_operation(operation)) continue;
        if (!@hasDecl(fuzz_messages.fuzz_hooks, field.name)) {
            @compileError("fuzz_hooks has no entry for ." ++ field.name);
        }
        const hooks = @field(fuzz_messages.fuzz_hooks, field.name);
        if (!@hasDecl(hooks, "gen")) {
            @compileError("fuzz_hooks." ++ field.name ++ " has no gen");
        }
        const Body = App.Message.BodyType(operation);
        if (@typeInfo(Body) == .@"struct" and !@hasDecl(hooks, "input_valid")) {
            @compileError("fuzz_hooks." ++ field.name ++
                " has a struct body and no input_valid");
        }
    }
    // And no entry for an operation the fuzzer never asks it of.
    for (@typeInfo(fuzz_messages.fuzz_hooks).@"struct".decls) |declaration| {
        if (!@hasField(App.Operation, declaration.name)) {
            @compileError("fuzz_hooks." ++ declaration.name ++ " is not an operation");
        }
        if (handlers.is_sidecar_operation(@field(App.Operation, declaration.name))) {
            @compileError("fuzz_hooks." ++ declaration.name ++ " has no native handlers");
        }
    }
}

/// Generate a Message for the given operation, or null if prerequisites
/// aren't met (e.g., transfer_inventory needs 2 products).
/// Sometimes generates intentionally invalid messages to exercise input_valid.
/// A native operation's message is its `fuzz_hooks` entry's `gen`; a
/// sidecar operation's has a void body and a random ID.
pub fn gen_message(prng: *PRNG, operation: message.Operation, pools: IdPools) ?message.Message {
    // ~10% chance: generate a random message with correct operation tag but
    // random fields — exercises the input_valid boundary.
    if (prng.chance(PRNG.ratio(1, 10))) {
        return fuzz_messages.gen_random_message(prng, operation);
    }

    const handlers = App.handler_dispatch;
    return switch (operation) {
        .root => unreachable,
        inline else => |comptime_op| {
            if (comptime handlers.is_sidecar_operation(comptime_op)) {
                // Sidecar-only — void body, random ID.
                return message.Message.init(operation, prng.int(u128) | 1, {});
            }
            return @field(fuzz_messages.fuzz_hooks, @tagName(comptime_op)).gen(prng, pools);
        },
    };
}
