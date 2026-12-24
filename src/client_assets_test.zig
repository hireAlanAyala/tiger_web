//! The tests of a project's own files (`client_assets.zig`): every rule
//! and every refusal, the markup's through the client's build
//! (`client_build.zig`), which finds the literals. Each example of
//! `build_diagnostic_examples_assets.zig` is built and must be refused
//! with its kind at its place.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const stdx = @import("stdx");

const client_assets = @import("client_assets.zig");
const client_build = @import("client_build.zig");
const client_engine_check = @import("client_engine_check.zig");
const diagnostic = @import("build_diagnostic.zig");
const examples = @import("build_diagnostic_examples.zig");
const examples_assets = @import("build_diagnostic_examples_assets.zig");
const files = @import("framework/files.zig");

const Asset = client_assets.Asset;
const Kind = diagnostic.Kind;

fn asset(name: []const u8, bytes: []const u8) Asset {
    return .{ .name = name, .bytes = bytes, .size = bytes.len };
}

const Project = struct {
    table: client_assets.Table,
    refusals: []const client_assets.Refusal,

    fn find(project: *const Project, name: []const u8) *const client_assets.Built {
        return &project.table.built[project.table.find(name).?];
    }
};

fn project_build(arena: std.mem.Allocator, assets: []const Asset) !Project {
    var refusals = std.ArrayList(client_assets.Refusal).init(arena);
    const table = try client_assets.build(arena, assets, &refusals);
    return .{ .table = table, .refusals = refusals.items };
}

/// The copy of a handler file `source` in a project with `table`, and
/// the build's errors.
const Page = struct { output: client_build.Output, list: diagnostic.List };

fn page_build(
    arena: std.mem.Allocator,
    table: *const client_assets.Table,
    source: []const u8,
) !Page {
    var page: Page = .{ .output = undefined, .list = .{} };
    page.output = try client_build.build(arena, &page.list, .{
        .files = &.{.{ .path = "src/page.ts", .content = source }},
        .sources = &.{0},
        .operations = &.{},
        .renders = &.{},
        .development = false,
        .assets = table,
    });
    return page;
}

const png = "\x89PNG\r\n\x1a\n";

test "client_assets: an address is the path, the digest of the bytes, the extension" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const project = try project_build(arena, &.{
        asset("img/logo.png", png),
        asset("app.css", "body { margin: 0 }\n"),
        asset("vendor/chart.min.js", "var chart;\n"),
    });
    try testing.expectEqual(@as(usize, 0), project.refusals.len);
    // Sorted by name.
    try testing.expectEqualStrings("app.css", project.table.built[0].name);
    try testing.expectEqualStrings("img/logo.png", project.table.built[1].name);

    const logo = project.find("img/logo.png");
    const digest = files.digest_of(png);
    try testing.expectEqual(digest, logo.digest);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "/assets/img/logo.{s}.png", .{files.digest_hex(digest)}),
        logo.address,
    );
    try testing.expectEqualStrings("image/png", logo.content_type);
    try testing.expectEqualStrings(png, logo.bytes);

    // The digest goes before the last extension.
    const chart = project.find("vendor/chart.min.js");
    try testing.expect(std.mem.startsWith(u8, chart.address, "/assets/vendor/chart.min."));
    try testing.expect(std.mem.endsWith(u8, chart.address, ".js"));
    try testing.expectEqualStrings("text/javascript; charset=utf-8", chart.content_type);
    try testing.expectEqualStrings(
        "text/css; charset=utf-8",
        project.find("app.css").content_type,
    );

    // What the server's own check of the table holds every file to.
    for (project.table.built) |file| {
        try testing.expect(!file.refused);
        try testing.expectEqual(files.digest_of(file.bytes), file.digest);
        for (file.address) |char| try testing.expect(files.path_char(char));
    }

    try testing.expect(client_assets.hidden(".DS_Store"));
    try testing.expect(client_assets.hidden("img/.gitkeep"));
    try testing.expect(client_assets.hidden(".cache/logo.png"));
    try testing.expect(!client_assets.hidden("img/logo.min.png"));
}

test "client_assets: a stylesheet's url() and @import are rewritten, the rest left" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const sheet =
        \\@import "base.css";
        \\@import url(/assets/css/base.css) screen;
        \\@IMPORT 'base.css';
        \\/* url(missing.png) and @import "missing.css" in a comment */
        \\@font-face { src: url(../fonts/inter.woff2) format("woff2"),
        \\  URL( "../fonts/inter.woff2#iefix" ); }
        \\.a { background: url('/assets/img/logo.png') no-repeat, url(./../img/logo.png); }
        \\.b { background: url(https://cdn.example/assets/img/logo.png); }
        \\.c { background: url(//cdn.example/logo.png), url(/static/logo.png); }
        \\.d { background: url(data:image/png;base64,AAAA); filter: url(#blur); }
        \\.e { content: "url(missing.png)"; background: url(); }
        \\.f { my-url(missing.png): 0; content: "https://cdn.example/assets/x.png" }
        \\@import"base.css";
        \\.g { background: image-set("../img/logo.png" 1x, url(../img/logo.png) 2x,
        \\  "../img/logo.png" type("image/png") 3x); }
        \\.h { background: -webkit-image-set('/assets/img/logo.png' 1x) }
        \\@font-face { src: src("../fonts/inter.woff2"), Url(../fonts/inter.woff2) }
        \\.i { mask: url(../img/logo.png#a?b); } /* /assets/img/gone.png */
        \\@namespace svg url(http://www.w3.org/2000/svg);
        \\
    ;
    const project = try project_build(arena, &.{
        asset("css/site.css", sheet),
        asset("css/base.css", "body { margin: 0 }\n"),
        asset("fonts/inter.woff2", "wOF2 font"),
        asset("img/logo.png", png),
    });
    try testing.expectEqual(@as(usize, 0), project.refusals.len);
    const base = project.find("css/base.css").address;
    const font = project.find("fonts/inter.woff2").address;
    const logo = project.find("img/logo.png").address;
    const expected = try std.fmt.allocPrint(arena,
        \\@import "{[base]s}";
        \\@import url({[base]s}) screen;
        \\@IMPORT '{[base]s}';
        \\/* url(missing.png) and @import "missing.css" in a comment */
        \\@font-face {{ src: url({[font]s}) format("woff2"),
        \\  URL( "{[font]s}#iefix" ); }}
        \\.a {{ background: url('{[logo]s}') no-repeat, url({[logo]s}); }}
        \\.b {{ background: url(https://cdn.example/assets/img/logo.png); }}
        \\.c {{ background: url(//cdn.example/logo.png), url(/static/logo.png); }}
        \\.d {{ background: url(data:image/png;base64,AAAA); filter: url(#blur); }}
        \\.e {{ content: "url(missing.png)"; background: url(); }}
        \\.f {{ my-url(missing.png): 0; content: "https://cdn.example/assets/x.png" }}
        \\@import"{[base]s}";
        \\.g {{ background: image-set("{[logo]s}" 1x, url({[logo]s}) 2x,
        \\  "{[logo]s}" type("image/png") 3x); }}
        \\.h {{ background: -webkit-image-set('{[logo]s}' 1x) }}
        \\@font-face {{ src: src("{[font]s}"), Url({[font]s}) }}
        \\.i {{ mask: url({[logo]s}#a?b); }} /* /assets/img/gone.png */
        \\@namespace svg url(http://www.w3.org/2000/svg);
        \\
    , .{ .base = base, .font = font, .logo = logo });
    const site = project.find("css/site.css");
    try testing.expectEqualStrings(expected, site.bytes);
    // Its digest is of the bytes served.
    try testing.expectEqual(files.digest_of(expected), site.digest);
    try testing.expect(std.mem.indexOf(u8, site.address, &files.digest_hex(site.digest)) != null);
    // A file that names nothing is served as it is.
    try testing.expectEqualStrings("body { margin: 0 }\n", project.find("css/base.css").bytes);
}

test "client_assets: digests leaves first; a changed byte changes every address above it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var addresses: [2][4][]const u8 = undefined;
    for ([_][]const u8{ "wOF2 font", "wOF2 fonT" }, &addresses) |font, *found| {
        const project = try project_build(arena, &.{
            // In the order of their names the outermost is first: the
            // table's order is not the order the digests are made in.
            asset("a.css", "@import \"b/type.css\";\n"),
            asset("b/type.css", "@font-face { src: url(../c/inter.woff2); }\n"),
            asset("c/inter.woff2", font),
            asset("d.png", png),
        });
        try testing.expectEqual(@as(usize, 0), project.refusals.len);
        for (found, project.table.built) |*address, file| address.* = file.address;
        // Each stylesheet holds the address of what it names.
        const outer = project.find("a.css");
        const inner = project.find("b/type.css");
        const leaf = project.find("c/inter.woff2");
        try testing.expect(std.mem.indexOf(u8, inner.bytes, leaf.address) != null);
        try testing.expect(std.mem.indexOf(u8, outer.bytes, inner.address) != null);
        try testing.expectEqual(files.digest_of(font), leaf.digest);
    }
    // The font's byte changed: its address, the address of the
    // stylesheet that names it, and of the one that imports that.
    try testing.expect(!std.mem.eql(u8, addresses[0][2], addresses[1][2]));
    try testing.expect(!std.mem.eql(u8, addresses[0][1], addresses[1][1]));
    try testing.expect(!std.mem.eql(u8, addresses[0][0], addresses[1][0]));
    // A file that names none of them keeps its address.
    try testing.expectEqualStrings(addresses[0][3], addresses[1][3]);
}

test "client_assets: a stylesheet's refusals, each at the URL" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const sheet =
        \\.a { background: url(img/gone.png), url(/assets/logo.png?v=2),
        \\  url(../logo.png), url(/assets/Logo.png#x), url(logo.png) }
        \\.b { background: url(\2e\2e/logo.png), url("\2f assets/logo.png") }
        \\.c { background: url(/ASSETS/logo.png), url("/x/../assets/logo.png") }
        \\.d { background: url(http:/assets/logo.png), url(" logo.png") }
        \\.e { background: url(%2e%2e/logo.png), url(/assets/lo go.png) }
        \\.f { content: "/assets/logo.png"; --image: /assets/logo.png; }
        \\.g { content: 'see /Assets/logo.png'; background: url(/assets\/logo.png) }
        \\.h { background: image-set("gone.png" 1x) } @import"gone.css";
        \\
    ;
    const project = try project_build(arena, &.{
        asset("css/site.css", sheet),
        asset("css/logo.png", png),
        asset("logo.png", png),
    });
    const Want = struct { kind: Kind, at: []const u8, name: ?[]const u8 = null };
    const expected = [_]Want{
        .{ .kind = .asset_not_found, .at = "img/gone.png" },
        .{ .kind = .asset_path_query, .at = "/assets/logo.png?v=2" },
        .{ .kind = .asset_not_found, .at = "/assets/Logo.png#x" },
        // Written with an escape: read as CSS reads it, and refused.
        .{ .kind = .asset_path_escaped, .at = "url(\\2e\\2e/logo.png)", .name = "../logo.png" },
        .{
            .kind = .asset_path_escaped,
            .at = "\"\\2f assets/logo.png\"",
            .name = "/assets/logo.png",
        },
        // In another case; through a `..`; as `http:/`; with a space.
        .{ .kind = .asset_not_found, .at = "/ASSETS/logo.png" },
        .{ .kind = .asset_path_escaped, .at = "/x/../assets/logo.png" },
        .{ .kind = .asset_path_escaped, .at = "http:/assets/logo.png" },
        .{ .kind = .asset_path_escaped, .at = " logo.png" },
        .{ .kind = .asset_path_escaped, .at = "%2e%2e/logo.png" },
        // No URL to CSS, and no reference: left, and said.
        .{ .kind = .asset_path_left, .at = "url(/assets/lo go.png)" },
        .{ .kind = .asset_path_left, .at = "\"/assets/logo.png\"" },
        .{ .kind = .asset_path_left, .at = "/assets/" },
        .{ .kind = .asset_path_left, .at = "'see /Assets/logo.png'" },
        .{
            .kind = .asset_path_escaped,
            .at = "url(/assets\\/logo.png)",
            .name = "/assets/logo.png",
        },
        .{ .kind = .asset_not_found, .at = "gone.png" },
        .{ .kind = .asset_not_found, .at = "gone.css" },
    };
    for (project.refusals) |refusal| {
        errdefer std.debug.print("{s}: {s}\n", .{ @tagName(refusal.kind), refusal.name });
        try testing.expect(refusal.end > refusal.start);
    }
    try testing.expectEqual(expected.len, project.refusals.len);
    for (expected, project.refusals) |want, refusal| {
        errdefer std.debug.print("{s}: {s}\n", .{ @tagName(want.kind), want.at });
        try testing.expectEqual(want.kind, refusal.kind);
        try testing.expectEqualStrings(want.at, sheet[refusal.start..refusal.end]);
        try testing.expectEqualStrings(want.name orelse want.at, refusal.name);
        try testing.expectEqualStrings(
            "css/site.css",
            project.table.built[refusal.asset].name,
        );
    }
    try testing.expect(project.find("css/site.css").refused);
    try testing.expect(!project.find("logo.png").refused);

    // A path may climb to `assets/` itself and no further.
    const outside = try project_build(arena, &.{
        asset(
            "css/deep/site.css",
            "a { background: url(../../logo.png), url(../../../logo.png) }\n",
        ),
        asset("logo.png", png),
    });
    try testing.expectEqual(@as(usize, 1), outside.refusals.len);
    try testing.expectEqual(Kind.asset_url_outside, outside.refusals[0].kind);
    try testing.expectEqualStrings("../../../logo.png", outside.refusals[0].name);
}

test "client_assets: the files' size together is of the bytes served" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    // A stylesheet's addresses are longer than the paths it wrote: the
    // files as read are the most the server takes, to the byte, and
    // the files as served are past it.
    const rule = "a{b:url(p.png)}";
    const rules = 60_000;
    const sheet = try arena.alloc(u8, rule.len * rules);
    for (0..rules) |index| {
        stdx.copy_disjoint(.exact, u8, sheet[index * rule.len ..][0..rule.len], rule);
    }
    const blob = try arena.alloc(u8, files.file_size_max);
    @memset(blob, 0xFF);
    const rest = files.files_size_max - 3 * blob.len - sheet.len - png.len;
    const assets = [_]Asset{
        asset("1.jpg", blob),
        asset("2.jpg", blob),
        asset("3.jpg", blob),
        asset("4.jpg", blob[0..rest]),
        asset("p.png", png),
        asset("site.css", sheet),
    };
    var read: usize = 0;
    for (assets) |file| read += file.bytes.len;
    try testing.expectEqual(@as(usize, files.files_size_max), read);

    const project = try project_build(arena, &assets);
    try testing.expectEqual(@as(usize, 1), project.refusals.len);
    const refusal = project.refusals[0];
    try testing.expectEqual(Kind.assets_too_large, refusal.kind);
    try testing.expectEqualStrings("site.css", project.table.built[refusal.asset].name);
    var served: usize = 0;
    for (project.table.built) |file| served += file.bytes.len;
    try testing.expect(served > files.files_size_max);
    try testing.expect(project.find("site.css").bytes.len <= files.file_size_max);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{d}", .{served}), refusal.name);

    // One rule fewer in all, and one byte fewer: built.
    const fits = [_]Asset{
        asset("1.jpg", blob),
        asset("2.jpg", blob),
        asset("3.jpg", blob[0 .. blob.len - (served - files.files_size_max)]),
        asset("4.jpg", blob[0..rest]),
        asset("p.png", png),
        asset("site.css", sheet),
    };
    const built = try project_build(arena, &fits);
    try testing.expectEqual(@as(usize, 0), built.refusals.len);
    var total: usize = 0;
    for (built.table.built) |file| total += file.bytes.len;
    try testing.expectEqual(@as(usize, files.files_size_max), total);
}

test "client_assets: a circle of stylesheets is refused once, and a file that imports itself" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const project = try project_build(arena, &.{
        asset("a.css", "@import \"b.css\";\n"),
        asset("b.css", "@import \"c.css\";\n"),
        asset("c.css", "@import \"a.css\";\n@import \"d.css\";\n"),
        asset("d.css", "body { margin: 0 }\n"),
        asset("e.css", "@import \"a.css\";\n"),
    });
    try testing.expectEqual(@as(usize, 1), project.refusals.len);
    const refusal = project.refusals[0];
    try testing.expectEqual(Kind.asset_cycle, refusal.kind);
    try testing.expectEqualStrings("a.css -> b.css -> c.css -> a.css", refusal.name);
    try testing.expectEqualStrings("c.css", project.table.built[refusal.asset].name);
    try testing.expectEqualStrings("a.css", "@import \"a.css\";"[refusal.start..refusal.end]);
    for ([_][]const u8{ "a.css", "b.css", "c.css" }) |name| {
        try testing.expect(project.find(name).refused);
    }
    try testing.expect(!project.find("d.css").refused);

    const own = try project_build(arena, &.{asset("a.css", "@import \"a.css\";\n")});
    try testing.expectEqual(@as(usize, 1), own.refusals.len);
    try testing.expectEqual(Kind.asset_cycle, own.refusals[0].kind);
    try testing.expectEqualStrings("a.css -> a.css", own.refusals[0].name);
}

test "client_assets: markup's plain paths are rewritten in attributes' values, and only there" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const project = try project_build(arena, &.{
        asset("app.css", "body { margin: 0 }\n"),
        asset("img/logo.png", png),
        asset("img/logo@2x.webp", "RIFF"),
    });
    // `@` is no character of an address.
    try testing.expectEqual(@as(usize, 1), project.refusals.len);
    try testing.expectEqual(Kind.asset_name_refused, project.refusals[0].kind);
    const css = project.find("app.css").address;
    const logo = project.find("img/logo.png").address;

    const source =
        \\export function render(ctx) {
        \\  const base = "https://cdn.example";
        \\  const sheet = ctx.dark ? "/assets/app.css" : `/assets/app.css`;
        \\  const raw = String.raw`/assets/img/logo.png#top`;
        \\  return `<html><head><link rel="stylesheet" href="/assets/app.css">
        \\<link rel=icon href=/assets/img/logo.png><link rel="stylesheet" href="${sheet}">
        \\<style>@import"/assets/app.css"; .a { background: image-set("/assets/img/logo.png" 1x) }
        \\/* /assets/gone.css */</style></head><body>
        \\<img src='/assets/img/logo.png#top?x' alt="/assets/img/logo.png is the logo">
        \\<img srcset="/assets/img/logo.png 1x,/assets/img/logo.png 2x,
        \\  /assets/img/logo.png 3x" src=" /assets/img/logo.png">
        \\<p>The stylesheet is /assets/app.css.</p><!-- /assets/gone.css -->
        \\<textarea>/assets/gone.css</textarea>
        \\<a href="https://cdn.example/assets/app.css">elsewhere</a>
        \\<a href="${base}${ctx.path}" class="${ctx.dark ? "dark" : "light"}">joined</a>
        \\<a href="/static/assets/app.css" data-next="x:/assets/app.css">other</a>
        \\<div style="color: ${ctx.color}; background: url(/assets/img/logo.png)"></div>
        \\<div style="background: url(&quot;/assets/img/logo.png&quot;) no-repeat"></div>
        \\</body></html>`;
        \\}
        \\const rows = db.query("select * from files where path = '/assets/gone.css'");
        \\
    ;
    const page = try page_build(arena, &project.table, source);
    for (page.list.errors_slice()) |found| {
        std.debug.print("{s}: {s}\n", .{ @tagName(found.kind), found.name.slice() });
    }
    try testing.expectEqual(@as(u32, 0), page.list.errors_total);
    // No client syntax: no engine.
    try testing.expect(page.output.engine == null);
    const expected = try std.fmt.allocPrint(arena,
        \\export function render(ctx) {{
        \\  const base = "https://cdn.example";
        \\  const sheet = ctx.dark ? "{[css]s}" : `{[css]s}`;
        \\  const raw = String.raw`{[logo]s}#top`;
        \\  return `<html><head><link rel="stylesheet" href="{[css]s}">
        \\<link rel=icon href={[logo]s}><link rel="stylesheet" href="${{sheet}}">
        \\<style>@import"{[css]s}"; .a {{ background: image-set("{[logo]s}" 1x) }}
        \\/* /assets/gone.css */</style></head><body>
        \\<img src='{[logo]s}#top?x' alt="{[logo]s} is the logo">
        \\<img srcset="{[logo]s} 1x,{[logo]s} 2x,
        \\  {[logo]s} 3x" src=" {[logo]s}">
        \\<p>The stylesheet is /assets/app.css.</p><!-- /assets/gone.css -->
        \\<textarea>/assets/gone.css</textarea>
        \\<a href="https://cdn.example/assets/app.css">elsewhere</a>
        \\<a href="${{base}}${{ctx.path}}" class="${{ctx.dark ? "dark" : "light"}}">joined</a>
        \\<a href="/static/assets/app.css" data-next="x:/assets/app.css">other</a>
        \\<div style="color: ${{ctx.color}}; background: url({[logo]s})"></div>
        \\<div style="background: url(&quot;{[logo]s}&quot;) no-repeat"></div>
        \\</body></html>`;
        \\}}
        \\const rows = db.query("select * from files where path = '/assets/gone.css'");
        \\
    , .{ .css = css, .logo = logo });
    try testing.expectEqualStrings(expected, page.output.copies[0]);

    // A file that names no file of the project's is copied as it is.
    const plain = "export const page = `<p>/assets/app.css</p>`;\n";
    const untouched = try page_build(arena, &project.table, plain);
    try testing.expectEqualStrings(plain, untouched.output.copies[0]);

    // Beside the client's syntax: both are rewritten, and an attribute
    // the client's build rewrites whole is the client's.
    const client = "export const page = `<html><head><link href=\"/assets/app.css\"></head>" ++
        "<script type=\"kissly\">sig n = 1;</script>" ++
        "<img src=\"/assets/img/logo.png\" title=\"{{n}}\" " ++
        "onclick=\"n = ( 1 / assets / 2 )\"><p>{{n + 1}}</p></html>`;\n";
    const both = try page_build(arena, &project.table, client);
    for (both.list.errors_slice()) |found| {
        std.debug.print("{s}: {s}\n", .{ @tagName(found.kind), found.name.slice() });
    }
    try testing.expectEqual(@as(u32, 0), both.list.errors_total);
    try testing.expect(both.output.engine != null);
    const copy = both.output.copies[0];
    try testing.expect(std.mem.indexOf(u8, copy, css) != null);
    try testing.expect(std.mem.indexOf(u8, copy, logo) != null);
    try testing.expect(std.mem.indexOf(u8, copy, "<script src=/kissly-") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, copy, css));
}

test "client_assets: a literal's refusals, each at the path: none is left" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const project = try project_build(arena, &.{asset("img/logo.png", png)});
    const Case = struct { kind: Kind, source: []const u8, at: []const u8 };
    const cases = [_]Case{
        .{
            .kind = .asset_path_query,
            .source = "`<img src=\"/assets/img/logo.png?v=1#x\">`",
            .at = "/assets/img/logo.png?v=1#x",
        },
        .{
            .kind = .asset_not_found,
            .source = "`<img srcset=\"/assets/img/logo.png 1x, /assets/img/logo2.png#f 2x\">`",
            .at = "/assets/img/logo2.png",
        },
        .{ .kind = .asset_not_found, .source = "`<link href=\"/assets/\">`", .at = "/assets/" },
        // A path's end is the value's, white space, or a `srcset`'s
        // comma: what adjoins it is the path's, and no such file is.
        .{
            .kind = .asset_not_found,
            .source = "`<a href=\"/assets/img/logo.png,x\">`",
            .at = "/assets/img/logo.png,x",
        },
        .{
            .kind = .asset_not_found,
            .source = "`<img srcset=\"/assets/img/logo.png,/assets/img/logo.png 2x\">`",
            .at = "/assets/img/logo.png,/assets/img/logo.png",
        },
        // In another case.
        .{
            .kind = .asset_not_found,
            .source = "`<img src=\"/ASSETS/img/logo.png\">`",
            .at = "/ASSETS/img/logo.png",
        },
        // A hole in the path, after it, before it.
        .{
            .kind = .asset_path_built,
            .source = "`<img src=\"/assets/img/${ctx.name}.png\">`",
            .at = "/assets/img/${ctx.name}.png",
        },
        .{
            .kind = .asset_path_built,
            .source = "`<img src=\"/assets/img/logo.png${ctx.cut}\">`",
            .at = "/assets/img/logo.png${ctx.cut}",
        },
        .{
            .kind = .asset_path_built,
            .source = "`<a href=\"/assets/img/logo.png,${\"x\"}\">`",
            .at = "/assets/img/logo.png,${\"x\"}",
        },
        .{
            .kind = .asset_path_built,
            .source = "`<a href=\"${base}/assets/img/logo.png\">`",
            .at = "${base}/assets/img/logo.png",
        },
        .{
            .kind = .asset_path_built,
            .source = "`<div style=\"background: url(/assets/img/${ctx.name}.png)\">`",
            .at = "/assets/img/${ctx.name}.png",
        },
        // A string that is a part of a path.
        .{ .kind = .asset_path_built, .source = "\"/assets/\" + name", .at = "/assets/" },
        .{ .kind = .asset_path_built, .source = "'/assets/img/' + name", .at = "/assets/img/" },
        .{
            .kind = .asset_path_built,
            .source = "`/assets/img/${name}.png`",
            .at = "/assets/img/${name}.png",
        },
        // Read by the browser as a path of `assets/`, and not written
        // as one: a character reference, a `..`, a `\`, a line's end.
        .{
            .kind = .asset_path_escaped,
            .source = "`<img src=\"&#47;assets/img/logo.png\">`",
            .at = "&#47;assets/img/logo.png",
        },
        .{
            .kind = .asset_path_escaped,
            .source = "`<img src=\"/assets&sol;img/logo.png\">`",
            .at = "/assets&sol;img/logo.png",
        },
        .{
            .kind = .asset_path_escaped,
            .source = "`<img src=\"/x/../assets/img/logo.png\">`",
            .at = "/x/../assets/img/logo.png",
        },
        .{
            .kind = .asset_path_escaped,
            .source = "`<img src=\"\\\\assets/img/logo.png\">`",
            .at = "\\\\assets/img/logo.png",
        },
        .{
            .kind = .asset_path_escaped,
            .source = "`<img src=\"/ass\nets/img/logo.png\">`",
            .at = "/ass\nets/img/logo.png",
        },
        .{
            .kind = .asset_path_escaped,
            .source = "`<style>a { background: url(\\\\2f assets/img/logo.png) }</style>`",
            .at = "url(\\\\2f assets/img/logo.png)",
        },
        .{
            .kind = .asset_path_escaped,
            .source = "`<p style=\"background: url(/assets/img&#47;logo.png)\">`",
            .at = "/assets/img&#47;logo.png",
        },
        // Where the build rewrites none.
        .{
            .kind = .asset_path_left,
            .source = "`<meta http-equiv=\"refresh\" content=\"0; url=/assets/img/logo.png\">`",
            .at = "/assets/img/logo.png",
        },
        .{
            .kind = .asset_path_left,
            .source = "`<p style=\"content: '/assets/img/logo.png'\">`",
            .at = "'/assets/img/logo.png'",
        },
        .{
            .kind = .asset_path_left,
            .source = "`<style>a { --image: /assets/img/logo.png }</style>`",
            .at = "/assets/",
        },
        .{
            .kind = .asset_path_left,
            .source = "\"see /assets/img/logo.png\"",
            .at = "/assets/img/logo.png",
        },
        .{
            .kind = .asset_path_left,
            .source = "css`a { background: url(/assets/img/logo.png) }`",
            .at = "/assets/img/logo.png",
        },
        .{
            .kind = .asset_path_left,
            .source = "\"background: url('/assets/img/logo.png')\"",
            .at = "/assets/img/logo.png",
        },
        // Code.
        .{
            .kind = .asset_path_in_code,
            .source = "`<img onclick=\"this.src = '/assets/img/logo.png'\">`",
            .at = "/assets/img/logo.png",
        },
        .{
            .kind = .asset_path_in_code,
            .source = "`<img onclick=\"this.src = '&#47;assets/img/logo.png'\">`",
            .at = "&#47;assets/img/logo.png",
        },
        .{
            .kind = .asset_path_in_code,
            .source = "`<p title=\"{{ '/assets/img/logo.png' }}\"></p>`",
            .at = "/assets/img/logo.png",
        },
        .{
            .kind = .asset_path_in_code,
            .source = "`<script>fetch(\"/assets/img/logo.png\")</script>`",
            .at = "/assets/img/logo.png",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.source});
        const source = try std.fmt.allocPrint(
            arena,
            "export const page = (ctx, base, name, css) => {s};\n",
            .{case.source},
        );
        const page = try page_build(arena, &project.table, source);
        var count: u32 = 0;
        for (page.list.errors_slice()) |found| {
            errdefer std.debug.print("{s}: {s}\n", .{ @tagName(found.kind), found.name.slice() });
            if (!std.mem.startsWith(u8, @tagName(found.kind), "asset_")) continue;
            count += 1;
            try testing.expectEqual(case.kind, found.kind);
            try testing.expectEqualStrings(case.at, source[found.span.start..found.span.end]);
            try testing.expectEqualStrings(case.at, found.name.slice());
        }
        try testing.expectEqual(@as(u32, 1), count);
        // Refused, and so not served: no copy holds the plain path as
        // an address a browser would ask for.
        try testing.expect(page.list.errors_total >= 1);
    }

    // The code of `js()`.
    const code = "export const page = () => `<p>${js(\"x.src = '/assets/img/logo.png'\")}</p>`;\n";
    const scripted = try page_build(arena, &project.table, code);
    var in_code: u32 = 0;
    for (scripted.list.errors_slice()) |found| {
        if (found.kind == .asset_path_in_code) in_code += 1;
    }
    try testing.expectEqual(@as(u32, 1), in_code);
}

/// The files an example of `kind` is built with: those every example's
/// project has, and the ones that make its mistake.
fn example_assets(arena: std.mem.Allocator, kind: Kind) ![]const Asset {
    var assets = std.ArrayList(Asset).init(arena);
    for (examples_assets.beside) |file| try assets.append(asset(file.name, file.bytes));
    const example = examples.example_of(kind);
    const own = std.mem.startsWith(u8, example.path, "assets/");
    const name = if (own) example.path["assets/".len..] else "";
    switch (kind) {
        .asset_not_found,
        .asset_path_query,
        .asset_path_built,
        .asset_path_in_code,
        => assert(!own),
        .asset_url_outside,
        .asset_path_escaped,
        .asset_path_left,
        => try assets.append(asset(name, example.source)),
        .asset_cycle => {
            const base = examples_assets.cycle_base;
            try assets.append(asset(base.name, base.bytes));
            try assets.append(asset(name, example.source));
        },
        .asset_extension_unknown, .asset_name_refused => try assets.append(asset(name, png)),
        .asset_name_too_long => try assets.append(asset(name, "<svg/>")),
        .asset_too_large => try assets.append(.{
            .name = name,
            .bytes = "",
            .size = examples_assets.too_large_size,
        }),
        .assets_too_large => {
            const photo = try arena.alloc(u8, examples_assets.photo_size);
            @memset(photo, 0xFF);
            for (1..examples_assets.photos_count + 1) |number| {
                const photo_name = try std.fmt.allocPrint(arena, "photos/{d}.jpg", .{number});
                try assets.append(asset(photo_name, photo));
            }
        },
        .assets_too_many => {
            for (0..files.files_max - examples_assets.beside.len) |number| {
                const tile = try std.fmt.allocPrint(arena, "tiles/{d:0>4}.png", .{number});
                try assets.append(asset(tile, png));
            }
        },
        .asset_unreadable => try assets.append(.{
            .name = name,
            .bytes = "",
            .size = 0,
            .unreadable = example.name,
        }),
        .asset_not_file => try assets.append(.{
            .name = name,
            .bytes = "",
            .size = 0,
            .other = true,
        }),
        else => unreachable,
    }
    return assets.items;
}

test "client_assets: every example is refused by the build, with its kind at its place" {
    var count: u32 = 0;
    for (std.enums.values(Kind)) |kind| {
        const example = examples_assets.example(kind) orelse continue;
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        if (kind == .engine_file_refused) {
            // The other file the server serves: its example is refused
            // by the parser the build asks, at its place, in its words.
            const checked = try client_engine_check.check(arena, example.source);
            const span = examples.span_find(example.source, example.at, example.after);
            const found = client_engine_check.span_of(example.source, checked.refused);
            try testing.expectEqual(span.start, found.start);
            try testing.expectEqual(span.end, found.end);
            try testing.expectEqualStrings(example.name, checked.refused.message);
            continue;
        }
        // Of a directory: the build's reading of a real one says it
        // (`annotation_files.zig`'s tests).
        switch (kind) {
            .assets_not_directory,
            .asset_directory_too_deep,
            .assets_too_many_directories,
            .assets_too_many_entries,
            => continue,
            else => {},
        }
        count += 1;
        const project = try project_build(arena, try example_assets(arena, kind));
        errdefer std.debug.print("example: {s}\n", .{@tagName(kind)});
        if (!std.mem.startsWith(u8, example.path, "assets/")) {
            try testing.expectEqual(@as(usize, 0), project.refusals.len);
            const page = try page_build(arena, &project.table, example.source);
            try testing.expectEqual(@as(u32, 1), page.list.errors_total);
            const found = page.list.errors_slice()[0];
            const span = examples.span_find(example.source, example.at, example.after);
            try testing.expectEqual(kind, found.kind);
            try testing.expectEqual(span.start, found.span.start);
            try testing.expectEqual(span.end, found.span.end);
            try testing.expectEqualStrings(example.name, found.name.slice());
            continue;
        }
        try testing.expectEqual(@as(usize, 1), project.refusals.len);
        const refusal = project.refusals[0];
        try testing.expectEqual(kind, refusal.kind);
        try testing.expectEqualStrings(
            example.path["assets/".len..],
            project.table.built[refusal.asset].name,
        );
        try testing.expectEqualStrings(example.name, refusal.name);
        if (example.at.len == 0) {
            // Of the file itself: nothing of it is shown.
            try testing.expectEqual(@as(u32, 0), refusal.start);
            try testing.expectEqual(@as(u32, 0), refusal.end);
        } else {
            const span = examples.span_find(example.source, example.at, example.after);
            try testing.expectEqual(span.start, refusal.start);
            try testing.expectEqual(span.end, refusal.end);
        }
    }
    // Every kind of a project's files has an example.
    try testing.expectEqual(@as(u32, 16), count);
}
