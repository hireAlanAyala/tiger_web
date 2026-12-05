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
    .version = 3,
    // v3: collections can be deactivated, members removed.
    .migration =
    \\ALTER TABLE collections ADD COLUMN active INTEGER NOT NULL DEFAULT 1;
    \\ALTER TABLE collection_members ADD COLUMN removed INTEGER NOT NULL DEFAULT 0;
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
    // One write per order item plus the order itself; one prefetch
    // query per order item; three lists on the dashboard.
    const protocol = tiger_web.protocol;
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
