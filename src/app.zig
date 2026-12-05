//! App — the domain binding consumed by the framework.
//!
//! Provides types, functions, and constants that the framework's ServerType
//! calls at comptime. The framework never switches on Operation — it reads
//! response fields and calls these functions.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const state_machine = @import("state_machine.zig");
const http = @import("framework/http.zig");
const auth = @import("framework/auth.zig");
const constants = @import("framework/constants.zig");
const marks = @import("framework/marks.zig");
const PRNG = @import("stdx").PRNG;

const log = marks.wrap_log(std.log.scoped(.app));

// Everything below is derived from the project: the module the build
// names `project`, whose root gives the scanner's generated names and,
// optionally, a body limit and a schema. Nothing here knows which
// project it is.
const project = @import("project.zig");
const project_shapes = @import("framework/project.zig");
const fw_message = @import("framework/message.zig");
const SqliteStorageType = @import("storage.zig").SqliteStorageType;
const HandlerDispatchType = @import("framework/handler_dispatch.zig").HandlerDispatchType;

pub const Operation = project.Operation;
pub const Status = project.Status;

/// The largest request body a `Message` carries. A project with Zig
/// handlers gives the size of its largest body type; the body of a
/// sidecar handler's request is the request's own bytes, so without
/// one the limit is the HTTP body limit.
pub const body_max = if (@hasDecl(project, "body_max")) project.body_max else http.body_max;

pub const Message = fw_message.MessageType(Operation, body_max, project.handler_imports);
pub const SessionAction = fw_message.SessionAction;
pub const PrefetchIdentity = fw_message.PrefetchIdentity;
pub const PipelineResponse = fw_message.PipelineResponseType(Status);

/// Handler dispatch — PrefetchCache, dispatch functions,
/// is_sidecar_operation: the framework's, derived from the scanner's
/// table of the project's native handlers.
pub const handler_dispatch = HandlerDispatchType(
    Operation,
    Message,
    Status,
    state_machine.HandleResult,
    project.handler_imports,
);
pub const PrefetchCache = handler_dispatch.PrefetchCache;

pub const Route = project_shapes.RouteType(Operation);

/// The route table: method and pattern to operation, most specific
/// first (the first match is the winner).
pub const routes: []const Route = project.routes(Route);

comptime {
    project_shapes.routes_check(routes);

    // Pair assertion across the two paths: the scanner hashed
    // operations.json at runtime and wrote the result next to the enum;
    // here the enum itself is hashed at comptime. A registry edited
    // without re-running the scanner fails to compile.
    assert(project.registry_checksum == protocol.registry_checksum(Operation));
}

/// The queries the server runs itself before a sidecar handler, by
/// operation value (see `framework/project.zig`).
///
/// The sidecar simulation forces this app's operations through the
/// sidecar and plays the TypeScript example's handlers, so it takes
/// that example's queries, numbered by this app's registry. Ends with
/// `sim_force_sidecar_dispatch`, when the simulation gets a project of
/// its own.
pub const prefetch_specs = if (sim_force_sidecar_dispatch)
    @import("generated/sim_sidecar_project.generated.zig")
        .prefetch_specs(project_shapes.PrefetchSpec)
else
    project.prefetch_specs(project_shapes.PrefetchSpec);

/// Handlers interface — passed to StateMachineType so the SM can call
/// handler dispatch without importing App. The SM is parameterized on
/// this type. It calls prefetch/execute through it. App defines the
/// implementation. Clean one-way dependency: App → SM, never SM → App.
///
/// The runtime `if (sidecar)` checks in handler_prefetch/execute/render
/// are intentional. The sidecar decision is a framework orchestration
/// concern (CALL/RESULT protocol, async epoll, state management), not
/// a dispatch concern. The dispatch (framework/handler_dispatch.zig)
/// is pure: handler module → function call. Moving the sidecar logic
/// into it would couple it to the protocol layer.
///
/// Fault injection configuration — module-level because single-threaded,
/// one message at a time. Set by sim/fuzz tests before running operations.
/// Production leaves these at defaults (no faults).
pub var fault_prng: ?*PRNG = null;
pub var fault_busy_ratio: PRNG.Ratio = PRNG.Ratio.zero();

// =====================================================================
// Handler type selection — two paths, intentionally.
//
// Native handlers (NativeHandlersType below) compile Zig handler code
// directly into the server binary. Zero overhead — function calls.
// 53K req/s.
//
// Sidecar handlers (SidecarHandlersType, Phase 2) implement the same
// interface but delegate to an external runtime via the message bus.
// Any language that speaks the sidecar protocol: TypeScript, Python,
// Rust, C, Go. With shared memory transport: ~34K req/s for native-
// compiled handlers (Rust/C/Go), ~25K for V8 (TypeScript).
//
// The two-path split is worth keeping. The complexity is contained
// entirely in the handler implementation files — the SM, server, and
// pipeline see ONE handler interface. The comptime selection is one
// line. Native handlers never pay sidecar overhead. Sidecar handlers
// get any-runtime flexibility.
//
// Future: dlopen for native-compiled handler plugins (Rust, C, Go)
// would reach near-native speed (~53K) without the sidecar protocol.
// That's additive — a third handler implementation behind the same
// interface.
// =====================================================================

/// Native handler dispatch — zero-size struct, all state external.
/// Instance methods take `self` for interface consistency.
pub fn HandlersType(comptime StorageParam: type) type {
    return struct {
        pub const Cache = PrefetchCache;
        pub const FwCtx = @import("framework/handler.zig")
            .FrameworkCtxType(PrefetchIdentity);

        pub fn is_handler_pending(_: *const @This()) bool {
            return false;
        }

        pub fn handler_prefetch(
            _: *@This(),
            storage: *StorageParam,
            msg: *const Message,
        ) ?PrefetchCache {
            if (fault_prng) |prng| {
                if (prng.chance(fault_busy_ratio)) {
                    log.mark.debug("storage: busy fault injected", .{});
                    return null;
                }
            }
            const ro = StorageParam.ReadView.init(storage);
            return handler_dispatch.dispatch_prefetch(ro, msg);
        }

        pub fn query_dispatch_fn(
            ctx: *anyopaque,
            sql: []const u8,
            params_buf: []const u8,
            param_count: u8,
            mode: protocol.QueryMode,
            out_buf: []u8,
        ) ?[]const u8 {
            const s: *StorageParam = @ptrCast(@alignCast(ctx));
            const ro = StorageParam.ReadView.init(s);
            return ro.query_raw(sql, params_buf, param_count, mode, out_buf);
        }

        pub fn handler_execute(
            _: *@This(),
            cache: PrefetchCache,
            msg: Message,
            fw: FwCtx,
            db: anytype,
        ) state_machine.HandleResult {
            return handler_dispatch.dispatch_execute(cache, msg, fw, db);
        }

        pub fn handler_route(
            _: *@This(),
            method: http.Method,
            raw_path: []const u8,
            body: []const u8,
        ) ?Message {
            const parse = @import("framework/parse.zig");

            const query_sep = std.mem.indexOfScalar(u8, raw_path, '?');
            const path = if (query_sep) |q| raw_path[0..q] else raw_path;
            const query_string = if (query_sep) |q| raw_path[q + 1 ..] else "";

            // Two dispatch shapes share one comptime table:
            //   - Production (`!constants.verify`): return on the first
            //     accepting handler. Routes are sorted by specificity at
            //     codegen time, so the first match is always the correct
            //     winner. This skips the trailing scan entirely — for a
            //     mid-table route (e.g., `GET /products/:id` at index 13
            //     of 24) we elide 11 wasted `match_route` calls per
            //     request.
            //   - Verify (`constants.verify`): walk the entire table and
            //     assert exactly one handler accepts. Catches the
            //     ambiguous-routes class (two patterns + handler-routes
            //     both claiming the same request) at fuzz/sim time.
            //
            // Same comptime-unrolled `inline for` either way; only the
            // post-match control flow differs.
            var result: ?Message = null;
            inline for (routes) |route| {
                if (method == route.method) {
                    if (parse.match_route(path, route.pattern)) |path_params| {
                        var params = path_params;
                        inline for (route.query_params) |qname| {
                            if (parse.query_param(query_string, qname)) |qval| {
                                params.keys[params.len] = qname;
                                params.values[params.len] = qval;
                                params.len += 1;
                            }
                        }

                        // A route is data; the native handler, if the
                        // operation has one, is found through the
                        // dispatch table. A sidecar operation's route
                        // function runs in the sidecar, not here.
                        const Handler = handler_dispatch.HandlerModuleType(route.operation);
                        if (Handler != void) {
                            if (Handler.route(params, body)) |msg| {
                                if (!constants.verify) return msg;
                                assert(result == null);
                                result = msg;
                            }
                        }
                    }
                }
            }
            return result;
        }

        pub fn handler_render(
            _: *@This(),
            cache: PrefetchCache,
            operation: Operation,
            status: Status,
            fw: FwCtx,
            render_buf: []u8,
            storage: anytype,
        ) ?[]const u8 {
            return handler_dispatch.dispatch_render(
                cache,
                operation,
                status,
                fw,
                render_buf,
                storage,
            );
        }

        /// Native handlers have no state — invariants is a no-op.
        pub fn invariants(_: *const @This()) void {}

        /// Native handlers have no state — reset is a no-op.
        pub fn reset_handler_state(_: *@This()) void {}

        /// Native handlers don't have a paired sidecar — close is a no-op.
        /// Kept for interface parity with sidecar-binding deployments
        /// that expect Handlers to expose `on_sidecar_close`.
        pub fn on_sidecar_close(_: *@This()) void {}
    };
}

// =====================================================================
// Comptime handler selection — two paths, one interface.
//
// Native handlers (in-process Zig) and sidecar handlers (external runtime
// via CALL/RESULT protocol over SHM transport) both implement the same
// Handlers interface.
//
// The server resolves HandlersForType(Storage, IO) and passes the concrete
// Handlers type to HandlersForType(Storage, IO). The SM never
// sees IO — it receives only the resolved Handlers type. This matches
// TB's pattern: the Replica resolves types, the SM is pure business logic.
// Tests use SM (native-only alias) — they don't need sidecar.
// =====================================================================

/// Construct SM — framework services (auth, transactions).
/// SM doesn't see handlers or tracer — those are on the server.
pub fn StateMachineWithType(comptime StorageParam: type) type {
    return state_machine.StateMachineType(StorageParam);
}

/// Build option: number of sidecar connections (1 for `main` / `focus`,
/// 2 for `sidecar-sim`'s primary+standby tests). Sizes the per-process
/// channel array; whether any of those channels are actually paired at
/// runtime is governed by `Server.sidecar_bus_wired` (see `wire_sidecar`).
pub const sidecar_count: u8 = @import("build_options").sidecar_count;

// =====================================================================
// Deployment axes.
//
// One comptime axis:
//
//   * populate_native_routes — is the project's route table used
//                              (1-RT path available)? Alias
//                              of `!build_options.skip_native_routes`.
//                              `focus` opts out (sidecar owns routing);
//                              `main` and `sidecar-sim` opt in.
//
// One runtime axis:
//
//   * `Server.sidecar_bus_wired` — has `wire_sidecar` been called?
//     `main` may run with or without a sidecar paired; `wire_sidecar` is
//     gated in `main.zig` on the user-passed `--sidecar` CLI arg.
//     `focus` and `sidecar-sim` always pair a sidecar.
//
// The SHM transport plumbing (`shm_bus`, `worker_dispatch`, `sidecar_bus`)
// is compiled into every binary unconditionally — the manifest declares
// sidecar-runtime ops (workers) in every binary today, so there's no
// build to dead-strip them from. A future binary with no sidecar
// handlers AND no workers can re-introduce a comptime gate here.
// =====================================================================

/// Is the native route table populated (1-RT fast path available)?
/// Alias of `!build_options.skip_native_routes`; future evolution
/// could derive from `routes.len > 0`.
pub const populate_native_routes: bool =
    !@import("build_options").skip_native_routes;

/// Test-only instrumentation for the `sidecar-sim` binary.
///
/// `sidecar-sim` is a deliberate hybrid: it imports the native
/// `src/handlers/` set AND wires SHM machinery, so that simulation
/// tests can exercise the SHM transport path while reusing the real
/// handler implementations. Per-op dispatch routing (fork on
/// `is_sidecar_operation(op)`) would always pick the native branch
/// for that binary and never touch SHM, defeating the test.
///
/// When this flag is true, the framework's dispatch entry
/// (`server.try_dispatch`) short-circuits to `dispatch_sidecar`
/// for every request, regardless of which handler is registered for
/// the op. Only `sidecar-sim` sets this — `main` and `focus` leave
/// it at false.
pub const sim_force_sidecar_dispatch: bool =
    @import("build_options").sim_force_sidecar_dispatch;

comptime {
    // Keep `has_sidecar_handlers` reachable so a future binary with no
    // sidecar handlers AND no workers can reintroduce a comptime gate
    // and dead-strip the SHM machinery.
    _ = handler_dispatch.has_sidecar_handlers;
}
/// Resolve the Handlers type. Always returns the native
/// `HandlersType(StorageParam)`. Sidecar deployments (focus,
/// sidecar-sim with `sim_force_sidecar_dispatch`) compile the native
/// handlers but never invoke them — `try_dispatch`'s per-op fork
/// routes sidecar requests through the SHM transport directly.
pub fn HandlersForType(comptime StorageParam: type, comptime IOParam: type) type {
    _ = IOParam;
    const H = HandlersType(StorageParam);
    validateHandlersInterface(H);
    return H;
}

/// Comptime assertion that a Handlers type exposes the required interface.
/// Both native and sidecar handlers must have identical public declarations.
/// If the compiler can check it, make the compiler check it.
fn validateHandlersInterface(comptime H: type) void {
    // Type constants.
    _ = H.Cache;
    _ = H.FwCtx;

    // Instance methods — verify they exist and are functions.
    // The compiler checks parameter/return types at call sites.
    comptime {
        assert(@hasDecl(H, "is_handler_pending"));
        assert(@hasDecl(H, "handler_route"));
        assert(@hasDecl(H, "handler_prefetch"));
        assert(@hasDecl(H, "handler_execute"));
        assert(@hasDecl(H, "handler_render"));
        assert(@hasDecl(H, "query_dispatch_fn"));
        assert(@hasDecl(H, "invariants"));
        assert(@hasDecl(H, "reset_handler_state"));
    }
}

// --- Composition root ---
//
// The App binds all type parameters once. Every other file imports App
// and uses these concrete types. Nobody else imports storage.zig or
// picks a storage backend. The App made that choice.
//
// This is the composition root pattern — one place binds types,
// everyone else consumes. Same as TigerBeetle's vsr.zig.
/// A project's schema, if it gives one, is applied when a fresh
/// database is opened; otherwise it is applied from outside
/// (`tiger-web schema apply`).
pub const Storage = SqliteStorageType(
    if (@hasDecl(project, "schema")) project.schema else null,
);

/// Pre-computed SM type for native-only consumers (tests, fuzz,
/// benchmarks). SM is handler-agnostic — pure framework services.
pub const SM = state_machine.StateMachineType(Storage);

pub const Wal = @import("framework/wal.zig").WalType(Operation);

/// Translate an HTTP request into a typed Message. Returns null if the
/// request doesn't map to a valid operation.
///
/// For native handlers only (used by tests that don't have a server).
/// The server calls sm.handlers.handler_route() directly.
pub fn translate(method: http.Method, raw_path: []const u8, body: []const u8) ?Message {
    var h: HandlersType(Storage) = .{};
    return h.handler_route(method, raw_path, body);
}

// =====================================================================
// Handler dispatch — called by the SM through the Handlers interface.
//
// The switch IS the dispatch table (TigerBeetle pattern). No handler
// maps, no function pointers, no comptime-generated tables. Each arm
// resolves the concrete handler module and its Prefetch type. The
// compiler verifies exhaustiveness — adding a new operation without
// a handler arm is a compile error.
//
// Split into two phases matching the SM's prefetch/commit lifecycle:
// - dispatch_prefetch: calls handler.prefetch() via ReadOnlyStorage,
//   returns ?PrefetchCache (null = busy).
// - dispatch_execute: unpacks PrefetchCache, constructs HandlerContextType,
//   calls handler.handle(), applies writes via callback.
//
// The SM owns the cross-cutting concerns (auth, tracer).

// Render scratch buffer — module-level, single-threaded. Used by the
// SSE path because SSE wraps the body in framing, so render's output
// must be encoded into a separate buffer before being copied through
// `sse.encode_render_result` into send_buf. The full-page path renders
// directly into a slice of send_buf via `render_buf_for_response` —
// no scratch needed, no copy in encode_response.
pub var render_scratch_buf: [http.send_buf_max]u8 = undefined;

/// Returns the buffer slice that handler `render` should write into.
/// For full-page responses: a slice of `send_buf` starting at the
/// header reserve. The headers are backfilled into `send_buf[0..header_reserve]`
/// after rendering, so writing the body to `send_buf[header_reserve..]`
/// puts it at its final wire position with no copy. Mirrors TB's
/// `state_machine.zig:3045` shape: handler writes through a slice of
/// the outgoing buffer; encode_response just sets the header offsets.
///
/// For SSE: a separate scratch buffer, because the SSE framing wraps
/// the rendered body and needs to read it after rendering. The wrapping
/// step copies through `sse.encode_render_result` into send_buf.
pub fn render_buf_for_response(send_buf: []u8, is_datastar_request: bool) []u8 {
    if (is_datastar_request) return &render_scratch_buf;
    return send_buf[http_response.header_reserve..];
}

const http_response = @import("framework/http_response.zig");
const sse = @import("framework/sse.zig");

// Render budget invariants — `encode_response` computes
// `body_budget = send_buf.len - header_reserve` (full-page) or
// `send_buf.len - sse.headers_max` (SSE) and panics if `html.len`
// exceeds it. The arithmetic is only well-defined when each
// subtrahend fits in the buffer; check that statically so a budget
// regression fails to build rather than underflowing at runtime.
//
// Followed TB's `message_buffer.zig:137` shape — comptime asserts
// guard a specific unsafe operation, not generic constant sanity.
comptime {
    assert(http.send_buf_max > http_response.header_reserve);
    assert(http.send_buf_max > sse.headers_max);
}

// commit_and_encode removed — inlined into server.commit_dispatch.
// The pipeline stages (handle, render, encode) are now driven by the
// server's stage-based state machine, not a single function call.

pub const CommitResult = struct {
    status: Status,
    response: http_response.Response,
};

/// Encode the HTTP response — shared by native and sidecar pipelines.
/// Formats cookie header, wraps HTML in SSE framing or full-page headers.
pub fn encode_response(
    status: Status,
    html: []const u8,
    send_buf: []u8,
    is_datastar_request: bool,
    session_action: SessionAction,
    user_id: u128,
    is_authenticated: bool,
    is_new_visitor: bool,
    secret_key: *const [auth.key_length]u8,
) CommitResult {
    const cookie_hdr = http_response.format_cookie_header(
        session_action,
        user_id,
        is_authenticated,
        is_new_visitor,
        secret_key,
    );
    const set_cookie: ?[]const u8 = if (cookie_hdr.len > 0) cookie_hdr.slice() else null;

    if (is_datastar_request) {
        const body_budget = send_buf.len - sse.headers_max;
        if (html.len > body_budget) {
            @panic("render output exceeded send buffer (" ++
                std.fmt.comptimePrint("{}KB", .{http.send_buf_max / 1024}) ++
                ") — reduce items per page or shrink templates");
        }
        var pos: usize = 0;
        pos += sse.encode_headers(send_buf[pos..], set_cookie);
        if (html.len > 0) {
            pos += sse.encode_render_result(send_buf[pos..], html);
        }
        return .{
            .status = status,
            .response = .{ .offset = 0, .len = @intCast(pos), .keep_alive = false },
        };
    } else {
        const body_budget = send_buf.len - http_response.header_reserve;
        if (html.len > body_budget) {
            @panic("render output exceeded send buffer (" ++
                std.fmt.comptimePrint("{}KB", .{http.send_buf_max / 1024}) ++
                ") — reduce items per page or shrink templates");
        }
        // If `html` was already rendered directly into `send_buf` at
        // the header reserve offset (full-page native path via
        // `render_buf_for_response`), skip the copy. The pointer
        // comparison is exact: render writes `html.ptr =
        // &send_buf[http_response.header_reserve]` and returns the
        // slice. encode_response only copies for SHM/sidecar paths
        // where `html` lives in `entry.html` (a separate SHM buffer).
        const dest = send_buf[http_response.header_reserve..];
        const html_in_send_buf = html.len > 0 and html.ptr == dest.ptr;
        if (html.len > 0 and !html_in_send_buf) {
            stdx.copy_disjoint(
                .exact,
                u8,
                dest[0..html.len],
                html,
            );
        }
        return .{
            .status = status,
            .response = http_response.backfill_headers(send_buf, html.len, set_cookie),
        };
    }
}

// Sidecar pipeline removed — sidecar now goes through the same
// HandlersType dispatch as native. See handler_prefetch, handler_execute,
// handler_render sidecar branches. One pipeline driven by
// server.commit_dispatch (stage-based state machine).

// =====================================================================
// Tests
// =====================================================================

// extract_cache tests removed — the sidecar cache protocol needs redesign
// extract_cache tests removed — sidecar has its own pipeline, no shared cache.

test "duplicate insert returns false" {
    var storage = try Storage.init(":memory:");
    defer storage.deinit();

    // First insert succeeds.
    try std.testing.expect(storage.execute(
        "INSERT INTO products (id, name, description, price_cents, inventory, version, active) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);",
        .{ @as(u128, 0x1234), "test", "", @as(u32, 100), @as(u32, 10), @as(u32, 1), true },
    ));
    // Duplicate insert fails (UNIQUE constraint).
    try std.testing.expect(!storage.execute(
        "INSERT INTO products (id, name, description, price_cents, inventory, version, active) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);",
        .{ @as(u128, 0x1234), "test", "", @as(u32, 100), @as(u32, 10), @as(u32, 1), true },
    ));
}

test "project file: a TypeScript project's file compiles against the framework's types" {
    // Before the project file, nothing compiled what the scanner wrote
    // for a TypeScript project, and what it wrote did not compile.
    // This is the TypeScript example's file (numbered by this app's
    // registry, for the sidecar simulation).
    const ts = @import("generated/sim_sidecar_project.generated.zig");

    const TsRoute = project_shapes.RouteType(ts.Operation);
    const ts_routes = comptime ts.routes(TsRoute);
    comptime project_shapes.routes_check(ts_routes);
    try std.testing.expect(ts_routes.len > 0);

    // One query table entry per operation value.
    const specs = comptime ts.prefetch_specs(project_shapes.PrefetchSpec);
    var value_max: usize = 0;
    inline for (@typeInfo(ts.Operation).@"enum".fields) |field| {
        value_max = @max(value_max, field.value);
    }
    try std.testing.expectEqual(value_max + 1, specs.len);
    try std.testing.expect(specs[@intFromEnum(ts.Operation.root)] == null);
    try std.testing.expect(specs[@intFromEnum(ts.Operation.get_product)] != null);

    // No native handlers: every operation is the sidecar's, and the
    // prefetch cache has nothing in it.
    const TsMessage = struct { operation: ts.Operation };
    const Dispatch = HandlerDispatchType(
        ts.Operation,
        TsMessage,
        ts.Status,
        state_machine.HandleResult,
        ts.handler_imports,
    );
    try std.testing.expect(Dispatch.has_sidecar_handlers);
    inline for (@typeInfo(ts.Operation).@"enum".fields) |field| {
        const operation: ts.Operation = @enumFromInt(field.value);
        try std.testing.expect(comptime Dispatch.is_sidecar_operation(operation));
        try std.testing.expect(Dispatch.HandlerModuleType(operation) == void);
        // Its workers are known, and have no route.
        if (operation.is_worker()) {
            for (ts_routes) |route| try std.testing.expect(route.operation != operation);
        }
    }
    try std.testing.expect(ts.Operation.charge_payment.is_worker());
    try std.testing.expect(!ts.Operation.get_product.is_worker());
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(std.meta.FieldType(
        Dispatch.PrefetchCache,
        .get_product,
    )));
}

test "project file: the reference app's handlers are all native" {
    try std.testing.expect(routes.len > 0);
    for (routes) |route| try std.testing.expect(!route.operation.is_worker());
    try std.testing.expect(!handler_dispatch.is_sidecar_operation(.get_product));
    // Its worker operations have handlers only in the TypeScript
    // example, so here they are the sidecar's.
    try std.testing.expect(handler_dispatch.is_sidecar_operation(.charge_payment));
    // A native handler prefetches for itself: the server runs no
    // queries on its behalf.
    const specs = comptime project.prefetch_specs(project_shapes.PrefetchSpec);
    try std.testing.expect(specs[@intFromEnum(Operation.get_product)] == null);
}

test "cross-language enum vector — write operation/status mappings" {
    // Write operation and status enum mappings as JSON. The TS test reads
    // this file and verifies its OperationValues/StatusValues match.
    var buf: [4096]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const w = fbs.writer();

    w.writeAll("{\"operations\":{") catch unreachable;
    {
        var first = true;
        inline for (@typeInfo(Operation).@"enum".fields) |f| {
            if (!first) w.writeAll(",") catch unreachable;
            first = false;
            w.print("\"{s}\":{d}", .{ f.name, f.value }) catch unreachable;
        }
    }
    w.writeAll("},\"statuses\":{") catch unreachable;
    {
        var first = true;
        inline for (@typeInfo(Status).@"enum".fields) |f| {
            if (!first) w.writeAll(",") catch unreachable;
            first = false;
            w.print("\"{s}\":{d}", .{ f.name, f.value }) catch unreachable;
        }
    }
    w.writeAll("},\"constants\":{") catch unreachable;
    w.print("\"frame_max\":{d},\"writes_max\":{d},\"queries_max\":{d}," ++
        "\"columns_max\":{d},\"cell_value_max\":{d}," ++
        "\"column_name_max\":{d},\"sql_max\":{d}", .{
        protocol.frame_max,
        protocol.writes_max,
        protocol.queries_max,
        protocol.columns_max,
        protocol.cell_value_max,
        protocol.column_name_max,
        protocol.sql_max,
    }) catch unreachable;
    w.writeAll("}}") catch unreachable;

    const file = std.fs.cwd().createFile("packages/vectors/enums.json", .{}) catch unreachable;
    defer file.close();

    file.writeAll(fbs.getWritten()) catch unreachable;
}

test "cross-language registry checksum vector — write the compiled-in registry" {
    // The entries are the compiled-in Operation enum and the checksum is
    // the value the server expects in READY. The TS tests recompute it
    // from these entries with the sidecar's own function.
    const fields = @typeInfo(Operation).@"enum".fields;
    var entries: [fields.len]protocol.RegistryEntry = undefined;
    inline for (fields, 0..) |field, index| {
        entries[index] = .{ .name = field.name, .value = field.value };
    }
    std.mem.sort(protocol.RegistryEntry, &entries, {}, struct {
        fn less(_: void, a: protocol.RegistryEntry, b: protocol.RegistryEntry) bool {
            return a.value < b.value;
        }
    }.less);

    const checksum = comptime protocol.registry_checksum(Operation);
    try std.testing.expectEqual(checksum, protocol.registry_checksum_entries(&entries));

    var buf: [8192]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const w = fbs.writer();
    w.writeAll("{\n") catch unreachable;
    w.writeAll(
        "  \"canonical_form\": \"CRC32 over [value: u8][name_len: u8][name] " ++
            "per operation, ascending value\",\n",
    ) catch unreachable;
    w.writeAll("  \"entries\": [\n") catch unreachable;
    for (entries, 0..) |entry, index| {
        const separator = if (index + 1 < entries.len) "," else "";
        w.print(
            "    {{\"name\": \"{s}\", \"value\": {d}}}{s}\n",
            .{ entry.name, entry.value, separator },
        ) catch unreachable;
    }
    w.writeAll("  ],\n") catch unreachable;
    w.print("  \"checksum\": {d},\n", .{checksum}) catch unreachable;
    w.print("  \"checksum_hex\": \"0x{x:0>8}\"\n", .{checksum}) catch unreachable;
    w.writeAll("}\n") catch unreachable;

    const path = "packages/vectors/registry_checksum.json";
    const file = std.fs.cwd().createFile(path, .{}) catch unreachable;
    defer file.close();

    file.writeAll(fbs.getWritten()) catch unreachable;
}
