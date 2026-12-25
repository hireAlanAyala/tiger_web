//! The shapes of the tables a project gives its server.
//!
//! The scanner writes one file per project, `project.generated.zig`:
//! the operation list, the status list, the routes, the queries the
//! server may run itself before a sidecar handler, and the table of
//! native handlers. That file imports nothing from the framework, so it
//! is the same text wherever the project lives. Its tables are functions
//! that take their element type from here:
//!
//!     project.routes(RouteType(project.Operation))
//!     project.prefetch_specs(PrefetchSpec)
//!
//! A table of plain values is a constant: `worker_timeouts_ms`,
//! `cron_intervals_ms`, `live_operations`. So is a table of operations,
//! which the generated file's own `Operation` types: `worker_failures`,
//! `worker_operations`.

const std = @import("std");
const http = @import("http.zig");
const parse = @import("parse.zig");
const protocol = @import("protocol.zig");
const constants = @import("constants.zig");

/// A route is data for every language: the method and pattern that
/// select an operation. Which runtime then serves the operation is the
/// dispatch table's business (`handler_dispatch.zig`), not the route's.
pub fn RouteType(comptime Operation: type) type {
    return struct {
        operation: Operation,
        method: http.Method,
        pattern: []const u8,
        query_params: []const []const u8,
    };
}

/// Where the server takes a query parameter from in the request,
/// before the handler's route function has run. `id` is the path's
/// `:id`; `field` names a path parameter, a body field or a `// query`
/// parameter of the route (`query_param`, read from the request's query
/// as the sidecar reads it: `query_string.zig`). `now` is the
/// operation's time, `ctx.now`, and `visitor` and `user` are who is
/// asking, `ctx.visitor` and `ctx.user` (`protocol.operation_context_size`):
/// the server fixed them before it runs the queries and sends the same
/// values in the CALL, so they are known exactly, not predicted. A user
/// of nobody is NULL.
pub const ParamSource = enum {
    none,
    id,
    path_param,
    body_field,
    query_param,
    zero_id,
    literal_int,
    body_json_array,
    now,
    visitor,
    user,
};

/// What a body field that is absent (or not a string), or a query
/// parameter that is absent, is bound as: NULL, "", 32 zeros, or the
/// `fallback` of `route`'s `?? "text"` (absent) or `|| "text"` (absent
/// or empty). The last two are a query parameter's only.
pub const Absent = enum { null_value, empty, zeros, fallback, fallback_or_empty };

pub const ParamSpec = struct {
    source: ParamSource,
    field: []const u8,
    subfield: []const u8 = "",
    int_val: i64,
    absent: Absent = .null_value,
    /// `route`'s text for an absent query parameter (`Absent.fallback`,
    /// `fallback_or_empty`).
    fallback: []const u8 = "",
};

pub const QuerySpec = struct {
    sql: []const u8,
    mode: protocol.QueryMode,
    params: []const ParamSpec,
    key: []const u8,
};

/// The queries of one sidecar operation's prefetch, which the server
/// runs itself so that the request takes one round trip. An operation
/// with no entry takes two: its SQL is not a literal, its parameters
/// are not predictable from the request, or its handler is native.
pub const PrefetchSpec = struct {
    queries: []const QuerySpec,
};

/// Validate a project's route table at compile time.
///
/// Exhaustiveness (every operation has a route) is not checked: worker
/// operations have none. The scanner validates it.
///
/// Shared route patterns are allowed: handlers disambiguate at run time
/// (GET /products is list or search, by the `q` query parameter).
/// Filtering a collection by a query parameter is the same endpoint,
/// not a sub-resource.
pub fn routes_check(comptime routes: anytype) void {
    comptime {
        // Each route costs a bounded number of branches below; the
        // default budget runs out near 120 routes.
        @setEvalBranchQuota(1_000 + routes.len * 2_000);
        for (routes) |route| {
            // Path params + query params fit in RouteParams.
            const path_params = parse.count_params(route.pattern);
            const total = path_params + route.query_params.len;
            if (total > parse.max_route_params) {
                @compileError("route " ++ route.pattern ++
                    " has too many params (path + query)");
            }
        }
    }
}

/// Validate a project's one-trip prefetch queries at compile time: each
/// one's SQL is 1 to `protocol.sql_max` bytes and takes at most
/// `protocol.parameters_max` parameters, the limits the server holds a
/// sidecar's SQL to where it reads it. The scanner copies a handler's
/// SQL literal as it is; the build is where it is checked, so that
/// `Storage.prepare_raw` may assert the length. Placeholders the SQL
/// names past its parameters are SQLite's to count: the server checks
/// them when it runs the query, which then fails and the request takes
/// two round trips.
pub fn prefetch_specs_check(comptime specs: anytype) void {
    comptime {
        for (specs, 0..) |spec_maybe, operation| {
            const spec = spec_maybe orelse continue;
            for (spec.queries) |query| {
                if (query.sql.len == 0) {
                    @compileError(std.fmt.comptimePrint(
                        "operation {d}: a prefetch query has no SQL",
                        .{operation},
                    ));
                }
                if (query.sql.len > protocol.sql_max) {
                    @compileError(std.fmt.comptimePrint(
                        "operation {d}: a prefetch query's SQL is {d} bytes, the limit is {d}",
                        .{ operation, query.sql.len, protocol.sql_max },
                    ));
                }
                if (query.params.len > protocol.parameters_max) {
                    @compileError(std.fmt.comptimePrint(
                        "operation {d}: a prefetch query has {d} parameters, the limit is {d}",
                        .{ operation, query.params.len, protocol.parameters_max },
                    ));
                }
            }
        }
    }
}

/// Validate a project's worker timeouts at compile time
/// (`worker_timeouts_ms` in the project file, by operation value): a
/// worker has one and nothing else does, and each is within the range
/// (`protocol.worker_timeout_min_ms` to `worker_timeout_max_ms`) and a
/// whole number of ticks, as a run is counted. The scanner refuses a
/// directive outside the range; this holds the file to it whoever
/// wrote it.
pub fn worker_timeouts_check(comptime Operation: type, comptime timeouts_ms: anytype) void {
    comptime {
        for (timeouts_ms, 0..) |timeout_maybe, value| {
            const operation: ?Operation = for (@typeInfo(Operation).@"enum".fields) |field| {
                if (field.value == value) break @enumFromInt(value);
            } else null;
            const worker = if (operation) |op| op.is_worker() else false;
            if (worker != (timeout_maybe != null)) {
                @compileError(std.fmt.comptimePrint(
                    "operation {d}: a timeout is given to a worker, and only to one",
                    .{value},
                ));
            }
            const timeout_ms = timeout_maybe orelse continue;
            if (timeout_ms < protocol.worker_timeout_min_ms or
                timeout_ms > protocol.worker_timeout_max_ms)
            {
                @compileError(std.fmt.comptimePrint(
                    "operation {d}: a worker's timeout is {d} ms, the range is {d} to {d}",
                    .{
                        value,                          timeout_ms,
                        protocol.worker_timeout_min_ms, protocol.worker_timeout_max_ms,
                    },
                ));
            }
            if (timeout_ms % constants.tick_ms != 0) {
                @compileError(std.fmt.comptimePrint(
                    "operation {d}: a worker's timeout is {d} ms, not a whole number of ticks",
                    .{ value, timeout_ms },
                ));
            }
        }
        // Every worker has an entry: the table is as long as the
        // highest operation value.
        for (@typeInfo(Operation).@"enum".fields) |field| {
            if (field.value >= timeouts_ms.len) {
                @compileError("operation " ++ field.name ++ " has no entry in worker_timeouts_ms");
            }
        }
    }
}

/// The operation of `Operation` whose value is `value`, or null when no
/// operation has it.
fn operation_at(comptime Operation: type, comptime value: usize) ?Operation {
    for (@typeInfo(Operation).@"enum".fields) |field| {
        if (field.value == value) return @enumFromInt(value);
    }
    return null;
}

/// What the framework submits for a run of `worker` (`target`, its
/// failure operation or one its body names), against what it can
/// submit: an operation of the project, not `root`, not a worker, not a
/// cron, not live, and a mutation, so that its commit is in the log
/// with the end of the run it records. Each pairs a refusal of the
/// scanner's (`worker_target_refusal`). Not live is also implied by a
/// mutation (`live_operations_check`), and is checked on its own all
/// the same: a page sent again would run the operation again.
fn worker_target_check(
    comptime Operation: type,
    comptime worker: Operation,
    comptime target: Operation,
    comptime cron_intervals_ms: anytype,
    comptime live_operations: anytype,
) void {
    const said = "worker " ++ @tagName(worker) ++ " names " ++ @tagName(target) ++ ", ";
    if (@intFromEnum(target) == 0) @compileError(said ++ "the root, which is no operation");
    if (target.is_worker()) @compileError(said ++ "a worker");
    const value = @intFromEnum(target);
    if (value < cron_intervals_ms.len and cron_intervals_ms[value] != null) {
        @compileError(said ++ "a cron");
    }
    if (value < live_operations.len and live_operations[value]) {
        @compileError(said ++ "which is live");
    }
    if (!target.is_mutation()) @compileError(said ++ "which is not a mutation");
}

/// Validate a project's failure operations at compile time
/// (`worker_failures` in the project file, by operation value): every
/// worker has a failure operation, and nothing else has one; each is
/// what the framework can submit (`worker_target_check`). Several
/// workers may have the same one. The scanner refuses each of these
/// (`worker_targets_check`); this holds the file to them whoever wrote
/// it, and is what the server relies on when a run fails.
pub fn worker_failures_check(
    comptime Operation: type,
    comptime failures: anytype,
    comptime cron_intervals_ms: anytype,
    comptime live_operations: anytype,
) void {
    comptime {
        @setEvalBranchQuota(1_000 + failures.len * failures.len * 4);
        for (failures, 0..) |failure_maybe, value| {
            const operation = operation_at(Operation, value);
            const worker = if (operation) |op| op.is_worker() else false;
            if (worker != (failure_maybe != null)) {
                @compileError(std.fmt.comptimePrint(
                    "operation {d}: every worker has a failure operation, and only a worker does",
                    .{value},
                ));
            }
            const failure = failure_maybe orelse continue;
            worker_target_check(
                Operation,
                operation.?,
                failure,
                cron_intervals_ms,
                live_operations,
            );
        }
        // Every operation has an entry: the table is as long as the
        // highest operation value.
        for (@typeInfo(Operation).@"enum".fields) |field| {
            if (field.value >= failures.len) {
                @compileError("operation " ++ field.name ++ " has no entry in worker_failures");
            }
        }
    }
}

/// Validate the operations each worker's body names at compile time
/// (`worker_operations` in the project file, by operation value): only
/// a worker names any; each is what the framework can submit
/// (`worker_target_check`); a worker's are in operation value order,
/// each once. The scanner refuses each of these (`worker_targets_check`,
/// `emit_worker_operations_section`); this holds the file to them
/// whoever wrote it, and is what the server checks a worker's answer
/// against (`App.worker_names`).
pub fn worker_operations_check(
    comptime Operation: type,
    comptime operations: anytype,
    comptime cron_intervals_ms: anytype,
    comptime live_operations: anytype,
) void {
    comptime {
        @setEvalBranchQuota(1_000 + operations.len * operations.len * 4);
        for (operations, 0..) |named, value| {
            if (named.len == 0) continue;
            const worker = operation_at(Operation, value) orelse @compileError(
                std.fmt.comptimePrint("value {d}: no operation has it, and it names " ++
                    "operations", .{value}),
            );
            if (!worker.is_worker()) {
                @compileError("operation " ++ @tagName(worker) ++ " names operations, and " ++
                    "only a worker does");
            }
            for (named, 0..) |target, index| {
                worker_target_check(
                    Operation,
                    worker,
                    target,
                    cron_intervals_ms,
                    live_operations,
                );
                if (index == 0) continue;
                if (@intFromEnum(named[index - 1]) >= @intFromEnum(target)) {
                    @compileError("worker " ++ @tagName(worker) ++ ": the operations it " ++
                        "names are not in value order, each once");
                }
            }
        }
        // Every operation has an entry: the table is as long as the
        // highest operation value.
        for (@typeInfo(Operation).@"enum".fields) |field| {
            if (field.value >= operations.len) {
                @compileError("operation " ++ field.name ++ " has no entry in worker_operations");
            }
        }
    }
}

/// Validate a project's crons at compile time (`cron_intervals_ms` in
/// the project file, by operation value): a cron is an operation of the
/// project and not a worker; its interval is within the range
/// (`protocol.cron_interval_min_ms` to `cron_interval_max_ms`) and a
/// whole number of ticks, as the schedule counts it (`cron.zig`); there
/// are at most `protocol.crons_max`; no route names one (a cron has no
/// request); and the server can run its prefetch with no request: it
/// has a one-trip spec whose every parameter is the operation's time or
/// a number. The scanner refuses each of these; this holds the file to
/// them whoever wrote it, and is what the server relies on when it
/// starts a run (`cron_run_start` in `server.zig`).
pub fn cron_intervals_check(
    comptime Operation: type,
    comptime intervals_ms: anytype,
    comptime specs: anytype,
    comptime routes: anytype,
) void {
    comptime {
        var count: u32 = 0;
        for (intervals_ms, 0..) |interval_maybe, value| {
            const interval_ms = interval_maybe orelse continue;
            count += 1;
            const operation: Operation = for (@typeInfo(Operation).@"enum".fields) |field| {
                if (field.value == value) break @enumFromInt(value);
            } else @compileError(std.fmt.comptimePrint(
                "value {d}: an interval is given to no operation",
                .{value},
            ));
            const name = @tagName(operation);
            if (operation.is_worker()) {
                @compileError("operation " ++ name ++ " is a worker and a cron");
            }
            if (interval_ms < protocol.cron_interval_min_ms or
                interval_ms > protocol.cron_interval_max_ms)
            {
                @compileError(std.fmt.comptimePrint(
                    "operation {s}: a cron's interval is {d} ms, the range is {d} to {d}",
                    .{
                        name,                          interval_ms,
                        protocol.cron_interval_min_ms, protocol.cron_interval_max_ms,
                    },
                ));
            }
            if (interval_ms % constants.tick_ms != 0) {
                @compileError(std.fmt.comptimePrint(
                    "operation {s}: a cron's interval is {d} ms, not a whole number of ticks",
                    .{ name, interval_ms },
                ));
            }
            for (routes) |route| {
                if (route.operation == operation) {
                    @compileError("route " ++ route.pattern ++ " names ." ++ name ++
                        ", a cron: a cron has no request");
                }
            }
            if (value >= specs.len) @compileError("cron " ++ name ++ " has no prefetch spec");
            const spec = specs[value] orelse @compileError("cron " ++ name ++
                " has no prefetch the server runs: a cron's prefetch takes one round trip");
            for (spec.queries) |query| {
                for (query.params) |param| {
                    switch (param.source) {
                        .now, .literal_int => {},
                        else => @compileError("cron " ++ name ++ ": a prefetch parameter " ++
                            "from ." ++ @tagName(param.source) ++ "; a cron has no request, " ++
                            "only the operation's time and numbers"),
                    }
                }
            }
        }
        if (count > protocol.crons_max) {
            @compileError(std.fmt.comptimePrint(
                "{d} crons, the most is {d}",
                .{ count, protocol.crons_max },
            ));
        }
        // Every operation has an entry: the table is as long as the
        // highest operation value.
        for (@typeInfo(Operation).@"enum".fields) |field| {
            if (field.value >= intervals_ms.len) {
                @compileError("operation " ++ field.name ++ " has no entry in cron_intervals_ms");
            }
        }
    }
}

/// Validate which of a project's operations are live at compile time
/// (`live_operations` in the project file, by operation value): a live
/// operation is an operation of the project, a read, not a worker and
/// not a cron, and every route that names it, at least one, is a GET.
/// The scanner refuses each of these (`live_check`, which also asks for
/// a render, which this file cannot see); this holds the file to them
/// whoever wrote it, and is what the server relies on when it opens a
/// stream and sends it again.
pub fn live_operations_check(
    comptime Operation: type,
    comptime live_operations: anytype,
    comptime intervals_ms: anytype,
    comptime routes: anytype,
) void {
    comptime {
        for (live_operations, 0..) |live, value| {
            if (!live) continue;
            const operation: Operation = for (@typeInfo(Operation).@"enum".fields) |field| {
                if (field.value == value) break @enumFromInt(value);
            } else @compileError(std.fmt.comptimePrint(
                "value {d}: no operation has it, and it is live",
                .{value},
            ));
            const name = @tagName(operation);
            if (operation.is_worker()) {
                @compileError("operation " ++ name ++ " is a worker and live");
            }
            if (operation.is_mutation()) {
                @compileError("operation " ++ name ++ " is a mutation and live: only a read is");
            }
            if (value < intervals_ms.len and intervals_ms[value] != null) {
                @compileError("operation " ++ name ++ " is a cron and live");
            }
            var routed = false;
            for (routes) |route| {
                if (route.operation != operation) continue;
                routed = true;
                if (route.method != .get) {
                    @compileError("route " ++ route.pattern ++ " names ." ++ name ++
                        ", which is live, and is not a GET");
                }
            }
            if (!routed) @compileError("operation " ++ name ++ " is live and has no route");
        }
        // Every operation has an entry: the table is as long as the
        // highest operation value.
        for (@typeInfo(Operation).@"enum".fields) |field| {
            if (field.value >= live_operations.len) {
                @compileError("operation " ++ field.name ++ " has no entry in live_operations");
            }
        }
    }
}

/// Validate a project's statuses at compile time (`operation_statuses`
/// in the project file, by operation value): the statuses a sidecar's
/// answer may name. Each operation has an entry; one that is not empty
/// holds `ok`, and none twice. A worker's is empty: it has no handle.
pub fn operation_statuses_check(
    comptime Operation: type,
    comptime Status: type,
    comptime operation_statuses: anytype,
) void {
    comptime {
        for (@typeInfo(Operation).@"enum".fields) |field| {
            if (field.value >= operation_statuses.len) {
                @compileError("operation " ++ field.name ++ " has no entry in operation_statuses");
            }
            const statuses: []const Status = operation_statuses[field.value];
            const operation: Operation = @enumFromInt(field.value);
            if (operation.is_worker() and statuses.len > 0) {
                @compileError("worker " ++ field.name ++ " has statuses, and no handle");
            }
            if (statuses.len == 0) continue;
            if (std.mem.count(Status, statuses, &.{.ok}) != 1) {
                @compileError("operation " ++ field.name ++ "'s statuses do not hold ok once");
            }
            for (statuses, 0..) |status, index| {
                if (std.mem.indexOfScalar(Status, statuses[0..index], status) != null) {
                    @compileError("operation " ++ field.name ++ " has a status twice");
                }
            }
        }
    }
}

/// Validate a project's prefetch keys at compile time (`prefetch_keys`
/// in the project file, by operation value): the names a sidecar gives
/// a CALL's row sets, one per query. Each operation has an entry; an
/// operation has at most `protocol.queries_max` keys, each 1 to 255
/// bytes (a route result writes a key's length in a byte), none twice;
/// and where the server runs an operation's queries itself
/// (`prefetch_specs`), its queries are those keys in the same order.
/// That last is the scanner's `prefetch_keys_agree`, from the same
/// annotations; held here whoever wrote the file, since a CALL text
/// names rows by these keys and the sidecar reads them by them.
pub fn prefetch_keys_check(
    comptime Operation: type,
    comptime prefetch_keys: anytype,
    comptime specs: anytype,
) void {
    comptime {
        for (prefetch_keys, 0..) |keys, value| {
            if (keys.len > protocol.queries_max) {
                @compileError(std.fmt.comptimePrint(
                    "value {d}: {d} prefetch keys, the limit is {d}",
                    .{ value, keys.len, protocol.queries_max },
                ));
            }
            for (keys, 0..) |key, index| {
                if (key.len == 0 or key.len > std.math.maxInt(u8)) {
                    @compileError(std.fmt.comptimePrint(
                        "value {d}: prefetch key {d} is {d} bytes, not 1 to 255",
                        .{ value, index, key.len },
                    ));
                }
                for (keys[0..index]) |earlier| {
                    if (std.mem.eql(u8, earlier, key)) {
                        @compileError(std.fmt.comptimePrint(
                            "value {d}: prefetch key \"{s}\" twice",
                            .{ value, key },
                        ));
                    }
                }
            }
            if (value >= specs.len) continue;
            const spec = specs[value] orelse continue;
            if (spec.queries.len != keys.len) {
                @compileError(std.fmt.comptimePrint(
                    "value {d}: the server runs {d} queries, and its prefetch keys are {d}",
                    .{ value, spec.queries.len, keys.len },
                ));
            }
            for (spec.queries, keys) |query, key| {
                if (!std.mem.eql(u8, query.key, key)) {
                    @compileError(std.fmt.comptimePrint(
                        "value {d}: the server's query is named \"{s}\" and its key \"{s}\"",
                        .{ value, query.key, key },
                    ));
                }
            }
        }
        for (@typeInfo(Operation).@"enum".fields) |field| {
            if (field.value >= prefetch_keys.len) {
                @compileError("operation " ++ field.name ++ " has no entry in prefetch_keys");
            }
        }
    }
}

comptime {
    // Method enum values match the cross-language contract
    // (method_vectors.json). If someone adds or reorders variants this
    // fires: update method_vectors.json and re-verify all languages.
    const assert = std.debug.assert;
    assert(@intFromEnum(http.Method.get) == 0);
    assert(@intFromEnum(http.Method.put) == 1);
    assert(@intFromEnum(http.Method.post) == 2);
    assert(@intFromEnum(http.Method.delete) == 3);
    assert(@typeInfo(http.Method).@"enum".fields.len == 4);
}

/// The pages of the browser engine (`engine_pages`, by operation value,
/// and `engine_build`, the digest of the engine's file; `src/app.zig`):
/// none without a build, and each a GET's operation, the address a
/// navigation reaches. Not a worker's: no browser asks for one.
pub fn engine_pages_check(
    comptime Operation: type,
    comptime build: u128,
    comptime pages: anytype,
    comptime routes: anytype,
) void {
    comptime {
        for (@typeInfo(Operation).@"enum".fields) |field| {
            if (field.value >= pages.len) {
                @compileError("operation " ++ field.name ++ " has no entry in engine_pages");
            }
        }
        for (pages, 0..) |page, value| {
            if (!page) continue;
            if (build == 0) {
                @compileError(std.fmt.comptimePrint(
                    "value {d} is a page of the engine, and the project has no engine_build",
                    .{value},
                ));
            }
            const operation: Operation = for (@typeInfo(Operation).@"enum".fields) |field| {
                if (field.value == value) break @enumFromInt(value);
            } else @compileError(std.fmt.comptimePrint(
                "value {d}: no operation has it, and it is a page of the engine",
                .{value},
            ));
            const name = @tagName(operation);
            if (operation.is_worker()) {
                @compileError("operation " ++ name ++ " is a worker and a page of the engine");
            }
            var routed = false;
            for (routes) |route| {
                if (route.operation == operation and route.method == .get) routed = true;
            }
            if (!routed) {
                @compileError("operation " ++ name ++ " is a page of the engine and no GET " ++
                    "route names it");
            }
        }
    }
}
