//! The reference app as the framework sees it: the scanner's project
//! file (`generated/project.generated.zig`), with the framework's types
//! given to its tables (`framework/project.zig`) and its dispatch
//! derived from its table of native handlers
//! (`framework/handler_dispatch.zig`).
//!
//! Its own file so that `state_machine.zig`, the fuzzers and the
//! benchmarks can reach a route or a handler's module without importing
//! `app.zig`.

const std = @import("std");
const assert = std.debug.assert;
const message = @import("message.zig");
const protocol = @import("framework/protocol.zig");
const state_machine = @import("state_machine.zig");
const storage = @import("storage.zig");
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

/// The app's database: its tables are created when a fresh database is
/// opened.
pub const Storage = storage.SqliteStorageType(schema);

const schema: storage.Schema = .{
    .sql = @embedFile("storage/schema.sql"),
    .version = 3,
    // v3: collections can be deactivated, members removed.
    .migration =
    \\ALTER TABLE collections ADD COLUMN active INTEGER NOT NULL DEFAULT 1;
    \\ALTER TABLE collection_members ADD COLUMN removed INTEGER NOT NULL DEFAULT 0;
    ,
};

comptime {
    shapes.routes_check(routes);
}

comptime {
    // Pair assertion across the two paths: the scanner hashed
    // operations.json at runtime and wrote the result next to the enum;
    // here the enum itself is hashed at comptime. A registry edited
    // without re-running the scanner fails to compile.
    assert(generated.registry_checksum == protocol.registry_checksum(message.Operation));
    assert(generated.Operation == message.Operation);
}
comptime {
    // The framework's wire limits hold this app's largest requests.
    // One write per order item plus the order itself; one prefetch
    // query per order item; three lists on the dashboard.
    assert(protocol.writes_max >= message.writes_max);
    assert(protocol.queries_max >= message.order_items_max);
    assert(protocol.queries_max >= 3);
    assert(protocol.frame_max >= 3 * message.list_max * 1024);

    // A cell holds every string field of this app.
    assert(protocol.cell_value_max >= message.product_description_max);
    assert(protocol.cell_value_max >= message.product_name_max);
    assert(protocol.cell_value_max >= message.collection_name_max);
    assert(protocol.cell_value_max >= message.search_query_max);
    assert(protocol.cell_value_max >= message.email_max);
    assert(protocol.cell_value_max >= message.payment_ref_max);
}

test "project file: a TypeScript project's file compiles against the framework's types" {
    // Before the project file, nothing compiled what the scanner wrote
    // for a TypeScript project, and what it wrote did not compile.
    // This is the TypeScript example's file (numbered by this app's
    // registry, for the sidecar simulation).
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

test "cross-language enum vector — write operation/status mappings" {
    // Write operation and status enum mappings as JSON. The TS test reads
    // this file and verifies its OperationValues/StatusValues match.
    var buf: [4096]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const w = fbs.writer();

    w.writeAll("{\"operations\":{") catch unreachable;
    {
        var first = true;
        inline for (@typeInfo(message.Operation).@"enum".fields) |f| {
            if (!first) w.writeAll(",") catch unreachable;
            first = false;
            w.print("\"{s}\":{d}", .{ f.name, f.value }) catch unreachable;
        }
    }
    w.writeAll("},\"statuses\":{") catch unreachable;
    {
        var first = true;
        inline for (@typeInfo(message.Status).@"enum".fields) |f| {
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
    const fields = @typeInfo(message.Operation).@"enum".fields;
    var entries: [fields.len]protocol.RegistryEntry = undefined;
    inline for (fields, 0..) |field, index| {
        entries[index] = .{ .name = field.name, .value = field.value };
    }
    std.mem.sort(protocol.RegistryEntry, &entries, {}, struct {
        fn less(_: void, a: protocol.RegistryEntry, b: protocol.RegistryEntry) bool {
            return a.value < b.value;
        }
    }.less);

    const checksum = comptime protocol.registry_checksum(message.Operation);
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
