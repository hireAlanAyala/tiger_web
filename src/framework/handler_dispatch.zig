//! Handler dispatch and PrefetchCache for the unified pipeline, for any
//! project.
//!
//! A project's native (Zig) handlers reach the framework as one table,
//! `handlers`, which the scanner writes into the project file: a struct
//! with a declaration per native operation, named for the operation,
//! whose value is a struct of the operation's four phases, `route`,
//! `prefetch`, `handle` and `render`. Each is the function under that
//! phase's annotation, wherever it is and whatever it is called (Zig
//! requires string literals for an import, so the table cannot be
//! derived); a `[handle]` written with no function under it is `null`
//! (`handler.handle_skipped`).
//!
//! Everything else is derived from the table here at comptime: an
//! operation with no entry runs in the sidecar, and its slot in the
//! cache union is `void`; an operation's prefetch type and Context are
//! read from its bound functions' signatures (`handler.PrefetchType`,
//! `handler.ContextType`); and the dispatch functions use `inline else`,
//! so there are no per-operation switch arms to maintain.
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

/// `handlers`: the project's table of native handlers, by operation.
/// `HandleResult`: what a handler's `handle` returns.
pub fn HandlerDispatchType(
    comptime Operation: type,
    comptime Message: type,
    comptime Status: type,
    comptime HandleResult: type,
    comptime handlers: type,
) type {
    return struct {
        /// Returns true if the operation is handled by a sidecar runtime (not native Zig).
        /// Derived at comptime: if the operation has no entry in
        /// `handlers`, it's sidecar-only.
        pub fn is_sidecar_operation(comptime op: Operation) bool {
            if (op == .root) return true;
            return !@hasDecl(handlers, @tagName(op));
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

        /// An operation's entry in `handlers`, its four bound phases, at
        /// comptime; `void` for an operation the sidecar handles.
        pub fn HandlerType(comptime op: Operation) type {
            if (comptime is_sidecar_operation(op)) return void;
            return @field(handlers, @tagName(op));
        }

        /// PrefetchCache — tagged union of what each operation's prefetch
        /// returns (`handler.PrefetchType`).
        pub const PrefetchCache = blk: {
            const fields = @typeInfo(Operation).@"enum".fields;
            // Reading a bound prefetch's signature takes a few hundred
            // branches (`handler.PrefetchType`).
            @setEvalBranchQuota(1_000 + fields.len * 1_000);
            var union_fields: [fields.len]std.builtin.Type.UnionField = undefined;
            for (fields, 0..) |f, i| {
                const op: Operation = @enumFromInt(f.value);
                const H = HandlerType(op);
                union_fields[i] = .{
                    .name = f.name,
                    .type = if (H == void) void else handler.PrefetchType(H),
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

        /// Phase 1: dispatch to the function under the operation's
        /// `[prefetch]`.
        pub fn dispatch_prefetch(ro: anytype, msg: *const Message) ?PrefetchCache {
            return switch (msg.operation) {
                inline else => |comptime_op| {
                    const H = comptime HandlerType(comptime_op);
                    if (H == void) unreachable;
                    const result = H.prefetch(ro, msg) orelse return null;
                    return @unionInit(PrefetchCache, @tagName(comptime_op), result);
                },
            };
        }

        /// Phase 2: dispatch to the function under the operation's
        /// `[handle]`. The handle runs in `dispatches`, the scope its
        /// `worker.<name>(...)` calls are recorded in; the caller reads
        /// the scope afterwards. A skipped `[handle]` runs nothing and
        /// answers `HandleResult{}` (status `ok`, no session change), in
        /// a scope begun and ended all the same, so the caller reads an
        /// empty one.
        pub fn dispatch_execute(
            cache: PrefetchCache,
            msg: Message,
            fw: anytype,
            db: anytype,
            dispatches: *worker.DispatchScope,
        ) HandleResult {
            return switch (msg.operation) {
                inline else => |comptime_op| {
                    const H = comptime HandlerType(comptime_op);
                    if (H == void) unreachable;
                    if (comptime handler.handle_skipped(H)) {
                        worker.run_begin(dispatches);
                        defer worker.run_end(dispatches);

                        return HandleResult{};
                    } else {
                        const Context = comptime handler.ContextType(H);
                        const Body = Context.BodyType;
                        const ctx = Context{
                            .prefetched = @field(cache, @tagName(comptime_op)),
                            .body = if (Body == void) {} else msg.body_as(Body),
                            .fw = fw,
                            .render_buf = &.{},
                        };
                        worker.run_begin(dispatches);
                        defer worker.run_end(dispatches);

                        return H.handle(ctx, db);
                    }
                },
            };
        }

        /// Phase 3: dispatch to the function under the operation's
        /// `[render]`.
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
                    const H = comptime HandlerType(comptime_op);
                    if (H == void) unreachable;
                    const Context = comptime handler.ContextType(H);
                    const prefetched = @field(cache, @tagName(comptime_op));
                    const HandlerStatus = Context.StatusType;
                    const ctx = Context{
                        .prefetched = prefetched,
                        .body = if (Context.BodyType == void) {} else undefined,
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

        // Comptime safety: every entry of the table is the four phases
        // with the right signatures (`ValidateHandlerType`). This restores
        // the exhaustive safety that per-operation switches provided. What
        // the fuzzer asks of a native operation (its message generator,
        // and a validity check of a struct body) is the fuzzer's to ask,
        // of the project's fuzz hooks, not the table's.
        comptime {
            const fields = @typeInfo(Operation).@"enum".fields;
            @setEvalBranchQuota(1_000 + fields.len * 2_000);
            for (fields) |f| {
                const op: Operation = @enumFromInt(f.value);
                if (is_sidecar_operation(op)) continue;
                handler.ValidateHandlerType(HandlerType(op), op, Message, HandleResult);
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
