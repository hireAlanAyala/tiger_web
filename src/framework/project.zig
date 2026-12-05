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

const std = @import("std");
const http = @import("http.zig");
const parse = @import("parse.zig");
const protocol = @import("../protocol.zig");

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
/// `:id`; `field` names a path parameter or a body field.
pub const ParamSource = enum {
    none,
    id,
    path_param,
    body_field,
    zero_id,
    literal_int,
    body_json_array,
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
