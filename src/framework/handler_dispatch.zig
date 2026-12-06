//! Handler dispatch and PrefetchCache for the unified pipeline, for any
//! project.
//!
//! A project's native (Zig) handlers reach the framework as one table:
//! a struct with a declaration per operation, named for the operation,
//! whose value is the handler's module. The scanner writes that table
//! (`handler_imports` in the project file; Zig requires string literals
//! for an import, so it cannot be derived). Everything else is derived
//! from it here at comptime: an operation with no entry runs in the
//! sidecar, its slot in the cache union is `void`, and the dispatch
//! functions use `inline else`, so there are no per-operation switch
//! arms to maintain.
//!
//! The three kinds of project differ only in the table: every
//! operation native, none (a TypeScript project), or some.

const std = @import("std");
const handler = @import("handler.zig");
const worker = @import("worker.zig");

/// Runtime where each operation's handler executes. Mirrors the
/// `Runtime` enum in `src/annotation_scanner.zig` (the manifest's
/// `runtime` field is emitted via `@tagName` of the scanner's enum;
/// the dispatch code consumes the same tag names via this enum).
pub const Runtime = enum {
    native,
    sidecar,
    // Polyglot future: `python`, `ruby`, etc. — added when adapters land.
};

/// `handler_imports`: the project's table of native handler modules.
/// `HandleResult`: what a handler's `handle` returns.
pub fn HandlerDispatchType(
    comptime Operation: type,
    comptime Message: type,
    comptime Status: type,
    comptime HandleResult: type,
    comptime handler_imports: type,
) type {
    return struct {
        /// Returns true if the operation is handled by a sidecar runtime (not native Zig).
        /// Derived at comptime: if the operation has no entry in
        /// handler_imports, it's sidecar-only.
        pub fn is_sidecar_operation(comptime op: Operation) bool {
            if (op == .root) return true;
            return !@hasDecl(handler_imports, @tagName(op));
        }

        /// True if ANY non-root operation routes to a sidecar runtime per the
        /// manifest. Derived from `is_sidecar_operation` so the manifest is the
        /// single source of truth. Today `true` in every binary (workers are
        /// sidecar-runtime); a future binary with no sidecar handlers AND no
        /// workers can use this to comptime-gate the SHM transport plumbing.
        /// Runtime pairing is opt-in via `Server.sidecar_bus_wired`, set when
        /// `wire_sidecar` is called.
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

        /// Phase 2: dispatch to handler.handle(). The handle runs in
        /// `dispatches`, the scope its `worker.<name>(...)` calls are
        /// recorded in; the caller reads the scope afterwards.
        pub fn dispatch_execute(
            cache: PrefetchCache,
            msg: Message,
            fw: anytype,
            db: anytype,
            dispatches: *worker.DispatchScope,
        ) HandleResult {
            return switch (msg.operation) {
                inline else => |comptime_op| {
                    const H = comptime HandlerModuleType(comptime_op);
                    if (H == void) unreachable;
                    const prefetched = @field(cache, @tagName(comptime_op));
                    const Body = H.Context.BodyType;
                    const ctx = H.Context{
                        .prefetched = prefetched,
                        .body = if (Body == void) {} else msg.body_as(Body),
                        .fw = fw,
                        .render_buf = &.{},
                    };
                    worker.run_begin(dispatches);
                    defer worker.run_end(dispatches);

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

        // Comptime safety: every native handler has the four phases with
        // the right signatures (`ValidateHandlerType`), and exports
        // input_valid and gen_fuzz_message. Without these, the fuzzer silently falls through
        // to the else arm and sends void-body messages to typed handlers.
        // This restores the exhaustive safety that per-operation switches provided.
        comptime {
            for (@typeInfo(Operation).@"enum".fields) |f| {
                const op: Operation = @enumFromInt(f.value);
                if (is_sidecar_operation(op)) continue;
                const H = HandlerModuleType(op);
                handler.ValidateHandlerType(H, op, Message, HandleResult);
                // Handlers with struct body types need input_valid for field validation.
                // Void and primitive bodies (u128) have nothing to validate.
                const BT = H.Context.BodyType;
                if (BT != void and @typeInfo(BT) == .@"struct") {
                    if (!@hasDecl(H, "input_valid"))
                        @compileError("native handler '" ++ f.name ++
                            "' must export pub fn input_valid");
                }
                if (!@hasDecl(H, "gen_fuzz_message"))
                    @compileError("native handler '" ++ f.name ++
                        "' must export pub fn gen_fuzz_message");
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
    };
}
