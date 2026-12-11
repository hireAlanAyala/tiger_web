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
//! A table of plain numbers is a constant: `worker_timeouts_ms`.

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
/// `:id`; `field` names a path parameter or a body field. `now` is the
/// operation's time, `msg.now` (`protocol.operation_time_size`): the
/// server fixed it before it runs the queries and sends the same value
/// in the CALL, so it is known exactly, not predicted.
pub const ParamSource = enum {
    none,
    id,
    path_param,
    body_field,
    zero_id,
    literal_int,
    body_json_array,
    now,
};

/// What a body field that is absent (or not a string) is bound as.
pub const Absent = enum { null_value, empty, zeros };

pub const ParamSpec = struct {
    source: ParamSource,
    field: []const u8,
    subfield: []const u8 = "",
    int_val: i64,
    absent: Absent = .null_value,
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
