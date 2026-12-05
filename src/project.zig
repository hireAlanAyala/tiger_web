//! The reference app as the framework sees it: the scanner's project
//! file (`generated/project.generated.zig`), with the framework's types
//! given to its tables (`framework/project.zig`) and its dispatch
//! derived from its table of native handlers
//! (`framework/handler_dispatch.zig`).
//!
//! Its own file so that `state_machine.zig`, the fuzzers and the
//! benchmarks can reach a route or a handler's module without importing
//! `app.zig`.

const message = @import("message.zig");
const state_machine = @import("state_machine.zig");
const generated = @import("generated/project.generated.zig");
const shapes = @import("framework/project.zig");
const HandlerDispatchType = @import("framework/handler_dispatch.zig").HandlerDispatchType;

pub const Route = shapes.RouteType(message.Operation);

/// Most specific pattern first: the first match is the winner.
pub const routes: []const Route = generated.routes(Route);

pub const handler_dispatch = HandlerDispatchType(
    message.Operation,
    message.Message,
    message.Status,
    state_machine.HandleResult,
    generated.handler_imports,
);

comptime {
    shapes.routes_check(routes);
}

test "project file: a TypeScript project's file compiles against the framework's types" {
    // Before the project file, nothing compiled what the scanner wrote
    // for a TypeScript project, and what it wrote did not compile.
    // This is the TypeScript example's file (numbered by this app's
    // registry, for the sidecar simulation).
    const std = @import("std");
    const ts = @import("generated/sim_sidecar_project.generated.zig");

    const TsRoute = shapes.RouteType(ts.Operation);
    const ts_routes = comptime ts.routes(TsRoute);
    comptime shapes.routes_check(ts_routes);
    try std.testing.expect(ts_routes.len > 0);

    // One query table entry per operation value.
    const specs = comptime ts.prefetch_specs(shapes.PrefetchSpec);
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
    const std = @import("std");

    try std.testing.expect(routes.len > 0);
    for (routes) |route| try std.testing.expect(!route.operation.is_worker());
    try std.testing.expect(!handler_dispatch.is_sidecar_operation(.get_product));
    // Its worker operations have handlers only in the TypeScript
    // example, so here they are the sidecar's.
    try std.testing.expect(handler_dispatch.is_sidecar_operation(.charge_payment));
    // A native handler prefetches for itself: the server runs no
    // queries on its behalf.
    const specs = comptime generated.prefetch_specs(shapes.PrefetchSpec);
    try std.testing.expect(specs[@intFromEnum(message.Operation.get_product)] == null);
}
