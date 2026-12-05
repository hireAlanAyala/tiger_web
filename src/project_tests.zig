//! Project tests: a new user's path, end to end.
//!
//! Scaffold a project with the CLI, build it, run it with the real
//! TypeScript sidecar, and assert that the project's own operations are
//! the ones the server executes and records.
//!
//! This is the layer `integration_tests.zig` deliberately does not
//! cover: that file asserts the prebuilt binary boots and serves the
//! reference app. Here the app is one no binary in the repository has
//! seen: the CLI unpacks the framework source it carries and compiles a
//! server for it, which is also the proof that the source it carries is
//! all a server needs. Every other test in the repo runs the ecommerce
//! operation set, which is how a server that only knew that set went
//! unnoticed (`docs/plans/project-compile.md`).
//!
//! The test drives processes and reads files. The one framework type it
//! shares is the WAL entry header, so that the on-disk layout has a
//! single definition.
//!
//! Needs `node` and `npm` on PATH. The CLI is given the repository's
//! own compiler (`TIGERWEB_ZIG`), so nothing is downloaded, and a cache
//! directory under `.zig-cache/` that later runs reuse.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

const Shell = @import("shell.zig");
const EntryHeader = @import("framework/wal.zig").EntryHeader;

const cli_exe: []const u8 = @import("test_options").cli_exe;
const zig_exe: []const u8 = @import("test_options").zig_exe;

/// Before it listens, `dev` compiles the project's server: SQLite the
/// first time on a machine, seconds after that. Then the sidecar starts
/// under `npx tsx`, which on a cold cache takes seconds more. Poll for
/// each up to this long (two minutes).
const ready_poll_interval_ms = 100;
const ready_poll_count_max = 1200;
/// How long a newly started sidecar is left alone before it is asked
/// anything: time for it to read every slot of the shared memory once
/// and act on what it finds there. It polls many times a millisecond.
const sidecar_settle_ms = 500;

const wal_size_max = 1024 * 1024;
const dev_log_size_max = 1024 * 1024;

/// A handler the scaffold does not ship: its `handle` returns a status
/// that only this project defines, and its `render` echoes the status
/// it was given. The `case` labels are there for the scanner, which
/// requires a render to name every status its `handle` can return.
const archive_item_source =
    \\import type {
    \\  RouteRequest, RouteResult, HandleContext, WriteDb, RenderContext,
    \\} from "tigerweb-node";
    \\
    \\// [route] .archive_item
    \\// match POST /archive
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  const id = String(parsed.id || "");
    \\  if (!id) return null;
    \\  return { id, body: { id } };
    \\}
    \\
    \\// [prefetch] .archive_item
    \\export async function prefetch() { return {}; }
    \\
    \\// [handle] .archive_item
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("DELETE FROM items WHERE id = ?1", ctx.body.id);
    \\  return "archived";
    \\}
    \\
    \\// [render] .archive_item
    \\export function render(ctx: RenderContext): string {
    \\  switch (ctx.status) {
    \\    case "archived":
    \\    case "ok":
    \\      return `<p>status=${ctx.status}</p>`;
    \\  }
    \\  return "";
    \\}
    \\
;

/// A handler added while `dev` runs: a new operation and route, which
/// are compiled into the server.
const ping_source =
    \\import type { RouteRequest, RouteResult, RenderContext } from "tigerweb-node";
    \\
    \\// [route] .ping
    \\// match GET /ping
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return { id: "", body: {} };
    \\}
    \\
    \\// [prefetch] .ping
    \\export async function prefetch() { return {}; }
    \\
    \\// [handle] .ping
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .ping
    \\export function render(ctx: RenderContext): string {
    \\  return "<p>pong</p>";
    \\}
    \\
;

const item_id = "0123456789abcdef0123456789abcdef";
const item_name = "project-test-item";

test "scaffolded project: its own operations are executed and recorded" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try DevServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    // The project's read operation.
    const list_empty = try dev.request(.GET, "/", null);
    try std.testing.expectEqual(std.http.Status.ok, list_empty.status);
    try std.testing.expect(std.mem.indexOf(u8, list_empty.body, "No items yet") != null);

    // The project's write operation.
    const created = try dev.request(
        .POST,
        "/",
        "{\"id\":\"" ++ item_id ++ "\",\"name\":\"" ++ item_name ++ "\"}",
    );
    try std.testing.expectEqual(std.http.Status.ok, created.status);
    try std.testing.expect(std.mem.indexOf(u8, created.body, "Created.") != null);

    const list_one = try dev.request(.GET, "/", null);
    try std.testing.expectEqual(std.http.Status.ok, list_one.status);
    try std.testing.expect(std.mem.indexOf(u8, list_one.body, item_name) != null);

    // A status only this project defines reaches its render.
    const archived = try dev.request(.POST, "/archive", "{\"id\":\"" ++ item_id ++ "\"}");
    try std.testing.expectEqual(std.http.Status.ok, archived.status);
    try std.testing.expect(std.mem.indexOf(u8, archived.body, "status=archived") != null);

    dev.stop();

    // Both writes are in the log under the numbers the project's
    // registry gave them, each with its one SQL statement.
    const create_item = try registry_value(shell, project, "create_item");
    const archive_item = try registry_value(shell, project, "archive_item");
    assert(create_item != archive_item);
    try std.testing.expectEqual(@as(u32, 1), try wal_entries_count(shell, project, create_item));
    try std.testing.expectEqual(@as(u32, 1), try wal_entries_count(shell, project, archive_item));
}

test "scaffolded project: dev reloads an edited handler and rebuilds for a new operation" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try DevServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    const list_before = try dev.request(.GET, "/", null);
    try std.testing.expect(std.mem.indexOf(u8, list_before.body, "No items yet") != null);

    // A handler's body lives in the sidecar: the sidecar is restarted
    // and the same server goes on serving. A request served between
    // the two sidecar processes is also what once crashed the server.
    const list_source = try dir.readFileAlloc(
        shell.arena.allocator(),
        "src/list_items.ts",
        64 * 1024,
    );
    const list_edited = try std.mem.replaceOwned(
        u8,
        shell.arena.allocator(),
        list_source,
        "No items yet",
        "Nothing here yet",
    );
    assert(!std.mem.eql(u8, list_source, list_edited));
    try dir.writeFile(.{ .sub_path = "src/list_items.ts", .data = list_edited });
    // Ask nothing until the new sidecar process has been reading the
    // shared memory for a while. That is what a person does (edit,
    // then reload the page), and it is the order that crashed the
    // server: the new process found the last request still in its
    // slot and answered it a second time.
    try dev.wait_until_log_count("[shm] polling started", 2);
    std.time.sleep(sidecar_settle_ms * std.time.ns_per_ms);
    try dev.wait_until_body(.GET, "/", "Nothing here yet");

    // A new operation is compiled into the server: the server is
    // rebuilt and both are restarted, on the same port.
    try dir.writeFile(.{ .sub_path = "src/ping.ts", .data = ping_source });
    try dev.wait_until_body(.GET, "/ping", "pong");
    try dev.wait_until_body(.GET, "/", "Nothing here yet");

    // The server that is running is the rebuilt one, and nothing in
    // the log says a server died on the way.
    const log_text = try dev.log_read();
    try std.testing.expect(std.mem.indexOf(u8, log_text, "server rebuilt") != null);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "panic") == null);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "[server]  exited") == null);
}

test "scaffolded project: the CLI passes the server's commands on to the built server" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    // `schema` is a command of the project's server, which the CLI
    // does not hold. Before a build there is no server to pass it to,
    // and the CLI says so instead of calling it an unknown command.
    const schema_command = "{cli} schema --db=forwarded.db apply schema.sql";
    const unbuilt = try shell.exec_raw(schema_command, .{ .cli = cli_exe });
    try std.testing.expect(unbuilt.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), unbuilt.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, unbuilt.stderr, "tiger-web build") != null);
    try std.testing.expectError(error.FileNotFound, shell.cwd.access("forwarded.db", .{}));

    try shell.exec("{cli} build src/", .{ .cli = cli_exe });

    // After it, the same command line is the server's: its output and
    // its exit code, and the database it made.
    const built = try shell.exec_raw(schema_command, .{ .cli = cli_exe });
    try std.testing.expect(built.term == .Exited);
    try std.testing.expectEqual(@as(u8, 0), built.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, built.stdout, "schema applied") != null);
    try shell.cwd.access("forwarded.db", .{});

    // A command that is neither's is still refused.
    const unknown = try shell.exec_raw("{cli} serve", .{ .cli = cli_exe });
    try std.testing.expect(unknown.term == .Exited);
    try std.testing.expect(unknown.term.Exited != 0);
}

/// Scaffold a project in a fresh directory and install its
/// dependencies. Returns the absolute path.
fn project_scaffold(shell: *Shell) ![]const u8 {
    var random_bytes: [4]u8 = undefined;
    std.crypto.random.bytes(&random_bytes);
    const random_suffix: [8]u8 = std.fmt.bytesToHex(random_bytes, .lower);

    try std.fs.cwd().makePath("./.zig-cache/tmp");
    const tmp = try std.fs.cwd().realpathAlloc(shell.arena.allocator(), "./.zig-cache/tmp");
    const project = try shell.fmt("{s}/project-{s}", .{ tmp, &random_suffix });

    try shell.exec("{cli} new --ts {project}", .{ .cli = cli_exe, .project = project });

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/archive_item.ts", .data = archive_item_source });

    try shell.pushd(project);
    defer shell.popd();

    try shell.exec("npm install --no-audit --no-fund", .{});
    return project;
}

/// Where the CLI under test keeps the framework source and what the
/// compiler has built. Not removed afterwards: the next run then
/// compiles only what changed.
fn toolchain_cache(shell: *Shell) ![]const u8 {
    try std.fs.cwd().makePath("./.zig-cache/tmp/tigerweb-cache");
    return std.fs.cwd().realpathAlloc(shell.arena.allocator(), "./.zig-cache/tmp/tigerweb-cache");
}

const Response = struct {
    status: std.http.Status,
    body: []const u8,
};

/// `tiger-web dev` running in the project directory, output in `dev.log`.
const DevServer = struct {
    shell: *Shell,
    project: []const u8,
    child: ?std.process.Child,
    port: u16,

    fn start(shell: *Shell, project: []const u8) !DevServer {
        // `exec` so the child's pid is the CLI's, and SIGTERM reaches
        // its own shutdown path (which stops the sidecar's process
        // group). Output goes to a file, not a pipe: nothing here
        // drains a pipe while the server runs.
        var child = std.process.Child.init(&.{
            "sh",
            "-c",
            "TIGERWEB_ZIG=\"$1\" TIGERWEB_CACHE=\"$2\" exec \"$0\" dev --port=0 src/ >dev.log 2>&1",
            cli_exe,
            zig_exe,
            try toolchain_cache(shell),
        }, shell.arena.allocator());
        child.cwd = project;
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Ignore;
        try child.spawn();

        var dev = DevServer{ .shell = shell, .project = project, .child = child, .port = 0 };
        errdefer dev.stop();

        dev.port = try dev.read_port();
        assert(dev.port != 0);
        return dev;
    }

    /// Idempotent: the test stops the server before reading the WAL and
    /// the `defer` stops it again.
    fn stop(dev: *DevServer) void {
        if (dev.child) |*child| {
            std.posix.kill(child.id, std.posix.SIG.TERM) catch {};
            _ = child.wait() catch {};
            dev.child = null;
        }
    }

    fn log_read(dev: *const DevServer) ![]const u8 {
        const path = try dev.shell.fmt("{s}/dev.log", .{dev.project});
        return std.fs.cwd().readFileAlloc(dev.shell.arena.allocator(), path, dev_log_size_max);
    }

    fn log_print(dev: *const DevServer) void {
        const text = dev.log_read() catch return;
        std.debug.print("\n--- dev.log ---\n{s}\n--- end dev.log ---\n", .{text});
    }

    /// Wait until the log holds `text` at least `count` times.
    fn wait_until_log_count(dev: *const DevServer, text: []const u8, count: u32) !void {
        assert(text.len > 0);
        assert(count > 0);
        for (0..ready_poll_count_max) |_| {
            const log_text = dev.log_read() catch "";
            if (std.mem.count(u8, log_text, text) >= count) return;
            std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
        }
        std.debug.print("\nthe log never held \"{s}\" {d} times\n", .{ text, count });
        dev.log_print();
        return error.DevLogNeverHeld;
    }

    /// The CLI prints `http://localhost:<port>` once the server
    /// listens.
    fn read_port(dev: *const DevServer) !u16 {
        const marker = "http://localhost:";
        for (0..ready_poll_count_max) |_| {
            const text = dev.log_read() catch "";
            if (std.mem.indexOf(u8, text, marker)) |index| {
                const digits_start = index + marker.len;
                var digits_end = digits_start;
                while (digits_end < text.len and std.ascii.isDigit(text[digits_end])) {
                    digits_end += 1;
                }
                // The line may be half written: wait for what follows
                // the port.
                if (digits_end < text.len and digits_end > digits_start) {
                    return std.fmt.parseInt(u16, text[digits_start..digits_end], 10);
                }
            }
            std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
        }
        dev.log_print();
        return error.DevServerNeverListened;
    }

    /// The server answers 503 until a sidecar has paired with it.
    fn wait_until_serving(dev: *const DevServer) !void {
        var status_last: ?std.http.Status = null;
        for (0..ready_poll_count_max) |_| {
            if (dev.request(.GET, "/", null)) |response| {
                status_last = response.status;
                if (response.status == .ok) return;
            } else |_| {}
            std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
        }
        std.debug.print("\nlast status from GET /: {?}\n", .{status_last});
        dev.log_print();
        return error.ProjectNeverServed;
    }

    /// A reload takes the sidecar away for a moment (503) and a rebuild
    /// takes the server away (connection refused): poll until the
    /// request is answered 200 with `expected` in its body.
    fn wait_until_body(
        dev: *const DevServer,
        method: std.http.Method,
        path: []const u8,
        expected: []const u8,
    ) !void {
        assert(expected.len > 0);
        var status_last: ?std.http.Status = null;
        for (0..ready_poll_count_max) |_| {
            if (dev.request(method, path, null)) |response| {
                status_last = response.status;
                if (response.status == .ok and
                    std.mem.indexOf(u8, response.body, expected) != null) return;
            } else |_| {}
            std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
        }
        std.debug.print("\nlast status from {s}: {?}, never held \"{s}\"\n", .{
            path,
            status_last,
            expected,
        });
        dev.log_print();
        return error.ProjectNeverServedExpected;
    }

    fn request(
        dev: *const DevServer,
        method: std.http.Method,
        path: []const u8,
        payload: ?[]const u8,
    ) !Response {
        assert(dev.port != 0);
        assert(path.len > 0);
        assert(path[0] == '/');
        const arena = dev.shell.arena.allocator();

        var client = std.http.Client{ .allocator = arena };
        defer client.deinit();

        const url = try dev.shell.fmt("http://127.0.0.1:{d}{s}", .{ dev.port, path });
        var body = std.ArrayList(u8).init(arena);
        const result = try client.fetch(.{
            .location = .{ .url = url },
            .method = method,
            .payload = payload,
            .response_storage = .{ .dynamic = &body },
        });
        return .{ .status = result.status, .body = body.items };
    }
};

/// The number the project's registry assigned to an operation.
fn registry_value(shell: *Shell, project: []const u8, operation: []const u8) !u8 {
    const arena = shell.arena.allocator();
    const path = try shell.fmt("{s}/tigerweb/operations.json", .{project});
    const text = try std.fs.cwd().readFileAlloc(arena, path, 64 * 1024);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const value = parsed.object.get(operation) orelse return error.OperationNotInRegistry;
    return std.math.cast(u8, value.integer) orelse error.OperationValueOutOfRange;
}

/// How many WAL entries record `operation` with exactly one SQL write.
fn wal_entries_count(shell: *Shell, project: []const u8, operation: u8) !u32 {
    assert(operation != 0); // 0 is the root entry.
    const path = try shell.fmt("{s}/tiger_web.wal", .{project});
    const bytes = try std.fs.cwd().readFileAlloc(shell.arena.allocator(), path, wal_size_max);

    var count: u32 = 0;
    var offset: usize = 0;
    while (offset + @sizeOf(EntryHeader) <= bytes.len) {
        const header = std.mem.bytesToValue(
            EntryHeader,
            bytes[offset..][0..@sizeOf(EntryHeader)],
        );
        if (header.entry_len < @sizeOf(EntryHeader)) return error.WalEntryCorrupt;
        if (offset + header.entry_len > bytes.len) return error.WalEntryTruncated;
        if (header.operation == operation and header.write_count == 1) count += 1;
        offset += header.entry_len;
    }
    if (offset != bytes.len) return error.WalTrailingBytes;
    return count;
}
