//! The table of each operation's statuses in the project file the build
//! writes (`operation_statuses` in `project.generated.zig`): the literals
//! its `[handle]`'s returns name, and `ok`. The server holds a sidecar's
//! answer to it (`framework/sidecar_answer.zig`), and the manifest gives
//! the sidecar the same lists (`statuses`). In a file of its own because
//! the scanner is near the 256 KiB a file may have.

const std = @import("std");
const assert = std.debug.assert;
const scanner = @import("annotation_scanner.zig");

/// One entry per operation value, in value order; empty for an
/// operation with no `[handle]` (a worker, or one no handler serves any
/// more), whose answer the server never takes.
pub fn project_text(
    arena: std.mem.Allocator,
    op_statuses: []const scanner.OperationStatuses,
    registry: []const scanner.OperationEntry,
) ![]const u8 {
    assert(registry.len > 0);
    var text = std.ArrayList(u8).init(arena);
    const w = text.writer();
    const value_count: usize = @as(usize, registry[registry.len - 1].value) + 1;
    try w.writeAll(
        \\
        \\/// The statuses each operation's handle may return: those the build
        \\/// read in it, and `ok`. Indexed by operation value.
        \\
    );
    try w.print("pub const operation_statuses = [{d}][]const Status{{\n", .{value_count});
    var registry_next: usize = 0;
    for (0..value_count) |value| {
        // Sorted by value, no value twice (`registry_parse`).
        const entry = registry[registry_next];
        if (entry.value != value) {
            try w.print("    &.{{}}, // unused value {d}\n", .{value});
            continue;
        }
        registry_next += 1;
        const statuses: []const []const u8 = for (op_statuses) |operation| {
            if (std.mem.eql(u8, operation.operation, entry.name)) break operation.statuses;
        } else &.{};
        // As `zig fmt` writes it: no spaces inside the braces of none or
        // one, a space inside those of several.
        const padding = if (statuses.len > 1) " " else "";
        try w.print("    &.{{{s}", .{padding});
        for (statuses, 0..) |status, index| {
            assert(status.len > 0);
            try w.print("{s}.{}", .{ if (index == 0) "" else ", ", std.zig.fmtId(status) });
        }
        try w.print("{s}}}, // .{s}\n", .{ padding, entry.name });
    }
    assert(registry_next == registry.len);
    try w.writeAll("};\n");
    return text.items;
}
