//! Project tests: a sidecar's table of another build is refused, end to
//! end (protocol 15).
//!
//! The scanner writes the digest of a build into the project file the
//! server is compiled with and into the manifest the sidecar's table is
//! generated from; the sidecar states it in READY. A handler edited so
//! that the build's operations stay the same and its table does not
//! (a prefetch's rows under another name) gives a build of another
//! digest. The built server of the new build refuses a sidecar that
//! loads the old table, each time it starts one, and answers that
//! nothing was applied; the new table is paired with as soon as it is
//! back.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const paths = @import("framework/testing/paths.zig");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;
const cli_exe = project_tests.cli_exe;
const zig_exe = project_tests.zig_exe;

const table_path = "tigerweb/handlers.generated.ts";
const registry_path = "tigerweb/operations.json";
const generated_size_max = 1024 * 1024;

test "scaffolded project: the server refuses a table of another build of the same operations" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    const arena = shell.arena.allocator();
    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    {
        try shell.pushd(project);
        defer shell.popd();

        try shell.exec("{cli} build src/", .{ .cli = cli_exe });
        try shell.exec("{cli} schema --db=built.db apply schema.sql", .{ .cli = cli_exe });
    }
    const table_old = try dir.readFileAlloc(arena, table_path, generated_size_max);
    const registry_old = try dir.readFileAlloc(arena, registry_path, generated_size_max);

    // The same operations, the list's rows under another name: another
    // build, whose table the server of the first would misread.
    try project_tests.handler_edit(
        shell,
        dir,
        "src/list_items.ts",
        "items: db.queryAll",
        "rows: db.queryAll",
    );
    try project_tests.handler_edit(
        shell,
        dir,
        "src/list_items.ts",
        "ctx.prefetched.items",
        "ctx.prefetched.rows",
    );
    {
        try shell.pushd(project);
        defer shell.popd();

        try shell.exec("{cli} build src/", .{ .cli = cli_exe });
    }
    const table_new = try dir.readFileAlloc(arena, table_path, generated_size_max);
    const registry_new = try dir.readFileAlloc(arena, registry_path, generated_size_max);
    try std.testing.expectEqualStrings(registry_old, registry_new);
    try std.testing.expect(!std.mem.eql(u8, table_old, table_new));
    for ([_][]const u8{ table_old, table_new }) |table| {
        try std.testing.expect(std.mem.indexOf(u8, table, "export const buildDigest = 0x") != null);
    }

    // The table of the build before, beside the server of this one.
    try dir.writeFile(.{ .sub_path = table_path, .data = table_old });

    // Short, and not in the project: a socket path has 107 bytes.
    var socket_path_buf: [paths.path_max]u8 = undefined;
    const socket_path = paths.temporary(&socket_path_buf, "web_build", ".sock");
    defer std.fs.cwd().deleteFile(socket_path) catch {};

    var server = try ProjectServer.start_built(shell, project, socket_path, 0);
    defer server.stop();

    const port = server.port;
    defer paths.shared_memory_remove(port);

    // Refused, and refused again when the server starts another: never
    // paired, so a request is answered that nothing was applied.
    try server.wait_until_log_count("sidecar: build mismatch", 2);
    const refused = try server.request(.GET, "/", null);
    try refused.expect_failure(.nothing_applied);
    const log_refused = try server.log_read();
    try std.testing.expect(std.mem.indexOf(u8, log_refused, "sidecar: slot 0 ready") == null);

    // The table of this build: the next sidecar the server starts pairs.
    try dir.writeFile(.{ .sub_path = table_path, .data = table_new });
    try server.wait_until_body(.GET, "/", "No items yet");

    const log_text = try server.log_read();
    try std.testing.expect(std.mem.indexOf(u8, log_text, "sidecar: slot 0 ready") != null);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "panic") == null);
}
