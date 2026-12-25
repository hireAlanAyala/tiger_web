//! The examples of the kinds of a project's own files
//! (`build_diagnostic_assets.zig`), for `build_diagnostic_examples.zig`:
//! a page or a stylesheet with the mistake in it, or a file of `assets/`
//! that is refused whole, of which nothing is shown. Each is also built,
//! by the build itself, in `client_assets_test.zig`, beside the files of
//! `beside`: an example is never only words.

const std = @import("std");
const assert = std.debug.assert;
const examples = @import("build_diagnostic_examples.zig");
const diagnostic = @import("build_diagnostic.zig");
const files = @import("framework/files.zig");

const Example = examples.Example;
const Kind = diagnostic.Kind;

const page = "src/page.ts";

/// A file of `assets/` an example is built beside: its name under
/// `assets/`, and its bytes.
pub const Beside = struct { name: []const u8, bytes: []const u8 };

/// The files every example's project has.
pub const beside = [_]Beside{
    .{ .name = "app.css", .bytes = "body { margin: 0 }\n" },
    .{ .name = "logo.png", .bytes = "\x89PNG\r\n\x1a\n" },
};

/// What the stylesheet of `asset_cycle`'s example is built beside.
pub const cycle_base: Beside = .{ .name = "base.css", .bytes = "@import \"theme.css\";\n" };

/// `asset_too_large`'s file, and each of the photographs of
/// `assets_too_large`, which the fourth of five takes past the limit.
pub const too_large_size = files.file_size_max + 1024 * 1024;
pub const photo_size = files.file_size_max;
pub const photos_count = 5;
pub const photos_total = photos_count * photo_size + beside[0].bytes.len + beside[1].bytes.len;

/// A path whose address is one byte past the longest.
pub const name_too_long = "icons/" ++ "a" ** (files.path_size_max - 50) ++ ".svg";

/// A directory one byte past the longest a served file can be in.
pub const directory_too_deep = "a/" ** (files.directory_size_max / 2) ++ "b";

comptime {
    assert(files.asset_path_size(name_too_long) == files.path_size_max + 1);
    assert(directory_too_deep.len == files.directory_size_max + 1);
}

fn render(comptime markup: []const u8) []const u8 {
    return "export function render(ctx, page) {\n  page.html(`" ++ markup ++ "`);\n}\n";
}

pub fn example(kind: Kind) ?Example {
    return switch (kind) {
        .engine_file_refused => .{
            .path = "tigerweb/kissly.generated.js",
            .source = "const handlers = {\n" ++
                "  // src/page.ts:3:27\n" ++
                "  1: function (event) { /assets/a.txt },\n" ++
                "}\n",
            .at = "/",
            .after = "(event) { ",
            .name = "Invalid regular expression flags",
        },
        .asset_not_found => .{
            .path = page,
            .source = render("<link rel=\"stylesheet\" href=\"/assets/ap.css\">"),
            .at = "/assets/ap.css",
            .name = "/assets/ap.css",
        },
        .asset_path_query => .{
            .path = page,
            .source = render("<img src=\"/assets/logo.png?v=3\" alt=\"\">"),
            .at = "/assets/logo.png?v=3",
            .name = "/assets/logo.png?v=3",
        },
        .asset_url_outside => .{
            .path = "assets/css/site.css",
            .source = "@font-face {\n  font-family: Inter;\n" ++
                "  src: url(../../fonts/inter.woff2);\n}\n",
            .at = "../../fonts/inter.woff2",
            .name = "../../fonts/inter.woff2",
        },
        .asset_path_escaped => .{
            .path = "assets/css/site.css",
            .source = ".hero {\n  background: url(\\2e\\2e/logo.png);\n}\n",
            .at = "url(\\2e\\2e/logo.png)",
            .name = "../logo.png",
        },
        .asset_path_built => .{
            .path = page,
            .source = "export function render(ctx, page) {\n" ++
                "  page.html(`<img src=\"/assets/${ctx.theme}.png\" alt=\"\">`);\n}\n",
            .at = "/assets/${ctx.theme}.png",
            .name = "/assets/${ctx.theme}.png",
        },
        .asset_path_in_code => .{
            .path = page,
            .source = render("<img id=\"logo\" alt=\"\" " ++
                "onclick=\"logo.src = '/assets/logo.png'\">"),
            .at = "/assets/logo.png",
            .after = "logo.src = '",
            .name = "/assets/logo.png",
        },
        .asset_path_left => .{
            .path = "assets/css/site.css",
            .source = ".hero::after {\n  content: \"/assets/logo.png\";\n}\n",
            .at = "\"/assets/logo.png\"",
            .name = "\"/assets/logo.png\"",
        },
        .asset_cycle => .{
            .path = "assets/theme.css",
            .source = "@import \"base.css\";\n",
            .at = "base.css",
            .name = "base.css -> theme.css -> base.css",
        },
        .asset_extension_unknown => .{
            .path = "assets/logo.bmp",
            .source = "",
            .at = "",
            .name = ".bmp",
        },
        .asset_too_large => .{
            .path = "assets/hero.png",
            .source = "",
            .at = "",
            .name = std.fmt.comptimePrint("{d}", .{too_large_size}),
        },
        .assets_too_large => .{
            .path = "assets/photos/4.jpg",
            .source = "",
            .at = "",
            .name = std.fmt.comptimePrint("{d}", .{photos_total}),
        },
        .assets_too_many => .{
            .path = "assets/tiles/1021.png",
            .source = "",
            .at = "",
        },
        .asset_name_refused => .{
            .path = "assets/hero image.png",
            .source = "",
            .at = "",
        },
        .asset_name_too_long => .{
            .path = "assets/" ++ name_too_long,
            .source = "",
            .at = "",
            .name = std.fmt.comptimePrint("{d}", .{files.path_size_max + 1}),
        },
        .asset_not_file => .{
            .path = "assets/shared.css",
            .source = "",
            .at = "",
        },
        .asset_unreadable => .{
            .path = "assets/private.css",
            .source = "",
            .at = "",
            .name = "AccessDenied",
        },
        .assets_not_directory => .{
            .path = "assets",
            .source = "",
            .at = "",
        },
        .asset_directory_too_deep => .{
            .path = "assets/" ++ directory_too_deep,
            .source = "",
            .at = "",
        },
        .assets_too_many_directories => .{
            .path = "assets/node_modules/lodash",
            .source = "",
            .at = "",
        },
        .assets_too_many_entries => .{
            .path = "assets/cache",
            .source = "",
            .at = "",
        },
        else => null,
    };
}
