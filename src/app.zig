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
const project = @import("project");
const project_shapes = @import("framework/project.zig");
const framework_files = @import("framework/files.zig");
const fw_message = @import("framework/message.zig");
const SqliteStorageType = @import("framework/storage.zig").SqliteStorageType;
const HandlerDispatchType = @import("framework/handler_dispatch.zig").HandlerDispatchType;
const fw_worker = @import("framework/worker.zig");

pub const Operation = project.Operation;
pub const Status = project.Status;

/// The most bytes of an HTTP request's body the server reads. A longer
/// body's connection is closed unanswered (the parser refuses it; the
/// server does not answer what it did not read). The project's, if it
/// declares one (a TypeScript project's `body_max` in `.tigerweb`
/// declares both limits), else the framework's default, 4,096.
///
/// What raising it costs: every connection's receive buffer holds a
/// request's headers and a body of this size whole
/// (`http.recv_buf_size`), so each byte of it is a byte per connection:
/// 128 bytes over `constants.connections_max` (128). At the ceiling a
/// receive buffer is 73,727 bytes, 9.0 MiB over 128 connections, where
/// the default's is 12,288 (1.5 MiB).
pub const request_body_max: u32 = if (@hasDecl(project, "request_body_max"))
    project.request_body_max
else
    http.body_max;

/// The largest body a `Message` carries. A project with Zig handlers
/// gives the size of its largest body type. For a sidecar handler the
/// body is the request's own bytes on one trip and the JSON its `route`
/// returned on two: without a limit of its own it is the request body
/// limit. A two-trip route body over it is refused, and the request
/// fails (`parse_route_result` in `sidecar_answer.zig`); the
/// SDK refuses the same at the `route` that returned it.
///
/// What raising it costs: each pipeline slot holds a message
/// (`pipeline_slots_max` of them), a byte per byte; and a handle_render
/// CALL's room for rows loses a byte per byte
/// (`sidecar_dispatch.HandleRenderType`: 248,690 bytes at the default,
/// 187,251 at the ceiling).
pub const body_max: u32 = if (@hasDecl(project, "body_max")) project.body_max else request_body_max;

comptime {
    // The range of the request body limit (`http.body_max_floor` and
    // `http.body_max_ceiling`; the CLI refuses a `body_max` in
    // `.tigerweb` outside it, naming the range).
    // The ceiling: every body length on the wire is two bytes (a CALL's
    // body_len, a route result's), so a longer body could not be sent
    // to a sidecar.
    // The floor: a smaller limit saves at most 3 KiB a connection (the
    // receive buffer's 8 KiB of headers stay), under 400 KiB over 128
    // connections, and refuses ordinary forms; a limit that low is far
    // more likely a slip (40 for 4,000) than a wish.
    assert(request_body_max >= http.body_max_floor);
    assert(request_body_max <= http.body_max_ceiling);
    // A message body is never empty, and its length goes on the wire in
    // two bytes. A native project's is the size of its largest body
    // type, which may be below the floor (the shop's is 672).
    assert(body_max > 0);
    assert(body_max <= http.body_max_ceiling);
    // On one trip the server hands a sidecar handler's `route` the
    // request's body in the message (`try_dispatch_1rt_slot` in
    // `server.zig`): every body the parser accepts must fit it. A
    // project that routes a request to a sidecar handler has a message
    // body at least as long as a request's.
    for (routes) |route| {
        if (handler_dispatch.is_sidecar_operation(route.operation) and
            body_max < request_body_max)
        {
            @compileError(std.fmt.comptimePrint(
                "body_max ({d}) is less than request_body_max ({d}), and " ++
                    ".{s} is a sidecar handler's: its request's body is its message's",
                .{ body_max, request_body_max, @tagName(route.operation) },
            ));
        }
    }
}

pub const Message = fw_message.MessageType(Operation, body_max, project.handlers);
pub const SessionAction = fw_message.SessionAction;
pub const Identity = fw_message.Identity;
pub const PipelineResponse = fw_message.PipelineResponseType(Status);

/// Handler dispatch — PrefetchCache, dispatch functions,
/// is_sidecar_operation: the framework's, derived from the scanner's
/// table of the project's native handlers.
pub const handler_dispatch = HandlerDispatchType(
    Operation,
    Message,
    Status,
    state_machine.HandleResult,
    project.handlers,
);
pub const PrefetchCache = handler_dispatch.PrefetchCache;

/// What a native handle dispatches workers through:
/// `worker.<name>(id, body)`, one name per worker operation.
pub const worker: fw_worker.WorkerType(Operation) = .{};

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

/// The digest of the build this server is compiled from (the scanner's,
/// `build_digest` in the project file): what a sidecar's READY must state.
pub const build_digest: u128 = project.build_digest;

/// The queries the server runs itself before a sidecar handler, by
/// operation value (see `framework/project.zig`).
pub const prefetch_specs = project.prefetch_specs(project_shapes.PrefetchSpec);

comptime {
    project_shapes.prefetch_specs_check(prefetch_specs);
}

/// Each worker's timeout in milliseconds, by operation value: its
/// `// timeout` directive's (see `framework/project.zig`).
pub const worker_timeouts_ms = project.worker_timeouts_ms;

comptime {
    project_shapes.worker_timeouts_check(Operation, &worker_timeouts_ms);
}

/// A worker's timeout in ticks, as its run is counted
/// (`WorkerDispatch.expire_past_deadline`).
pub fn worker_timeout_ticks(operation: Operation) u32 {
    assert(operation.is_worker());
    const timeout_ms = worker_timeouts_ms[@intFromEnum(operation)].?;
    // Whole ticks, in range: `worker_timeouts_check`.
    return timeout_ms / constants.tick_ms;
}

/// Each worker's failure operation, by operation value: its `// failed`
/// directive's, what the framework submits when a run of it fails; null
/// for what is not a worker (see `framework/project.zig`).
pub const worker_failures = project.worker_failures;

/// The operations each worker's body names, by operation value, in
/// value order: what a run of it may submit; empty for what is not a
/// worker (see `framework/project.zig`).
pub const worker_operations = project.worker_operations;

comptime {
    project_shapes.worker_failures_check(
        Operation,
        &worker_failures,
        &cron_intervals_ms,
        &live_operations,
    );
    project_shapes.worker_operations_check(
        Operation,
        &worker_operations,
        &cron_intervals_ms,
        &live_operations,
    );
    // One entry per operation value in each table (the checks above and
    // `worker_timeouts_check`), so the tables are as long as one another.
    assert(worker_failures.len == worker_operations.len);
    assert(worker_failures.len == worker_timeouts_ms.len);
}

/// Whether each operation, by value, is a worker's failure operation.
const failure_operations: [worker_failures.len]bool = failures: {
    @setEvalBranchQuota(1_000 + worker_failures.len * 10);
    var failures = [_]bool{false} ** worker_failures.len;
    for (worker_failures) |failure_maybe| {
        if (failure_maybe) |failure| failures[@intFromEnum(failure)] = true;
    }
    break :failures failures;
};

comptime {
    @setEvalBranchQuota(1_000 + worker_operations.len * 10);
    // An operation a worker names is not a worker's failure operation:
    // to fail, a worker throws, and the framework submits that one. So
    // the operation a run named and the one its failure runs are never
    // the same, and the log's entries for each say which it was.
    for (worker_operations) |named| {
        for (named) |target| {
            if (failure_operations[@intFromEnum(target)]) {
                @compileError("operation " ++ @tagName(target) ++ " is named by a worker " ++
                    "and is a worker's failure operation: to fail, a worker throws");
            }
        }
    }
}

/// Whether the project has a worker: a server with none starts no
/// worker process, and holds its bodies to no worker's sizes.
pub const has_workers: bool = has: {
    @setEvalBranchQuota(1_000 + worker_timeouts_ms.len * 10);
    for (worker_timeouts_ms) |timeout_ms| {
        if (timeout_ms != null) break :has true;
    }
    break :has false;
};

comptime {
    @setEvalBranchQuota(1_000 + worker_timeouts_ms.len * 10);
    // Pair assertion: the two tables that say which operations are
    // workers agree (`worker_timeouts_check`, `worker_failures_check`).
    for (worker_timeouts_ms, worker_failures) |timeout_ms, failure| {
        assert((timeout_ms == null) == (failure == null));
    }
    // A submitted operation is given its data as its message's body: a
    // worker's, up to `worker_result_max`, or the failure operation's,
    // `{ "worker", "ended", "data" }` around the data the worker was
    // dispatched with, up to `worker_failure_body_max`. A project with
    // a worker holds both. The scanner refuses the same sooner, in
    // `.tigerweb`'s terms (`body_max_check`); this holds a project file
    // to it whoever wrote it.
    if (has_workers and body_max < protocol.worker_failure_body_max) {
        @compileError(std.fmt.comptimePrint(
            "body_max ({d}) is less than {d}, the most a worker's failure operation is " ++
                "given (the data it was dispatched with, its name and how it ended): set " ++
                "`body_max = 8192` in .tigerweb",
            .{ body_max, protocol.worker_failure_body_max },
        ));
    }
    if (has_workers and body_max < protocol.worker_result_max) {
        @compileError(std.fmt.comptimePrint(
            "body_max ({d}) is less than {d}, the most data a worker passes to the " ++
                "operation it names: set `body_max = 8192` in .tigerweb",
            .{ body_max, protocol.worker_result_max },
        ));
    }
}

/// The operation the framework submits when a run of `worker_operation`
/// fails.
pub fn worker_failure(worker_operation: Operation) Operation {
    assert(worker_operation.is_worker());
    const failure = worker_failures[@intFromEnum(worker_operation)].?;
    // A worker's failure operation is submitted (`worker_failures_check`).
    assert(!failure.is_worker());
    assert(is_submitted(failure));
    return failure;
}

/// Whether `worker_operation`'s body names `target`, `operation.<target>(`:
/// what a run of it may submit. A target that is no operation, a worker or
/// a failure operation is named by none, so this is false for it.
pub fn worker_names(worker_operation: Operation, target: Operation) bool {
    assert(worker_operation.is_worker());
    const named = worker_operations[@intFromEnum(worker_operation)];
    assert(named.len < worker_operations.len);
    for (named) |candidate| {
        if (candidate == target) return true;
    }
    return false;
}

/// Whether the framework may submit `operation` for a run: a worker
/// names it, or it is a worker's failure operation.
pub fn is_submitted(operation: Operation) bool {
    return submitted_operations[@intFromEnum(operation)];
}

const submitted_operations: [worker_failures.len]bool = submitted: {
    @setEvalBranchQuota(1_000 + worker_operations.len * 10);
    var submitted = failure_operations;
    for (worker_operations) |named| {
        for (named) |target| submitted[@intFromEnum(target)] = true;
    }
    break :submitted submitted;
};

comptime {
    @setEvalBranchQuota(1_000 + submitted_operations.len * 10);
    // Every operation has an entry in each table (`worker_failures_check`,
    // `worker_operations_check`), so `is_submitted` reads every operation;
    // each it says yes of is one the framework can submit.
    for (submitted_operations, 0..) |submitted, value| {
        if (!submitted) continue;
        const operation: Operation = @enumFromInt(value);
        assert(!operation.is_worker());
        assert(operation.is_mutation());
    }
}

/// Each cron's interval in milliseconds, by operation value: its
/// `// every` directive's; null for what is not a cron (see
/// `framework/project.zig`). The one record of which operations are
/// crons: the server's schedule is built from it, and the order of the
/// crons in it is the order ties are broken in (`cron.zig`).
pub const cron_intervals_ms = project.cron_intervals_ms;

comptime {
    project_shapes.cron_intervals_check(Operation, &cron_intervals_ms, prefetch_specs, routes);
}

/// The project's crons, in operation value order: the schedule's index
/// of a cron is its place here.
pub const crons: []const Operation = crons: {
    var list: []const Operation = &.{};
    for (cron_intervals_ms, 0..) |interval_maybe, value| {
        if (interval_maybe != null) list = list ++ .{@as(Operation, @enumFromInt(value))};
    }
    break :crons list;
};

/// The crons' intervals in ticks, as the schedule counts them, in the
/// order of `crons`.
pub const cron_intervals_ticks: [crons.len]u32 = ticks: {
    var ticks: [crons.len]u32 = undefined;
    for (crons, 0..) |operation, index| {
        // Whole ticks, in range: `cron_intervals_check`.
        ticks[index] = cron_intervals_ms[@intFromEnum(operation)].? / constants.tick_ms;
    }
    break :ticks ticks;
};

/// Whether an operation is a cron (the sidecar answer is checked
/// against the operation its CALL named, and the slot's kind says which
/// a run is; this is for the places that hold only the operation).
pub fn is_cron(operation: Operation) bool {
    return cron_intervals_ms[@intFromEnum(operation)] != null;
}

/// Whether each operation is live, by operation value: its route has
/// `// live` (see `framework/project.zig`).
pub const live_operations = project.live_operations;

comptime {
    project_shapes.live_operations_check(Operation, &live_operations, &cron_intervals_ms, routes);
}

/// The names each operation's prefetch returns its queries under, by
/// operation value, in order: what the handlers call a CALL's row sets
/// (see `framework/project.zig`). Read by the CALL text
/// (`call_text.zig`), never by the server's pipeline.
pub const prefetch_keys = project.prefetch_keys;

comptime {
    project_shapes.prefetch_keys_check(Operation, &prefetch_keys, prefetch_specs);
}

/// Whether a request routed to `operation` may open a stream.
pub fn is_live(operation: Operation) bool {
    return live_operations[@intFromEnum(operation)];
}

/// The browser engine of the project's pages (`docs/plans/client-travel.md`,
/// `framework/server_answers.zig`). `engine_build`: the digest of the
/// engine's file the project was built with, the build every answer of
/// the engine is stamped with and every call states (`Kissly-Build`);
/// the engine's file is served at `/kissly-<build>.js`. `engine_pages`:
/// by operation value, whether a navigation's answer is the engine's
/// document. Zero and none when the project declares neither: every
/// request is answered as before the engine.
///
/// The seam the build fills: `tiger-web build` is to write both into the
/// project file, from the engine's file it generates and the pages it
/// rewrote (step 2 of the plan). Until it does, the project of the
/// sidecar simulation declares them (`src/sim_sidecar_project.zig`).
pub const engine_build: u128 = if (@hasDecl(project, "engine_build")) project.engine_build else 0;
pub const engine_pages: [live_operations.len]bool = if (@hasDecl(project, "engine_pages"))
    project.engine_pages
else
    .{false} ** live_operations.len;

comptime {
    project_shapes.engine_pages_check(Operation, engine_build, &engine_pages, routes);
    // A page of the engine is a sidecar's operation: its answer is a
    // render's list, which a Zig handler's render does not make (Open 4
    // of the plan). A Zig handler still answers the engine's call, its
    // page the list's one html item (`Answers.native_write`).
    for (engine_pages, 0..) |page, value| {
        if (!page) continue;
        const operation: Operation = @enumFromInt(value);
        if (!handler_dispatch.is_sidecar_operation(operation)) {
            @compileError("operation " ++ @tagName(operation) ++ " is a page of the engine " ++
                "and has a Zig handler: only a sidecar's operation renders a list");
        }
    }
}

/// The files the server serves from its own binary
/// (`framework/files.zig`): the engine's one file and the files of the
/// project's `assets/` directory, each at an address that holds its
/// digest, sorted by address. The build writes the table into the
/// project file with the files beside it; none when the project
/// declares none. Checked where the server binds it
/// (`framework/server_files.zig`).
pub const files: []const framework_files.File = if (@hasDecl(project, "files"))
    project.files(framework_files.File)
else
    &.{};

/// Whether a navigation routed to `operation` is answered with the
/// engine's document.
pub fn engine_page(operation: Operation) bool {
    return engine_pages[@intFromEnum(operation)];
}

// Ours, for now: a live operation runs in the sidecar. A stream's first
// render is answered where a sidecar's page is (`server.zig`,
// `stream_first_render_end`), and its re-renders are dispatched as a
// sidecar's request; a Zig handler's page is rendered elsewhere, and no
// project has one that is live (`docs/plans/todo.md`, "Live updates").
comptime {
    for (live_operations, 0..) |live, value| {
        if (!live) continue;
        const operation: Operation = @enumFromInt(value);
        if (!handler_dispatch.is_sidecar_operation(operation)) {
            @compileError("operation " ++ @tagName(operation) ++ " is live and has a Zig " ++
                "handler: only a sidecar's operation can be live");
        }
    }
}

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
            .FrameworkCtxType(Identity);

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
            dispatches: *fw_worker.DispatchScope,
        ) state_machine.HandleResult {
            return handler_dispatch.dispatch_execute(cache, msg, fw, db, dispatches);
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
                        // dispatch table: its `route` is the function
                        // under the operation's `[route]`. A sidecar
                        // operation's route function runs in the
                        // sidecar, not here.
                        const Handler = handler_dispatch.HandlerType(route.operation);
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

/// Build option: number of sidecar connections (1 for `main` and a user's build,
/// 2 for `sidecar-sim`'s primary+standby tests). Sizes the per-process
/// channel array; whether any of those channels are actually paired at
/// runtime is governed by `Server.sidecar_bus_wired` (see `wire_sidecar`).
pub const sidecar_count: u8 = @import("build_options").sidecar_count;

// =====================================================================
// Deployment.
//
// One runtime axis: `Server.sidecar_bus_wired` — has `wire_sidecar`
// been called? A server may run with or without a sidecar paired;
// `wire_sidecar` is gated in `main.zig` on the user-passed `--sidecar`
// CLI arg. `sidecar-sim` always pairs one.
//
// The SHM transport plumbing (`shm_bus`, `worker_dispatch`, `sidecar_bus`)
// is compiled into every binary unconditionally — the manifest declares
// sidecar-runtime ops (workers) in every binary today, so there's no
// build to dead-strip them from. A future binary with no sidecar
// handlers AND no workers can re-introduce a comptime gate here.
//
// There is no build without the project's route table: every server is
// built for one project and has that project's routes
// (docs/internal/decision-project-compile.md).
// =====================================================================

comptime {
    // Keep `has_sidecar_handlers` reachable so a future binary with no
    // sidecar handlers AND no workers can reintroduce a comptime gate
    // and dead-strip the SHM machinery.
    _ = handler_dispatch.has_sidecar_handlers;
}
/// Resolve the Handlers type. Always returns the native
/// `HandlersType(StorageParam)`. A project with no native handlers
/// has none to invoke: `try_dispatch`'s per-op fork sends its
/// requests through the SHM transport directly.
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

/// The most bytes of page one response can carry, for the buffer it is
/// encoded into: a connection's own, or a large one borrowed for a
/// sidecar's page. The arithmetic, the numbers for each kind of
/// response and who checks are beside it, in the framework
/// (`http_response.page_max`), where the protocol's vectors read it too.
pub const response_body_max = http_response.page_max;
/// Whether a page fits its response once encoded: for a Datastar
/// request its size in the response depends on its line breaks
/// (`http_response.page_fits`).
pub const response_page_fits = http_response.page_fits;
pub const ResponseBuffer = http_response.ResponseBuffer;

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
    identity: *const Identity,
    session: SessionAction,
    secret_key: *const [auth.key_length]u8,
) CommitResult {
    const cookie_hdr = http_response.format_cookie_header(identity, session, secret_key);
    const set_cookie: ?[]const u8 = if (cookie_hdr.len > 0) cookie_hdr.slice() else null;

    // Encoded into whichever buffer it is handed: a connection's own, or
    // a large one a sidecar's page borrowed. The budget is that buffer's.
    const buffer: ResponseBuffer =
        if (send_buf.len == http.response_large_max) .large else .connection;
    assert(send_buf.len == buffer.size());
    // The callers checked the page (`server.zig`: `commit_render`,
    // `page_refused`, `page_buffer_reserve`) and refused one that does
    // not fit: past them, one is a bug, and is not cut.
    if (!response_page_fits(buffer, is_datastar_request, html)) {
        @panic("render output exceeded its response's buffer once encoded");
    }
    if (is_datastar_request) {
        var pos: usize = 0;
        pos += sse.encode_headers(send_buf[pos..], set_cookie);
        if (html.len > 0) {
            const event_len = sse.encode_render_result(send_buf[pos..], html);
            // Pair: the size `response_page_fits` checked is the size
            // written. A second walk of the page: under `verify` only.
            if (constants.verify) assert(event_len == sse.patch_event_size(html));
            pos += event_len;
        }
        return .{
            .status = status,
            .response = .{ .offset = 0, .len = @intCast(pos), .keep_alive = false },
        };
    } else {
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
            .response = http_response.backfill_headers(send_buf, html.len, set_cookie, false),
        };
    }
}

// Sidecar pipeline removed — sidecar now goes through the same
// HandlersType dispatch as native. See handler_prefetch, handler_execute,
// handler_render sidecar branches. One pipeline driven by
// server.commit_dispatch (stage-based state machine).
