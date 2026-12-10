//! The shop: the root of the reference app's `project` module.
//!
//! The framework asks a project for the names the scanner generates
//! (`generated/project.generated.zig`) and, optionally, a body limit
//! and a schema. A project with no Zig code gives the generated file
//! itself; this one has Zig handlers, so its root is written by hand
//! at the top of the project and passes the generated names on.
//!
//! The rest is what the reference app's tests, fuzzers and benchmarks
//! name: its types, its SQL, its message generators.

const std = @import("std");
const assert = std.debug.assert;
const tiger_web = @import("host").tiger_web;
const generated = @import("generated/project.generated.zig");

pub const Operation = generated.Operation;
pub const Status = generated.Status;
pub const registry_checksum = generated.registry_checksum;
pub const routes = generated.routes;
pub const prefetch_specs = generated.prefetch_specs;
pub const handler_imports = generated.handler_imports;

/// The largest request body: the order request.
pub const body_max = message.body_max;

/// The shop's tables, created when a fresh database is opened.
pub const schema: tiger_web.storage.Schema = .{
    .sql = @embedFile("storage/schema.sql"),
    .version = 4,
    // v4: the columns the TypeScript example's workers write, so that
    // the two shops keep one schema (`ci.zig` compares them byte for
    // byte). The shop here does not use them. The v3 migration
    // (collections deactivated, members removed) is in `sql` now.
    .migration =
    \\ALTER TABLE products ADD COLUMN image_status TEXT NOT NULL DEFAULT '';
    \\ALTER TABLE products ADD COLUMN thumbnail_url TEXT NOT NULL DEFAULT '';
    \\ALTER TABLE products ADD COLUMN image_url TEXT NOT NULL DEFAULT '';
    \\ALTER TABLE orders ADD COLUMN payment_status TEXT NOT NULL DEFAULT '';
    \\ALTER TABLE orders ADD COLUMN charge_id TEXT NOT NULL DEFAULT '';
    \\ALTER TABLE orders ADD COLUMN email_status TEXT NOT NULL DEFAULT '';
    ,
};

pub const message = @import("message.zig");
pub const sql = @import("sql.zig");
pub const fuzz_messages = @import("fuzz_messages.zig");

/// The load `tiger-web benchmark` drives: this app's requests. A
/// project without one has no benchmark subcommand to run.
pub const benchmark_load = @import("benchmark_load.zig");

comptime {
    // The framework's wire limits hold this app's largest requests.
    // One write per order item plus the order itself; three lists on
    // the dashboard. The shop's `create_order` prefetch makes one query
    // per order item (up to 20), but it is a native handler's: its
    // queries run in the server and never cross the wire, so
    // `queries_max` (16) does not bound them.
    assert(protocol.writes_max >= message.writes_max);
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

// The shop's own tests. They run in the unit-test binary, where this
// file is in the root module; `src/app.zig`, which binds any project,
// holds none that name a table or an operation.

const App = tiger_web.app;
const protocol = tiger_web.protocol;

test "duplicate insert returns false" {
    var storage = try App.Storage.init(":memory:");
    defer storage.deinit();

    const insert = "INSERT INTO products " ++
        "(id, name, description, price_cents, inventory, version, active) " ++
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);";

    // First insert succeeds.
    try std.testing.expect(storage.execute(
        insert,
        .{ @as(u128, 0x1234), "test", "", @as(u32, 100), @as(u32, 10), @as(u32, 1), true },
    ));
    // Duplicate insert fails (UNIQUE constraint).
    try std.testing.expect(!storage.execute(
        insert,
        .{ @as(u128, 0x1234), "test", "", @as(u32, 100), @as(u32, 10), @as(u32, 1), true },
    ));
}

test "project file: the reference app's handlers are all native" {
    try std.testing.expect(App.routes.len > 0);
    for (App.routes) |route| try std.testing.expect(!route.operation.is_worker());
    try std.testing.expect(!App.handler_dispatch.is_sidecar_operation(.get_product));
    // Its worker operations have handlers only in the TypeScript
    // example, so here they are the sidecar's.
    try std.testing.expect(App.handler_dispatch.is_sidecar_operation(.charge_payment));
    // A native handler prefetches for itself: the server runs no
    // queries on its behalf.
    try std.testing.expect(App.prefetch_specs[@intFromEnum(Operation.get_product)] == null);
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
        "  \"canonical_form\": \"CRC32 over [value: u16 BE][name_len: u8][name] " ++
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
