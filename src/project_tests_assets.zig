//! Project tests: a project's own files, end to end
//! (`docs/plans/client-travel.md`, section 4).
//!
//! A scaffolded project is given an `assets/` directory, a stylesheet
//! that names a font by a relative path, and a page that names the
//! stylesheet by its plain path. Built and run with the real sidecar:
//! the page names the stylesheet at its address, the stylesheet served
//! there names the font at its, each address holds the digest of the
//! bytes served at it, and the plain path is no address. A byte of the
//! font changed and the project built again: the font, the stylesheet
//! and the page all name new addresses, and the old ones are gone. A
//! server whose bytes of a file changed after the build does not start.
//! `assets` that is a link, a file the build may not read, and a file
//! the server has no content type for each stop the build, by name.
//!
//! The project writes none of the client's syntax: it has no engine and
//! its pages are answered as before, but for the rewritten paths.
//!
//! Imported by `project_tests.zig`: it uses its helpers, and so is in
//! its binary.

const std = @import("std");
const paths = @import("framework/testing/paths.zig");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const project_tests_client = @import("project_tests_client.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;
const cli_exe = project_tests.cli_exe;
const zig_exe = project_tests.zig_exe;
const http_exchange = project_tests_client.http_exchange;

const styled_source =
    \\import type { RouteRequest, RouteResult, HandleContext, RenderContext, Page } from "tigerweb-node";
    \\
    \\// [route] .show_styled
    \\// match GET /styled
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return { id: "0".repeat(32), data: {} };
    \\}
    \\
    \\// [prefetch] .show_styled
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .show_styled
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .show_styled
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html(`<html><head><link rel="stylesheet" href="/assets/css/site.css"></head>
    \\<body><p>Styled.</p></body></html>`);
    \\}
    \\
;

const stylesheet =
    \\@font-face {
    \\  font-family: "Page";
    \\  src: url(../fonts/page.woff2) format("woff2");
    \\}
    \\body { font-family: "Page", sans-serif; }
    \\
;

/// The first 16 bytes of SHA-256, as an address holds them.
fn digest_hex(bytes: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash[0..16].*, .lower);
}

/// The text between `before` and `after` in `text`, once.
fn between(text: []const u8, before: []const u8, after: []const u8) ![]const u8 {
    const start = (std.mem.indexOf(u8, text, before) orelse return error.TestExpectedEqual) +
        before.len;
    const end = std.mem.indexOfPos(u8, text, start, after) orelse return error.TestExpectedEqual;
    return text[start..end];
}

fn get(shell: *Shell, port: u16, path: []const u8) !project_tests_client.Exchange {
    return http_exchange(shell, port, try shell.fmt(
        "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        .{path},
    ));
}

/// What the project serves: the stylesheet's address as the page names
/// it and the font's as the stylesheet names it, each checked against
/// the bytes served there.
const Served = struct { stylesheet: []const u8, font: []const u8 };

fn served_check(shell: *Shell, port: u16, font_bytes: []const u8) !Served {
    const page = try get(shell, port, "/styled");
    // No engine: the project writes none of the client's syntax.
    try std.testing.expect(page.header("Content-Security-Policy") == null);
    try std.testing.expect(std.mem.indexOf(u8, page.body, "kissly") == null);
    const sheet_path = try between(page.body, "<link rel=\"stylesheet\" href=\"", "\">");
    try std.testing.expect(std.mem.startsWith(u8, sheet_path, "/assets/css/site."));
    try std.testing.expect(std.mem.endsWith(u8, sheet_path, ".css"));

    const sheet = try get(shell, port, sheet_path);
    try std.testing.expectEqualStrings("text/css; charset=utf-8", sheet.header("Content-Type").?);
    try std.testing.expectEqualStrings(
        "public, max-age=31536000, immutable",
        sheet.header("Cache-Control").?,
    );
    try std.testing.expect(sheet.header("Set-Cookie") == null);
    // What a file is, and that it is never a document of the site's.
    try std.testing.expectEqualStrings("nosniff", sheet.header("X-Content-Type-Options").?);
    try std.testing.expectEqualStrings("sandbox", sheet.header("Content-Security-Policy").?);
    try std.testing.expectEqualStrings(
        try shell.fmt("/assets/css/site.{s}.css", .{&digest_hex(sheet.body)}),
        sheet_path,
    );

    // The stylesheet as served names the font at its address; the rest
    // of it is as written.
    const font_path = try between(sheet.body, "src: url(", ") format(\"woff2\");");
    try std.testing.expectEqualStrings(
        try shell.fmt("/assets/fonts/page.{s}.woff2", .{&digest_hex(font_bytes)}),
        font_path,
    );
    const expected = try std.mem.replaceOwned(
        u8,
        shell.arena.allocator(),
        stylesheet,
        "../fonts/page.woff2",
        font_path,
    );
    try std.testing.expectEqualStrings(expected, sheet.body);

    const font = try get(shell, port, font_path);
    try std.testing.expectEqualStrings("font/woff2", font.header("Content-Type").?);
    try std.testing.expect(std.mem.eql(u8, font_bytes, font.body));

    // The plain paths are no addresses.
    for ([_][]const u8{ "/assets/css/site.css", "/assets/fonts/page.woff2" }) |plain| {
        const unmapped = try get(shell, port, plain);
        try std.testing.expectEqualStrings("text/plain", unmapped.header("Content-Type").?);
        try std.testing.expect(unmapped.header("Cache-Control") == null);
    }
    return .{ .stylesheet = sheet_path, .font = font_path };
}

test "scaffolded project: its assets/ files are served at the addresses of their digests" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    // A font is any bytes here: the server reads none of them.
    var font_bytes: [70_001]u8 = undefined;
    for (&font_bytes, 0..) |*byte, index| byte.* = @truncate(index *% 31 +% (index >> 8));
    try dir.makePath("assets/css");
    try dir.makePath("assets/fonts");
    try dir.writeFile(.{ .sub_path = "assets/css/site.css", .data = stylesheet });
    try dir.writeFile(.{ .sub_path = "assets/fonts/page.woff2", .data = &font_bytes });
    // Not a project's file: passed over.
    try dir.writeFile(.{ .sub_path = "assets/.DS_Store", .data = "\x00\x01" });
    try dir.writeFile(.{ .sub_path = "src/styled.ts", .data = styled_source });

    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    {
        try shell.pushd(project);
        defer shell.popd();

        try shell.exec("{cli} build src/", .{ .cli = cli_exe });
        try shell.exec("{cli} schema --db=built.db apply schema.sql", .{ .cli = cli_exe });
    }
    // The developer's files are as written; the copy that runs holds
    // the address, and there is no engine's file.
    const source = try dir.readFileAlloc(shell.arena.allocator(), "src/styled.ts", 1 << 20);
    try std.testing.expectEqualStrings(styled_source, source);
    const kept = try dir.readFileAlloc(shell.arena.allocator(), "assets/css/site.css", 1 << 20);
    try std.testing.expectEqualStrings(stylesheet, kept);
    try std.testing.expectError(
        error.FileNotFound,
        dir.access("tigerweb/kissly.generated.js", .{}),
    );
    try std.testing.expectError(error.FileNotFound, dir.access("tigerweb/assets/.DS_Store", .{}));

    var socket_path_buf: [paths.path_max]u8 = undefined;
    const socket_path = paths.temporary(&socket_path_buf, "web_assets", ".sock");
    defer std.fs.cwd().deleteFile(socket_path) catch {};

    const first = first: {
        var server = try ProjectServer.start_built(shell, project, socket_path, 0);
        defer server.stop();
        defer paths.shared_memory_remove(server.port);

        try server.wait_until_body(.GET, "/styled", "Styled.");
        break :first try served_check(shell, server.port, &font_bytes);
    };

    // One byte of the font changes: its address, the stylesheet's, which
    // holds it, and the page's link, which holds the stylesheet's.
    font_bytes[font_bytes.len / 2] ^= 0x01;
    try dir.writeFile(.{ .sub_path = "assets/fonts/page.woff2", .data = &font_bytes });
    {
        try shell.pushd(project);
        defer shell.popd();

        try shell.exec("{cli} build src/", .{ .cli = cli_exe });
    }
    {
        var server = try ProjectServer.start_built(shell, project, socket_path, 0);
        defer server.stop();
        defer paths.shared_memory_remove(server.port);

        try server.wait_until_body(.GET, "/styled", "Styled.");
        const second = try served_check(shell, server.port, &font_bytes);
        try std.testing.expect(!std.mem.eql(u8, first.font, second.font));
        try std.testing.expect(!std.mem.eql(u8, first.stylesheet, second.stylesheet));
        // The addresses of the build before are no file's now.
        for ([_][]const u8{ first.font, first.stylesheet }) |old| {
            const gone = try get(shell, server.port, old);
            try std.testing.expectEqualStrings("text/plain", gone.header("Content-Type").?);
        }
    }

    // The server's own bytes changed after the build (a disk's fault, a
    // binary patched): the file is no longer the one its address was
    // made from, and the server does not start.
    {
        const arena = shell.arena.allocator();
        const binary = try dir.readFileAlloc(arena, "tigerweb/bin/tiger-web", 1 << 30);
        const marker = "body { font-family: \"Page\", sans-serif; }";
        const at = std.mem.indexOf(u8, binary, marker) orelse return error.TestExpectedEqual;
        binary[at + "body { font-family: \"".len] = 'Q';
        try dir.writeFile(.{ .sub_path = "tampered", .data = binary, .flags = .{ .mode = 0o755 } });

        try shell.pushd(project);
        defer shell.popd();

        // A server that started would run until the time is up (124).
        const start = try shell.exec_raw("timeout 20 ./tampered start --port=0 --db=built.db", .{});
        try std.testing.expect(start.term == .Exited);
        try std.testing.expect(start.term.Exited != 0);
        try std.testing.expect(start.term.Exited != 124);
        for ([_][]const u8{
            "/assets/css/site.",
            "the file compiled into this server is not the one the build made that address from",
        }) |text| {
            if (std.mem.indexOf(u8, start.stderr, text) != null) continue;
            std.debug.print("not found: {s}\nin: {s}\n", .{ text, start.stderr });
            return error.TestExpectedEqual;
        }
    }

    // `assets` that is a link is not followed, and a file the build may
    // not read is not left out: each is a refusal the build says, with
    // no trace of the program's own.
    {
        try shell.pushd(project);
        defer shell.popd();

        try dir.rename("assets", "kept");
        try dir.symLink("kept", "assets", .{ .is_directory = true });
        const linked = try shell.exec_raw("{cli} build src/", .{ .cli = cli_exe });
        try dir.deleteFile("assets");
        try dir.rename("kept", "assets");
        try std.posix.fchmodat(dir.fd, "assets/css/site.css", 0, 0);
        const locked = try shell.exec_raw("{cli} build src/", .{ .cli = cli_exe });
        try std.posix.fchmodat(dir.fd, "assets/css/site.css", 0o644, 0);
        const Want = struct { build: std.process.Child.RunResult, texts: []const []const u8 };
        for ([_]Want{
            .{ .build = linked, .texts = &.{ "error[assets_not_directory]", "--> assets:1:1" } },
            .{ .build = locked, .texts = &.{
                "error[asset_unreadable]",
                "--> assets/css/site.css:1:1",
                "AccessDenied",
            } },
        }) |want| {
            try std.testing.expect(want.build.term == .Exited);
            try std.testing.expectEqual(@as(u8, 1), want.build.term.Exited);
            try std.testing.expect(std.mem.indexOf(u8, want.build.stderr, ".zig:") == null);
            for (want.texts) |text| {
                if (std.mem.indexOf(u8, want.build.stderr, text) != null) continue;
                std.debug.print("not found: {s}\nin: {s}\n", .{ text, want.build.stderr });
                return error.TestExpectedEqual;
            }
        }
    }

    // A file the server has no content type for stops the build, by its
    // name, with the extensions it takes.
    try dir.writeFile(.{ .sub_path = "assets/logo.bmp", .data = "BM" });
    {
        try shell.pushd(project);
        defer shell.popd();

        const build = try shell.exec_raw("{cli} build src/", .{ .cli = cli_exe });
        try std.testing.expect(build.term == .Exited);
        try std.testing.expect(build.term.Exited != 0);
        for ([_][]const u8{
            "error[asset_extension_unknown]",
            "--> assets/logo.bmp:1:1",
            "its extension is .bmp",
            "woff2",
        }) |text| {
            if (std.mem.indexOf(u8, build.stderr, text) != null) continue;
            std.debug.print("not found: {s}\nin: {s}\n", .{ text, build.stderr });
            return error.TestExpectedEqual;
        }
    }
}
