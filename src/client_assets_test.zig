//! The tests of a project's own files (`client_assets.zig`): every rule
//! and every refusal, the markup's through the client's build
//! (`client_build.zig`), which finds the literals. Each example of
//! `build_diagnostic_examples_assets.zig` is built and must be refused
//! with its kind at its place.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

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
        \\.f { background: url(lo\67o.png); my-url(missing.png): 0 }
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
        \\.f {{ background: url(lo\67o.png); my-url(missing.png): 0 }}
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
    const sheet = ".a { background: url(img/gone.png), url(/assets/logo.png?v=2), " ++
        "url(../logo.png), url(/assets/Logo.png#x), url(logo.png) }\n";
    const project = try project_build(arena, &.{
        asset("css/site.css", sheet),
        asset("css/logo.png", png),
        asset("logo.png", png),
    });
    const expected = [_]struct { kind: Kind, at: []const u8 }{
        .{ .kind = .asset_not_found, .at = "img/gone.png" },
        .{ .kind = .asset_path_query, .at = "/assets/logo.png?v=2" },
        .{ .kind = .asset_not_found, .at = "/assets/Logo.png#x" },
    };
    try testing.expectEqual(expected.len, project.refusals.len);
    for (expected, project.refusals) |want, refusal| {
        try testing.expectEqual(want.kind, refusal.kind);
        try testing.expectEqualStrings(want.at, sheet[refusal.start..refusal.end]);
        try testing.expectEqualStrings(want.at, refusal.name);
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
        \\  return `<html><head><link rel="stylesheet" href="/assets/app.css">
        \\<link rel=icon href=/assets/img/logo.png></head><body>
        \\<img src='/assets/img/logo.png#top' alt="/assets/img/logo.png is the logo">
        \\<img srcset="/assets/img/logo.png 1x,/assets/img/logo.png 2x,
        \\  /assets/img/logo.png 3x">
        \\<p>The stylesheet is /assets/app.css.</p>
        \\<a href="https://cdn.example/assets/app.css">elsewhere</a>
        \\<a href="${base}/assets/app.css">glued</a>
        \\<img src="/assets/img/${ctx.name}.png"><img src="/assets/img/logo.png${ctx.cut}">
        \\<a href="/static/assets/app.css" data-next="x:/assets/app.css">other</a>
        \\<div style="background: url(/assets/img/logo.png)"></div>
        \\</body></html>`;
        \\}
        \\const note = "see /assets/app.css";
        \\
    ;
    const page = try page_build(arena, &project.table, source);
    try testing.expectEqual(@as(u32, 0), page.list.errors_total);
    // No client syntax: no engine, and still a copy.
    try testing.expect(!page.output.active);
    try testing.expect(page.output.copied);
    try testing.expect(page.output.engine == null);
    const expected = try std.fmt.allocPrint(arena,
        \\export function render(ctx) {{
        \\  const base = "https://cdn.example";
        \\  return `<html><head><link rel="stylesheet" href="{[css]s}">
        \\<link rel=icon href={[logo]s}></head><body>
        \\<img src='{[logo]s}#top' alt="{[logo]s} is the logo">
        \\<img srcset="{[logo]s} 1x,{[logo]s} 2x,
        \\  {[logo]s} 3x">
        \\<p>The stylesheet is /assets/app.css.</p>
        \\<a href="https://cdn.example/assets/app.css">elsewhere</a>
        \\<a href="${{base}}/assets/app.css">glued</a>
        \\<img src="/assets/img/${{ctx.name}}.png"><img src="/assets/img/logo.png${{ctx.cut}}">
        \\<a href="/static/assets/app.css" data-next="x:/assets/app.css">other</a>
        \\<div style="background: url(/assets/img/logo.png)"></div>
        \\</body></html>`;
        \\}}
        \\const note = "see /assets/app.css";
        \\
    , .{ .css = css, .logo = logo });
    try testing.expectEqualStrings(expected, page.output.copies[0]);

    // A project that names no file is built as before: its own files run.
    const plain = "export const page = `<p>/assets/app.css</p>`;\n";
    const untouched = try page_build(arena, &project.table, plain);
    try testing.expect(!untouched.output.copied);
    try testing.expect(untouched.output.copies[0].ptr == plain.ptr);

    // Beside the client's syntax: both are rewritten, and an attribute
    // the client's build rewrites whole is the client's.
    const client = "export const page = `<html><head><link href=\"/assets/app.css\"></head>" ++
        "<img src=\"/assets/img/logo.png\" title=\"/assets/app.css {{1}}\" " ++
        "onclick=\"go( /assets/ )\"><p>{{2}}</p></html>`;\n";
    const both = try page_build(arena, &project.table, client);
    try testing.expectEqual(@as(u32, 0), both.list.errors_total);
    try testing.expect(both.output.active);
    try testing.expect(both.output.copied);
    const copy = both.output.copies[0];
    try testing.expect(std.mem.indexOf(u8, copy, css) != null);
    try testing.expect(std.mem.indexOf(u8, copy, logo) != null);
    try testing.expect(std.mem.indexOf(u8, copy, "<script src=/kissly-") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, copy, css));
}

test "client_assets: markup's refusals, each at the path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const project = try project_build(arena, &.{asset("img/logo.png", png)});
    const source = "export const page = `<img src=\"/assets/img/logo.png?v=1#x\">" ++
        "<img srcset=\"/assets/img/logo.png 1x, /assets/img/logo2.png#frag 2x\">" ++
        "<link href=\"/assets/\">`;\n";
    const page = try page_build(arena, &project.table, source);
    const expected = [_]struct { kind: Kind, at: []const u8, name: []const u8 }{
        .{
            .kind = .asset_path_query,
            .at = "/assets/img/logo.png?v=1#x",
            .name = "/assets/img/logo.png?v=1#x",
        },
        .{
            .kind = .asset_not_found,
            .at = "/assets/img/logo2.png",
            .name = "/assets/img/logo2.png",
        },
        .{ .kind = .asset_not_found, .at = "/assets/", .name = "/assets/" },
    };
    try testing.expectEqual(@as(u32, expected.len), page.list.errors_total);
    for (expected, page.list.errors_slice()) |want, found| {
        try testing.expectEqual(want.kind, found.kind);
        try testing.expectEqualStrings(want.at, source[found.span.start..found.span.end]);
        try testing.expectEqualStrings(want.name, found.name.slice());
    }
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
        .asset_not_found, .asset_path_query => assert(!own),
        .asset_url_outside => try assets.append(asset(name, example.source)),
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
    try testing.expectEqual(@as(u32, 11), count);
}
