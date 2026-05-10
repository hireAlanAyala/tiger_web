//! App — the domain binding consumed by the framework.
//!
//! Provides types, functions, and constants that the framework's ServerType
//! calls at comptime. The framework never switches on Operation — it reads
//! response fields and calls these functions.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const message = @import("message.zig");
const protocol = @import("protocol.zig");
const state_machine = @import("state_machine.zig");
const http = @import("framework/http.zig");
const auth = @import("framework/auth.zig");
const constants = @import("framework/constants.zig");
const marks = @import("framework/marks.zig");
const PRNG = @import("stdx").PRNG;

const log = marks.wrap_log(std.log.scoped(.app));

// All 24 handler modules — used for PrefetchCache type construction
// Routing uses the generated route table
// (generated/routes.generated.zig); no top-level handler tuple here.

pub const Message = message.Message;
pub const MessageResponse = message.MessageResponse;
pub const Operation = message.Operation;
pub const Status = message.Status;
/// Generated handler dispatch — PrefetchCache, dispatch functions,
/// is_sidecar_operation. Scanner-generated from handler annotations.
/// Fields emitted in Operation enum declaration order (Zig union requirement).
const gen_handlers = @import("generated/handlers.generated.zig");
pub const PrefetchCache = gen_handlers.PrefetchCache;

/// Handlers interface — passed to StateMachineType so the SM can call
/// handler dispatch without importing App. The SM is parameterized on
/// this type. It calls prefetch/execute through it. App defines the
/// implementation. Clean one-way dependency: App → SM, never SM → App.
///
/// The runtime `if (sidecar)` checks in handler_prefetch/execute/render
/// are intentional. The sidecar decision is a framework orchestration
/// concern (CALL/RESULT protocol, async epoll, state management), not
/// a dispatch concern. The generated dispatch (handlers.generated.zig)
/// is pure: handler module → function call. Moving the sidecar logic
/// into generated code would couple the scanner to the protocol layer.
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
/// Instance methods take `self` for interface consistency with
/// SidecarHandlersType (which has fields). Native self is unused.
pub fn HandlersType(comptime StorageParam: type) type {
    return struct {
        // No fields — zero-size struct. Native handlers are stateless.
        // Adding this type as a field on the SM costs zero bytes.

        pub const Cache = PrefetchCache;
        pub const FwCtx = @import("framework/handler.zig")
            .FrameworkCtxType(message.PrefetchIdentity);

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
            return gen_handlers.dispatch_prefetch(ro, msg);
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
            return gen_handlers.dispatch_execute(cache, msg, fw, db);
        }

        pub fn handler_route(
            _: *@This(),
            method: http.Method,
            raw_path: []const u8,
            body: []const u8,
        ) ?Message {
            const parse = @import("framework/parse.zig");
            const gen = @import("generated/routes.generated.zig");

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
            inline for (gen.routes) |route| {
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

                        if (route.handler.route(params, body)) |msg| {
                            if (!constants.verify) return msg;
                            assert(result == null);
                            result = msg;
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
            status: message.Status,
            fw: FwCtx,
            render_buf: []u8,
            storage: anytype,
        ) ?[]const u8 {
            return gen_handlers.dispatch_render(cache, operation, status, fw, render_buf, storage);
        }

        /// Native handlers have no state — invariants is a no-op.
        pub fn invariants(_: *const @This()) void {}

        /// Native handlers have no state — reset is a no-op.
        pub fn reset_handler_state(_: *@This()) void {}
    };
}

// =====================================================================
// Comptime handler selection — two paths, one interface.
//
// `wire_shm_machinery` selects between native (in-process Zig
// handlers) and sidecar (external runtime via CALL/RESULT protocol
// over SHM transport). Both implement the same Handlers interface.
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

/// Build option: true = sidecar handlers, false = native handlers.
/// Set via `zig build -Dsidecar=true`. Reads from root module's
/// build_options if available, otherwise defaults to false (native).
/// Tests and fuzz binaries don't have build_options — always native.
/// Build option: true = sidecar handlers, false = native handlers.
/// Set via `zig build -Dsidecar=true`. Every compilation unit has
/// build_options wired via addOptions in build.zig — no @import("root")
/// hack needed. This is the right primitive: each binary declares its
/// sidecar mode explicitly.
pub const sidecar_count: u8 = @import("build_options").sidecar_count;

// =====================================================================
// Three-axes vocabulary for substep 2.4 (runtime-topology.md).
//
// `App.wire_shm_machinery` (today an alias of the `-Dsidecar=true|false`
// build flag) gates ~50 callsites in `src/framework/server.zig`. Those
// callsites fall into THREE orthogonal axes that today's single flag
// conflates:
//
//   1. wire_shm_machinery   — does this binary embed `shm_bus` /
//                              `worker_dispatch` and run `wire_sidecar`?
//                              Controls the SHM transport plumbing.
//   2. populate_native_routes — is `routes.generated.zig.routes` non-empty
//                                (1-RT path available)? Controls whether
//                                native_route returns matches.
//   3. has_sidecar_handlers — does the manifest declare any non-root op
//                              that routes to a sidecar runtime? Lives in
//                              `generated/handlers.generated.zig` (landed
//                              in commit f6a6b33). Controls per-op
//                              dispatch decisions.
//
// Today's three deployments map onto the axes as:
//   * `main`        — wire_shm=false, native_routes=true,  has_sc=true
//   * `sidecar-sim` — wire_shm=true,  native_routes=true,  has_sc=true
//   * `focus`       — wire_shm=true,  native_routes=false, has_sc=true
//
// `wire_shm_machinery` and `populate_native_routes` are ALIASES of
// today's build flags. They DO NOT yet derive from manifest. The point
// is to make each callsite EXPLICIT about which axis it gates on, so a
// future flag-drop can replace the source per-axis without touching
// every callsite. See the migration table in docs/plans/runtime-topology.md
// substep 2.4 for the per-callsite buckets.
//
// All `App.sidecar_enabled` callsites in `framework/server.zig` and
// `main.zig` migrated to `App.wire_shm_machinery` because the SHM-
// transport-plumbing axis is what they actually gate on today. The
// per-op transport-selection axis (future `has_sidecar_handlers`) is
// only relevant after substep 2.4's later step adds per-op dispatch
// routing.
//
// Per `feedback_default_toward_tb_shape`: divergence from "single flag"
// is justified by the three deployments concretely needing distinct
// axes — focus is the third deployment that already breaks the binary
// flag, so collapsing back is no longer feasible.
// =====================================================================

/// Axis 1: does this binary wire SHM machinery (shm_bus, worker_dispatch,
/// sidecar_bus) and run `wire_sidecar`? Today an alias of
/// `build_options.sidecar_enabled` (the `-Dsidecar` flag); in the
/// future, derives from `has_sidecar_handlers OR has_workers`.
pub const wire_shm_machinery: bool = @import("build_options").sidecar_enabled;

/// Axis 2: is the native route table populated (1-RT fast path
/// available)? Today an alias of `!build_options.skip_native_routes`;
/// in the future, derives from `routes.generated.zig.routes.len > 0`.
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
/// (`server.try_dispatch`) short-circuits to `try_dispatch_sidecar`
/// for every request, regardless of which handler is registered for
/// the op. Only `sidecar-sim` sets this — `main` and `focus` leave
/// it at false (they get the per-op fork below).
///
/// This flag is the minimum scope needed to keep sidecar-sim's SHM
/// coverage working while substep 2.4 introduces per-op dispatch.
/// It will be removed once sidecar-sim either grows its own
/// sidecar-only manifest (Step 5 option (b) in the substep 2.4
/// update log) or is split from the production dispatch path.
pub const sim_force_sidecar_dispatch: bool =
    @import("build_options").sim_force_sidecar_dispatch;

comptime {
    // Substep 2.4 work-in-progress (2026-05-09): two related but
    // distinct facts about the build.
    //
    //   `wire_shm_machinery` — deployment fact: this binary wires SHM
    //                          (shm_bus, worker_dispatch, wire_sidecar).
    //                          Today an alias of the `-Dsidecar=true`
    //                          build flag.
    //
    //   `has_sidecar_handlers` — manifest fact: at least one non-root
    //                            operation has no Zig handler import
    //                            (routes to a sidecar runtime per the
    //                            codegen).
    //
    // These are NOT equivalent today and NO assertion requires they
    // agree:
    //   * `main` builds: wire_shm_machinery=false BUT
    //     has_sidecar_handlers=true (workers like charge_payment have
    //     no Zig handler — they're non-functional in main).
    //   * `sidecar-sim` / `focus`: wire_shm_machinery=true AND
    //     has_sidecar_handlers=true.
    //
    // The substep 2.4 endgame (derive `wire_shm_machinery` from
    // manifest, drop the build flag) requires further per-op transport
    // selection — see docs/plans/runtime-topology.md Substep 2.4 for
    // the three-axes analysis.
    _ = @import("generated/handlers.generated.zig").has_sidecar_handlers;
}
/// Resolve the Handlers type based on wire_shm_machinery.
/// Native path: full handler dispatch (route/prefetch/execute/render).
/// Sidecar path: no-op stub — all dispatch goes through ShmDispatch.
pub fn HandlersForType(comptime StorageParam: type, comptime IOParam: type) type {
    _ = IOParam;
    if (wire_shm_machinery) return SidecarHandlersStub;
    const H = HandlersType(StorageParam);
    validateHandlersInterface(H);
    return H;
}

/// No-op handler stub for sidecar mode. All actual dispatch goes
/// through ShmDispatch over shared memory. This stub exists so the
/// server's handlers array compiles — commit_dispatch references
/// handler methods even though the SHM path never calls them.
const SidecarHandlersStub = struct {
    pub const Cache = void;
    pub const FwCtx = @import("framework/handler.zig").FrameworkCtxType(message.PrefetchIdentity);

    connection_index: u8 = 0,

    pub fn on_sidecar_close(_: *@This()) void {}
    pub fn reset_handler_state(_: *@This()) void {}
    pub fn invariants(_: *const @This()) void {}
    pub fn is_handler_pending(_: *const @This()) bool {
        return false;
    }

    // Dead dispatch methods — never called (SHM dispatch bypasses
    // commit_dispatch), but the compiler type-checks them.
    pub fn handler_route(_: *@This(), _: http.Method, _: []const u8, _: []const u8) ?Message {
        unreachable;
    }
    pub fn handler_prefetch(_: *@This(), _: anytype, _: *const Message) ?Cache {
        unreachable;
    }
    pub fn handler_execute(
        _: *@This(),
        _: Cache,
        _: Message,
        _: FwCtx,
        _: anytype,
    ) state_machine.HandleResult {
        unreachable;
    }
    pub fn handler_render(
        _: *@This(),
        _: Cache,
        _: Operation,
        _: message.Status,
        _: FwCtx,
        _: []u8,
        _: anytype,
    ) ?[]const u8 {
        unreachable;
    }
    pub fn query_dispatch_fn(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: u8,
        _: protocol.QueryMode,
        _: []u8,
    ) ?[]const u8 {
        unreachable;
    }
};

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
pub const Storage = @import("storage.zig").SqliteStorage;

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
    session_action: message.SessionAction,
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
