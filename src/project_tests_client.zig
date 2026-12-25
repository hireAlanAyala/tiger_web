//! Project tests: a page that writes the client's syntax, end to end.
//!
//! `dev` builds the project, copies the handlers to `tigerweb/run/` with
//! their pages rewritten, and runs the copy: the page the server sends
//! has the build's markers where the developer wrote a handler and a
//! `{{ }}`, and the engine's script after `<head>`; the developer's file
//! is left as written. Replay runs the same copy (the generated module
//! imports it), so a recorded call replays the same. An edit under `dev`
//! is rewritten again.
//!
//! And one page end to end (`docs/plans/client-travel.md`), on the built
//! server with the real sidecar: a read whose page has a signals script,
//! a handler and two `{{ }}`, and the write it calls. First by plain
//! HTTP: the document (the markers, the appended answer script, the
//! policy header, the engine's script element), the engine's file at the
//! address the page names (its digest the address's, its bytes what
//! `packages/client/bundle.js` joins from the same table), the engine's
//! call and its `kissly` event. Then the same page in a real browser
//! (`packages/client/test/project_page.js`): no browser is a failure.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const paths = @import("framework/testing/paths.zig");
const builtin = @import("builtin");
const assert = std.debug.assert;
const project_tests = @import("project_tests.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;
const cli_exe = project_tests.cli_exe;
const zig_exe = project_tests.zig_exe;

const counter_source =
    \\import type {
    \\  RouteRequest, RouteResult, HandleContext, RenderContext, Page,
    \\} from "tigerweb-node";
    \\
    \\// [route] .show_counter
    \\// match GET /counter
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return { id: "0".repeat(32), data: {} };
    \\}
    \\
    \\// [prefetch] .show_counter
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .show_counter
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .show_counter
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html(`<html><head><title>Counter</title></head><body>
    \\<script type="kissly">sig count = 0;
    \\function more() { count++; }</script>
    \\<button onclick="more()">Clicked {{count}} times</button>
    \\</body></html>`);
    \\}
    \\
;

test "scaffolded project: a page of the client's runs from the rewritten copy, and replays" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/counter.ts", .data = counter_source });

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const page = try dev.request(.GET, "/counter", null);
    const holds = [_][]const u8{
        "<head><script src=/kissly-",
        "<button data-k-h-click=\"0\">Clicked <!--k:0-->0<!--/k--> times</button>",
        // The signals script is the table's; the page keeps its place.
        "<script type=application/json data-k-s=0>[",
    };
    for (holds) |text| {
        try std.testing.expect(std.mem.indexOf(u8, page.body, text) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, page.body, "onclick=") == null);
    try std.testing.expect(std.mem.indexOf(u8, page.body, "{{") == null);
    try std.testing.expect(std.mem.indexOf(u8, page.body, "sig count") == null);

    // The developer's file is as written; the copy runs.
    const source = try dir.readFileAlloc(shell.arena.allocator(), "src/counter.ts", 1 << 20);
    try std.testing.expectEqualStrings(counter_source, source);
    const copy = try dir.readFileAlloc(
        shell.arena.allocator(),
        "tigerweb/run/src/counter.ts",
        1 << 20,
    );
    try std.testing.expectEqual(
        std.mem.count(u8, counter_source, "\n"),
        std.mem.count(u8, copy, "\n"),
    );
    const generated = try dir.readFileAlloc(
        shell.arena.allocator(),
        "tigerweb/handlers.generated.ts",
        1 << 20,
    );
    try std.testing.expect(std.mem.indexOf(u8, generated, "\"./run/src/counter.ts\"") != null);
    const client = try dir.readFileAlloc(
        shell.arena.allocator(),
        "tigerweb/project.generated.js",
        1 << 20,
    );
    try std.testing.expect(std.mem.indexOf(u8, client, "\nconst development = true\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, client, "$kf.more()") != null);

    const show_counter = try project_tests.registry_value(shell, project, "show_counter");
    const recorded = try project_tests.record_newest(shell, project, show_counter, .request, true);

    // An edit is rewritten again.
    try project_tests.handler_edit(shell, dir, "src/counter.ts", "Clicked ", "Pressed ");
    // Until the new process answers: before the server has its READY a
    // request is answered with the failure page, no CALL sent and no
    // record made, and the old process is gone, so the newest record of
    // the page is the new code's.
    try dev.wait_until_body(
        .GET,
        "/counter",
        "<button data-k-h-click=\"0\">Pressed <!--k:0-->0<!--/k--> times</button>",
    );
    const edited_record = try project_tests.record_newest(
        shell,
        project,
        show_counter,
        .request,
        true,
    );
    dev.stop();

    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    // Replay runs the copy: the record of the page as it is now replays
    // the same, and the one before the edit shows the edit.
    {
        const replay = try shell.exec_raw("{cli} replay tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{edited_record.reference}),
        });
        try project_tests.replay_expect(replay, 0, &.{
            "same: the answer is the recorded one, byte for byte (",
        }, &.{});
    }
    {
        const replay = try shell.exec_raw("{cli} replay tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{recorded.reference}),
        });
        try project_tests.replay_expect(replay, 1, &.{"(changed)\n"}, &.{});
    }
}

/// A page whose handler tree-sitter reads as code and a browser refuses.
const unparsed_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\
    \\// [route] .show_unparsed
    \\// match GET /unparsed
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return { id: "0".repeat(32), data: {} };
    \\}
    \\
    \\// [prefetch] .show_unparsed
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .show_unparsed
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .show_unparsed
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html(`<html><head></head><body><button onclick="/x/a.txt">x</button></body></html>`);
    \\}
    \\
;

const tally_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "tigerweb-node";
    \\import { esc, value } from "tigerweb-node";
    \\
    \\const hex32 = /^[0-9a-f]{32}$/;
    \\
    \\// [route] .show_tally
    \\// match GET /tally
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return {};
    \\}
    \\
    \\// [prefetch] .show_tally
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return { tally: db.query("SELECT count(*) AS total FROM items") };
    \\}
    \\
    \\// [handle] .show_tally
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .show_tally
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  const total = Number(ctx.prefetched.tally.total);
    \\  page.html(`<!DOCTYPE html><html><head><title>Tally</title>
    \\<link rel="stylesheet" href="/assets/site.css"></head><body>
    \\<script type="kissly">sig total = ${value(total)};
    \\sig state = "idle";
    \\async function add(name) {
    \\  state = "sending";
    \\  await action.add_tally(null, { id: crypto.randomUUID().replaceAll("-", ""), name });
    \\  state = "answered";
    \\}</script>
    \\<p id="last">Nothing added yet.</p>
    \\<ul id="log">${total === 0 ? `<li id="hint">Nothing yet</li>` : ""}</ul>
    \\<button id="add" onclick="add('pear')">Add ({{total}} so far, {{state}})</button>
    \\<button id="quiet" onclick="/*
    \\export const evil = 1 */ void 0">Quiet</button>
    \\<img id="mark" src="/assets/mark.svg" alt="">
    \\</body></html>`);
    \\}
    \\
    \\// [route] .add_tally
    \\// match POST /tally/add
    \\export function add_route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  const name = String(parsed.name || "");
    \\  const id = String(parsed.id || "");
    \\  if (!name || !hex32.test(id)) return null;
    \\  return { id, data: { name } };
    \\}
    \\
    \\// [prefetch] .add_tally
    \\export function add_prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return { tally: db.query("SELECT count(*) AS total FROM items") };
    \\}
    \\
    \\// [handle] .add_tally
    \\export function add_handle(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("INSERT INTO items (id, name) VALUES (?1, ?2)", ctx.id, ctx.data.name)
    \\    .expectRows(1);
    \\  return "ok";
    \\}
    \\
    \\// [render] .add_tally
    \\export function add_render(ctx: RenderContext, page: Page): void {
    \\  const total = Number(ctx.prefetched.tally.total);
    \\  page.html(`<p id="last">Added ${esc(ctx.data.name)}.</p>`);
    \\  page.html(`<li>${esc(ctx.data.name)}</li>`, { append: "#log" });
    \\  if (total === 0) page.remove("#hint");
    \\  page.sig({ total: total + 1 });
    \\}
    \\
;

/// A response as the server sent it: its headers, and its body by its
/// stated length, or up to the server's close when it states none (an
/// event stream).
pub const Exchange = struct {
    head: []const u8,
    body: []const u8,

    pub fn header(response: Exchange, comptime name: []const u8) ?[]const u8 {
        const start = (std.mem.indexOf(u8, response.head, "\r\n" ++ name ++ ": ") orelse
            return null) + name.len + 4;
        const end = std.mem.indexOfScalarPos(u8, response.head, start, '\r').?;
        return response.head[start..end];
    }
};

const exchange_size_max = 1024 * 1024;

pub fn http_exchange(shell: *Shell, port: u16, request: []const u8) !Exchange {
    assert(port != 0);
    const socket = try std.net.tcpConnectToAddress(
        std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port),
    );
    defer socket.close();

    // A response that does not come fails the test; it does not hang it.
    const timeout: std.posix.timeval = .{ .sec = 20, .usec = 0 };
    try std.posix.setsockopt(
        socket.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&timeout),
    );
    try socket.writeAll(request);
    const buffer = try shell.arena.allocator().alloc(u8, exchange_size_max);
    var received: usize = 0;
    var wanted: usize = buffer.len;
    var head_end: usize = 0;
    while (received < wanted) {
        const count = try socket.read(buffer[received..wanted]);
        if (count == 0) break;
        received += count;
        if (head_end != 0) continue;
        head_end = (std.mem.indexOf(u8, buffer[0..received], "\r\n\r\n") orelse continue) + 4;
        const response: Exchange = .{ .head = buffer[0..head_end], .body = "" };
        if (std.mem.startsWith(u8, request, "HEAD ")) {
            wanted = head_end;
        } else if (response.header("Content-Length")) |length| {
            wanted = head_end + try std.fmt.parseInt(usize, length, 10);
        }
        if (wanted > buffer.len) return error.TestUnexpectedResult;
    }
    if (head_end == 0 or received == buffer.len) return error.TestUnexpectedResult;
    return .{ .head = buffer[0..head_end], .body = buffer[head_end..received] };
}

fn expect_holds(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("not found: {s}\nin: {s}\n", .{ part, text });
    return error.TestExpectedEqual;
}

/// The page's own files: a stylesheet that names a font, and an image
/// that holds a script, which runs nowhere (in an `<img>` none does;
/// opened as a document, the file's own policy stops it).
const tally_stylesheet =
    \\@font-face { font-family: "Mark"; src: url(mark.ttf); }
    \\#last { font-family: "Mark", sans-serif; color: rgb(1, 2, 3); }
    \\
;
const tally_image =
    \\<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16">
    \\<rect width="16" height="16" fill="green"/>
    \\<script>document.documentElement.setAttribute("data-ran", "1");</script>
    \\</svg>
    \\
;

/// A font of this machine, for the browser to load through the
/// stylesheet: any TrueType file a page may serve. A machine with a
/// browser has one; without one the test fails, saying where it looked.
fn font_find(arena: std.mem.Allocator) ![]const u8 {
    const fonts = "/usr/share/fonts";
    var dir = std.fs.openDirAbsolute(fonts, .{ .iterate = true }) catch |err| {
        std.debug.print("no font: {s} cannot be opened ({s})\n", .{ fonts, @errorName(err) });
        return error.TestExpectedEqual;
    };
    defer dir.close();

    var walker = try dir.walk(arena);
    defer walker.deinit();

    while (try walker.next()) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".ttf")) continue;
        const stat = entry.dir.statFile(entry.basename) catch continue;
        if (stat.size > 1024 * 1024) continue;
        return entry.dir.readFileAlloc(arena, entry.basename, 1024 * 1024);
    }
    std.debug.print("no font: no .ttf file of at most 1 MiB under {s}\n", .{fonts});
    return error.TestExpectedEqual;
}

test "scaffolded project: one page of the client's end to end, by HTTP and in a browser" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/tally.ts", .data = tally_source });
    try dir.makePath("assets");
    try dir.writeFile(.{ .sub_path = "assets/site.css", .data = tally_stylesheet });
    try dir.writeFile(.{ .sub_path = "assets/mark.svg", .data = tally_image });
    try dir.writeFile(.{
        .sub_path = "assets/mark.ttf",
        .data = try font_find(shell.arena.allocator()),
    });

    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    {
        try shell.pushd(project);
        defer shell.popd();

        // Code the build's reader takes and a browser does not (a
        // regular expression with flags it has not): the file that
        // would be served is parsed, whole, and the build stops there.
        try dir.writeFile(.{ .sub_path = "src/unparsed.ts", .data = unparsed_source });
        const refused = try shell.exec_raw("{cli} build src/", .{ .cli = cli_exe });
        try std.testing.expect(refused.term == .Exited);
        try std.testing.expectEqual(@as(u8, 1), refused.term.Exited);
        // Said at the handler's piece it is in, not against the file.
        try expect_holds(refused.stderr, "error[client_code_refused_by_browser]");
        try expect_holds(refused.stderr, "--> src/unparsed.ts:");
        try expect_holds(refused.stderr, "Invalid regular expression flags");
        try expect_holds(refused.stderr, "/x/a.txt");
        try dir.deleteFile("src/unparsed.ts");

        try shell.exec("{cli} build src/", .{ .cli = cli_exe });
        try shell.exec("{cli} schema --db=built.db apply schema.sql", .{ .cli = cli_exe });
    }
    const arena = shell.arena.allocator();

    // The engine's file as the build wrote it: the bytes
    // `packages/client/bundle.js` joins from the same table in node,
    // which the engine's own tests run on.
    const engine = try dir.readFileAlloc(arena, "tigerweb/kissly.generated.js", 1 << 20);
    try shell.exec("node packages/client/bundle.js {table} {output}", .{
        .table = try shell.fmt("{s}/tigerweb/project.generated.js", .{project}),
        .output = try shell.fmt("{s}/bundled.js", .{project}),
    });
    const bundled = try dir.readFileAlloc(arena, "bundled.js", 1 << 20);
    try std.testing.expect(std.mem.eql(u8, engine, bundled));
    // A handler's comment holds a line of module syntax: it is in the
    // file as written, and the table's scope returns the table's names
    // and nothing a project wrote.
    try expect_holds(engine, "/*\nexport const evil = 1 */ void 0");
    try expect_holds(
        engine,
        "\nreturn { development, routes, codes, handlers, texts, attrs, scripts };\n})();\n",
    );
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, engine, "evil"));

    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(engine, &hash, .{});
    const build = std.fmt.bytesToHex(hash[0..16].*, .lower);
    const address = try shell.fmt("/kissly-{s}.js", .{&build});

    var socket_path_buf: [paths.path_max]u8 = undefined;
    const socket_path = paths.temporary(&socket_path_buf, "web_page", ".sock");
    defer std.fs.cwd().deleteFile(socket_path) catch {};

    var server = try ProjectServer.start_built(shell, project, socket_path, 0);
    defer server.stop();

    const port = server.port;
    defer paths.shared_memory_remove(port);

    try server.wait_until_body(.GET, "/tally", "Nothing added yet.");

    // The document: the build's markers where the handler and the
    // bindings were written, the engine's script element at the address
    // of its digest, the policy, and the answer script after the page.
    const page = try http_exchange(
        shell,
        port,
        "GET /tally HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
    );
    try std.testing.expectEqualStrings(
        "script-src 'self'; object-src 'none'; base-uri 'none'",
        page.header("Content-Security-Policy").?,
    );
    try expect_holds(
        page.body,
        try shell.fmt("<head><script src={s}></script><title>", .{address}),
    );
    // The signals script left the page for the table: the page holds
    // its number and the server's values, and none of its code.
    try expect_holds(page.body, "<script type=application/json data-k-s=0>[0]</script>");
    try std.testing.expect(std.mem.indexOf(u8, page.body, "sig total") == null);
    try expect_holds(
        page.body,
        "<button id=\"add\" data-k-h-click=\"0\">Add (<!--k:0--><!--/k--> " ++
            "so far, <!--k:1-->idle<!--/k-->)</button>",
    );
    try expect_holds(page.body, try shell.fmt(
        "</body></html><script type=\"kissly-answer\">\nat {s} ",
        .{&build},
    ));
    try std.testing.expect(std.mem.endsWith(u8, page.body, "\n</script>"));
    try std.testing.expect(std.mem.indexOf(u8, page.body, "onclick=") == null);
    try std.testing.expect(std.mem.indexOf(u8, page.body, "{{") == null);

    // The engine's file, at the address the page names: the bytes the
    // address's digest is of, cached for good, nobody's.
    const file = try http_exchange(shell, port, try shell.fmt(
        "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        .{address},
    ));
    try std.testing.expect(std.mem.startsWith(u8, file.head, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.eql(u8, engine, file.body));
    try std.testing.expectEqualStrings(
        "text/javascript; charset=utf-8",
        file.header("Content-Type").?,
    );
    try std.testing.expectEqualStrings(
        "public, max-age=31536000, immutable",
        file.header("Cache-Control").?,
    );
    try std.testing.expectEqualStrings(
        try shell.fmt("{d}", .{engine.len}),
        file.header("Content-Length").?,
    );
    try std.testing.expect(file.header("Set-Cookie") == null);

    const head = try http_exchange(shell, port, try shell.fmt(
        "HEAD {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        .{address},
    ));
    try std.testing.expectEqualStrings(
        try shell.fmt("{d}", .{engine.len}),
        head.header("Content-Length").?,
    );
    try std.testing.expectEqual(@as(usize, 0), head.body.len);

    // Another build's address is no file's: what any unmapped address
    // gets.
    const other = try http_exchange(
        shell,
        port,
        "GET /kissly-00000000000000000000000000000000.js HTTP/1.1\r\n" ++
            "Host: 127.0.0.1\r\nConnection: close\r\n\r\n",
    );
    try std.testing.expectEqualStrings("text/plain", other.header("Content-Type").?);
    try std.testing.expect(other.header("Cache-Control") == null);

    // The engine's call, as the engine sends it: one `kissly` event,
    // stamped with the build, the render's pieces in the order it wrote
    // them: its markup, a placement, a removal and its signals.
    const body = "{\"id\":\"" ++ "a" ** 32 ++ "\",\"name\":\"pear\"}";
    const call_format = "POST /tally/add HTTP/1.1\r\nHost: 127.0.0.1\r\n" ++
        "Content-Type: application/json\r\nContent-Length: {d}\r\n" ++
        "Kissly-Request: 0123456789abcdef0123456789abcdef {d}\r\nKissly-Build: {s}\r\n" ++
        "Connection: close\r\n\r\n{s}";
    const call = try http_exchange(shell, port, try shell.fmt(call_format, .{
        body.len, 1, &build, body,
    }));
    try std.testing.expectEqualStrings("text/event-stream", call.header("Content-Type").?);
    try expect_holds(call.body, try shell.fmt("event: kissly\ndata: at {s} ", .{&build}));
    try expect_holds(call.body, "\ndata: html <p id=\"last\">Added pear.</p>\n" ++
        "data: append #log\ndata: + <li>pear</li>\n" ++
        "data: remove #hint\n" ++
        "data: signals {\"total\":1}\n\n");

    // A page of another build is told so, and nothing is written.
    const stale_body = "{\"id\":\"" ++ "b" ** 32 ++ "\",\"name\":\"plum\"}";
    const stale = try http_exchange(shell, port, try shell.fmt(call_format, .{
        stale_body.len, 2, "0" ** 32, stale_body,
    }));
    try expect_holds(stale.body, "This page is out of date.");
    try server.wait_until_body(.GET, "/tally", "data-k-s=0>[1]</script>");

    // The same page in a real browser, against this server.
    try shell.exec("node packages/client/test/project_page.js {base}", .{
        .base = try shell.fmt("http://127.0.0.1:{d}", .{port}),
    });
    try server.wait_until_body(.GET, "/tally", "data-k-s=0>[3]</script>");
}
