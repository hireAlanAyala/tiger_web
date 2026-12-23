//! The client's refusals, each through the build itself: every example
//! of `build_diagnostic_examples_client.zig` is built, and the build must
//! refuse it with the example's kind, at the example's place, naming the
//! example's name and its second place. The examples on the guide's page
//! are what the build says, not what it was meant to say.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const client_build = @import("client_build.zig");
const diagnostic = @import("build_diagnostic.zig");
const examples = @import("build_diagnostic_examples.zig");
const examples_client = @import("build_diagnostic_examples_client.zig");

const Kind = diagnostic.Kind;
const File = diagnostic.File;

fn kind_is_client(kind: Kind) bool {
    return std.mem.startsWith(u8, @tagName(kind), "client_");
}

const operations = operations: {
    var result: [examples_client.operations.len]client_build.Operation = undefined;
    for (&result, examples_client.operations) |*operation, name| {
        operation.* = .{
            .name = name,
            .method = "POST",
            .path = "/notes",
            .params = &.{},
            .live = false,
            .read = false,
        };
    }
    break :operations result;
};

/// The render an example writes, if any: a read's, from its annotation
/// to the end of the file.
fn renders_of(
    source: []const u8,
    file: u16,
    buffer: *[1]client_build.Render,
) []const client_build.Render {
    const start = std.mem.indexOf(u8, source, "// [render]") orelse return buffer[0..0];
    buffer[0] = .{
        .file = file,
        .body = .{ .start = @intCast(start), .end = @intCast(source.len) },
        .read = true,
    };
    return buffer[0..1];
}

fn example_check(kind: Kind) !void {
    const example = examples.example_of(kind);
    // A second place in a file of its own is where the text was first
    // written: that file is built before the example's.
    var files_buffer: [3]File = undefined;
    var files_count: u16 = 0;
    var related_file: u16 = 0;
    if (example.related) |place| {
        if (place.path) |path| {
            files_buffer[files_count] = .{ .path = path, .content = place.source.? };
            files_count += 1;
        }
    }
    const example_file = files_count;
    if (example.related) |place| {
        if (place.path == null) related_file = example_file;
    }
    files_buffer[files_count] = .{ .path = example.path, .content = example.source };
    files_count += 1;
    files_buffer[files_count] = examples_client.beside;
    files_count += 1;
    const files = files_buffer[0..files_count];

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const sources = try arena.allocator().alloc(u16, files.len);
    for (sources, 0..) |*source, index| source.* = @intCast(index);
    var renders_buffer: [1]client_build.Render = undefined;
    var list: diagnostic.List = .{};
    const output = try client_build.build(arena.allocator(), &list, .{
        .files = files,
        .sources = sources,
        .operations = &operations,
        .renders = renders_of(example.source, example_file, &renders_buffer),
        .development = true,
    });
    // The client file parsed as every build parses it: what the build
    // compiled beside a refusal is still one module, and what node's
    // parser refuses is a refusal of the build's.
    if (output.active) {
        try client_build.module_check(
            arena.allocator(),
            &list,
            &output,
            std.io.getStdErr().writer(),
        );
    }

    const span = examples.span_find(example.source, example.at, example.after);
    for (list.errors_slice()) |found| {
        if (found.kind != kind) continue;
        if (found.file != example_file) continue;
        if (found.span.start != span.start) continue;
        if (!std.mem.eql(u8, found.name.slice(), diagnostic.Name.from(example.name).slice())) {
            continue;
        }
        if (example.related) |place| {
            const related = found.related orelse continue;
            const content = files[related_file].content;
            const related_span = examples.span_find(content, place.at, place.after);
            if (related.file != related_file) continue;
            if (related.span.start != related_span.start) continue;
        } else if (found.related != null) continue;
        return;
    }
    std.debug.print("{s}: not refused as its example shows; the build said:\n", .{@tagName(kind)});
    for (list.errors_slice()) |found| {
        std.debug.print("  {s} file {d} at {d} name '{s}' related {?d} at {?d}\n", .{
            @tagName(found.kind),
            found.file,
            found.span.start,
            found.name.slice(),
            if (found.related) |related| related.file else null,
            if (found.related) |related| related.span.start else null,
        });
    }
    std.debug.print("  (expected at {d})\n", .{span.start});
    return error.TestExampleNotRefused;
}

test "client_build: every client kind's example is refused by the build as it shows" {
    @setEvalBranchQuota(100_000);
    var failed: u32 = 0;
    var checked: u32 = 0;
    inline for (comptime std.enums.values(Kind)) |kind| {
        if (comptime kind_is_client(kind)) {
            checked += 1;
            example_check(kind) catch |err| switch (err) {
                error.TestExampleNotRefused => failed += 1,
                else => return err,
            };
        }
    }
    assert(checked > 0);
    try testing.expectEqual(@as(u32, 0), failed);
}

test "client_build: the file an example is built beside is refused nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var list: diagnostic.List = .{};
    const output = try client_build.build(arena.allocator(), &list, .{
        .files = &.{examples_client.beside},
        .sources = &.{0},
        .operations = &operations,
        .renders = &.{},
        .development = true,
    });
    try testing.expect(output.active);
    const stderr = std.io.getStdErr().writer();
    try client_build.module_check(arena.allocator(), &list, &output, stderr);
    try testing.expectEqual(@as(u32, 0), list.errors_total);
}

test "client_build: the engine's address is the digest of what it serves, in every page" {
    const signals = "<script type=\"kissly\">sig n = 1;</script>";
    const source_a = "export const page = `<html><head></head>" ++ signals ++
        "<p>{{n + 1}}</p></html>`;\n";
    const source_b = "export const page = `<html><head></head>" ++ signals ++
        "<p>{{n + 2}}</p></html>`;\n";
    var digests: [3][32]u8 = undefined;
    for ([_][]const u8{ source_a, source_b, source_a }, &digests) |source, *digest| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        var list: diagnostic.List = .{};
        const output = try client_build.build(arena.allocator(), &list, .{
            .files = &.{.{ .path = "src/page.ts", .content = source }},
            .sources = &.{0},
            .operations = &.{},
            .renders = &.{},
            .development = false,
        });
        const stderr = std.io.getStdErr().writer();
        try client_build.module_check(arena.allocator(), &list, &output, stderr);
        try testing.expectEqual(@as(u32, 0), list.errors_total);
        // Until the engine is joined (`engine_file`), what is served
        // is the table: the digest is its.
        try testing.expect(output.engine == null);
        var expected: [32]u8 = undefined;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(output.table, &hash, .{});
        expected = std.fmt.bytesToHex(hash[0..16].*, .lower);
        try testing.expectEqualStrings(&expected, &output.digest);
        const tag = try client_build.engine_tag(arena.allocator(), output.digest);
        try testing.expect(std.mem.indexOf(u8, output.copies[0], tag) != null);
        digest.* = output.digest;
    }
    // Another table, another address; the same table, the same one.
    try testing.expect(!std.mem.eql(u8, &digests[0], &digests[1]));
    try testing.expectEqualStrings(&digests[0], &digests[2]);
}
