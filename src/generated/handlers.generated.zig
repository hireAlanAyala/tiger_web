// Handler dispatch and PrefetchCache for the unified pipeline.
//
// Comptime dispatch: the per-operation import table is explicit (Zig
// requires string literals for @import), but the dispatch functions
// use `inline else` — no per-operation switch arms to maintain.
//
// When adding a new native Operation: add it to handler_imports and
// ensure a handlers/{name}.zig file exists. The dispatch functions
// and PrefetchCache auto-derive from the import table.
//
// When adding a sidecar-only Operation: add it to is_sidecar_operation.
//
// PROVENANCE NOTE (2026-05-09, substep 2.4-prep): despite the
// `.generated.zig` suffix, this file is currently hand-maintained.
// The scanner's `emit_handlers_zig` (`src/annotation_scanner.zig`)
// emits a different shape (runtime switch over Operation) and is NOT
// run as part of `zig build scan`. Until the scanner is realigned to
// emit this shape, edits here must be by hand AND the corresponding
// emit_handlers_zig must be kept aware of the divergence. The
// `has_sidecar_handlers` constant below was added by hand; a future
// scanner-emit must reproduce it (or the scanner alignment must be
// done before the next regeneration).

const std = @import("std");
const message = @import("../message.zig");
const state_machine = @import("../state_machine.zig");

const Operation = message.Operation;
const Message = message.Message;
const Status = message.Status;

/// Runtime where each operation's handler executes. Mirrors the
/// `Runtime` enum in `src/annotation_scanner.zig:500` (the manifest's
/// `runtime` field is emitted via `@tagName` of the scanner's enum;
/// the dispatch code consumes the same tag names via this enum). Phase 2
/// of `runtime-topology.md` will extend the dispatch arms to comptime-
/// branch on this per operation.
pub const Runtime = enum {
    native,
    sidecar,
    // Polyglot future: `python`, `ruby`, etc. — added when adapters land.
};

/// Returns true if the operation is handled by a sidecar runtime (not native Zig).
/// Derived at comptime: if the operation has no entry in handler_imports, it's sidecar-only.
pub fn is_sidecar_operation(comptime op: Operation) bool {
    if (op == .root) return true;
    return !@hasDecl(handler_imports, @tagName(op));
}

/// True if ANY non-root operation routes to a sidecar runtime per the
/// manifest. Derived from `is_sidecar_operation` so the manifest is
/// the single source of truth (substep 2.4 first concrete step,
/// 2026-05-09).
///
/// CAVEAT: this is NOT equivalent to today's `App.sidecar_enabled` and
/// callsites have NOT been migrated. `App.sidecar_enabled` is a
/// deployment fact ("does this binary wire SHM machinery?"); this is a
/// per-op manifest fact ("does any op need sidecar transport?").
/// They disagree on `main` builds: workers (charge_payment,
/// process_image, send_order_email) have no Zig handlers so
/// `is_sidecar_operation == true`, making `has_sidecar_handlers`
/// `true` even though `main` is built with `sidecar_enabled=false`
/// and workers are non-functional there. The reconciliation is the
/// later substep; this constant is added now so the comptime
/// derivation exists before the rename.
pub const has_sidecar_handlers: bool = blk: {
    @setEvalBranchQuota(10_000);
    for (@typeInfo(Operation).@"enum".fields) |f| {
        const op: Operation = @enumFromInt(f.value);
        if (op == .root) continue;
        if (is_sidecar_operation(op)) break :blk true;
    }
    break :blk false;
};

/// Returns the runtime that hosts each operation's handler. Comptime
/// function — value is known at compile time, allowing dispatch sites
/// to comptime-branch and dead-strip the unused arm per operation.
/// Matches TB's pattern at `tigerbeetle/src/state_machine.zig:709`
/// (`fn from_operation(comptime operation: Operation)`).
pub fn runtime_for_op(comptime op: Operation) Runtime {
    if (comptime is_sidecar_operation(op)) return .sidecar;
    return .native;
}

/// Per-operation handler imports. Zig requires string literals for @import,
/// so this table is explicit. But the dispatch functions below use
/// `inline else` with this table — no per-operation switch arms.
/// Sidecar-only operations are NOT listed here — is_sidecar_operation
/// auto-derives from the absence of an import.
const handler_imports = struct {
    const create_product = @import("../handlers/create_product.zig");
    const get_product = @import("../handlers/get_product.zig");
    const list_products = @import("../handlers/list_products.zig");
    const update_product = @import("../handlers/update_product.zig");
    const delete_product = @import("../handlers/delete_product.zig");
    const get_product_inventory = @import("../handlers/get_product_inventory.zig");
    const transfer_inventory = @import("../handlers/transfer_inventory.zig");
    const create_order = @import("../handlers/create_order.zig");
    const get_order = @import("../handlers/get_order.zig");
    const list_orders = @import("../handlers/list_orders.zig");
    const complete_order = @import("../handlers/complete_order.zig");
    const cancel_order = @import("../handlers/cancel_order.zig");
    const search_products = @import("../handlers/search_products.zig");
    const create_collection = @import("../handlers/create_collection.zig");
    const get_collection = @import("../handlers/get_collection.zig");
    const list_collections = @import("../handlers/list_collections.zig");
    const delete_collection = @import("../handlers/delete_collection.zig");
    const add_collection_member = @import("../handlers/add_collection_member.zig");
    const remove_collection_member = @import("../handlers/remove_collection_member.zig");
    const page_load_dashboard = @import("../handlers/page_load_dashboard.zig");
    const page_load_login = @import("../handlers/page_load_login.zig");
    const request_login_code = @import("../handlers/request_login_code.zig");
    const verify_login_code = @import("../handlers/verify_login_code.zig");
    const logout = @import("../handlers/logout.zig");
};

/// Resolve the handler module for an operation at comptime.
pub fn HandlerModuleType(comptime op: Operation) type {
    if (comptime is_sidecar_operation(op)) return void;
    return @field(handler_imports, @tagName(op));
}

/// PrefetchCache — tagged union of handler Prefetch types.
pub const PrefetchCache = blk: {
    const fields = @typeInfo(Operation).@"enum".fields;
    var union_fields: [fields.len]std.builtin.Type.UnionField = undefined;
    for (fields, 0..) |f, i| {
        const op: Operation = @enumFromInt(f.value);
        const H = HandlerModuleType(op);
        union_fields[i] = .{
            .name = f.name,
            .type = if (H == void) void else H.Prefetch,
            .alignment = 0,
        };
    }
    break :blk @Type(.{
        .@"union" = .{
            .layout = .auto,
            .tag_type = Operation,
            .fields = &union_fields,
            .decls = &.{},
        },
    });
};

/// Phase 1: dispatch to handler.prefetch().
pub fn dispatch_prefetch(ro: anytype, msg: *const Message) ?PrefetchCache {
    return switch (msg.operation) {
        inline else => |comptime_op| {
            const H = comptime HandlerModuleType(comptime_op);
            if (H == void) unreachable;
            const result = H.prefetch(ro, msg) orelse return null;
            return @unionInit(PrefetchCache, @tagName(comptime_op), result);
        },
    };
}

/// Phase 2: dispatch to handler.handle().
pub fn dispatch_execute(
    cache: PrefetchCache,
    msg: Message,
    fw: anytype,
    db: anytype,
) state_machine.HandleResult {
    return switch (msg.operation) {
        inline else => |comptime_op| {
            const H = comptime HandlerModuleType(comptime_op);
            if (H == void) unreachable;
            const prefetched = @field(cache, @tagName(comptime_op));
            const ctx = H.Context{
                .prefetched = prefetched,
                .body = if (H.Context.BodyType == void) {} else msg.body_as(H.Context.BodyType),
                .fw = fw,
                .render_buf = &.{},
            };
            return H.handle(ctx, db);
        },
    };
}

/// Phase 3: dispatch to handler.render().
pub fn dispatch_render(
    cache: PrefetchCache,
    operation: Operation,
    status: Status,
    fw: anytype,
    render_buf: []u8,
    storage: anytype,
) []const u8 {
    return switch (operation) {
        inline else => |comptime_op| {
            const H = comptime HandlerModuleType(comptime_op);
            if (H == void) unreachable;
            const prefetched = @field(cache, @tagName(comptime_op));
            const HandlerStatus = H.Context.StatusType;
            const ctx = H.Context{
                .prefetched = prefetched,
                .body = if (H.Context.BodyType == void) {} else undefined,
                .fw = fw,
                .render_buf = render_buf,
                .status = map_status(HandlerStatus, status),
            };
            const render_fn_info = @typeInfo(@TypeOf(H.render)).@"fn";
            if (render_fn_info.params.len >= 2) {
                return H.render(ctx, storage);
            } else {
                return H.render(ctx);
            }
        },
    };
}

// Comptime safety: every native handler must export input_valid and
// gen_fuzz_message. Without these, the fuzzer silently falls through
// to the else arm and sends void-body messages to typed handlers.
// This restores the exhaustive safety that per-operation switches provided.
comptime {
    for (@typeInfo(Operation).@"enum".fields) |f| {
        const op: Operation = @enumFromInt(f.value);
        if (is_sidecar_operation(op)) continue;
        const H = HandlerModuleType(op);
        // Handlers with struct body types need input_valid for field validation.
        // Void and primitive bodies (u128) have nothing to validate.
        if (@hasDecl(H, "Context")) {
            const BT = H.Context.BodyType;
            if (BT != void and @typeInfo(BT) == .@"struct") {
                if (!@hasDecl(H, "input_valid"))
                    @compileError("native handler '" ++ f.name ++ "' must export pub fn input_valid");
            }
        }
        if (!@hasDecl(H, "gen_fuzz_message"))
            @compileError("native handler '" ++ f.name ++ "' must export pub fn gen_fuzz_message");
    }
}

fn map_status(comptime HandlerStatus: type, status: Status) HandlerStatus {
    if (HandlerStatus == Status) return status;
    const status_name = @tagName(status);
    inline for (@typeInfo(HandlerStatus).@"enum".fields) |f| {
        if (std.mem.eql(u8, f.name, status_name)) {
            return @enumFromInt(f.value);
        }
    }
    unreachable;
}
