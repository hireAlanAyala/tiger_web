//! The audit of the build's two fix rounds (2026-12-23): the inputs it
//! built that passed the build and that a browser reads another way,
//! each through the build. One test per input, with the audit's own
//! text. (Its fourth input, a text binding whose table opens in another
//! literal, is the engine's to report, where the fact is in the DOM:
//! `packages/client/test/browser_test.js`.)

const std = @import("std");
const testing = std.testing;

const client_build = @import("client_build.zig");
const diagnostic = @import("build_diagnostic.zig");

const Kind = diagnostic.Kind;
const TestBuild = client_build.TestBuild;

/// The audit's project: a signals script, a handler, and the input as
/// one more line of the render.
fn project(comptime line: []const u8) []const u8 {
    return "import { esc } from \"../sdk.ts\";\n" ++
        "export function render(v: string) {\n" ++
        "  " ++ line ++ "\n" ++
        "  const s = `<script type=\"kissly\">sig n = 0;</script>" ++
        "<button onclick=\"n++\">{{n}}</button>`;\n" ++
        "  return s;\n" ++
        "}\n";
}

fn build_done(result: *TestBuild) void {
    result.deinit();
    testing.allocator.destroy(result);
}

/// Refused with `kind` at the first `at` of `source`.
fn refused(source: []const u8, kind: Kind, at: []const u8) !void {
    const result = try client_build.test_build(
        &.{.{ .path = "handlers/page.ts", .content = source }},
        &.{},
    );
    defer build_done(result);

    const offset: u32 = @intCast(std.mem.indexOf(u8, source, at).?);
    for (result.list.errors_slice()) |found| {
        if (found.kind == kind and found.span.start == offset) return;
    }
    std.debug.print("not refused as {s} at {d} (active: {}):\n{s}\nthe build said:\n", .{
        @tagName(kind), offset, result.output.active, source,
    });
    for (result.list.errors_slice()) |found| {
        std.debug.print("  {s} at {d} '{s}'\n", .{
            @tagName(found.kind), found.span.start, found.name.slice(),
        });
    }
    return error.TestNotRefused;
}

test "audit 1: a CDATA section, which a browser reads to `]]>` inside svg" {
    // The build read `<![CDATA[>` as a comment that ends at the first
    // `>`; inside svg Chromium reads to `]]>`, and `<g>` got the
    // visitor's attributes.
    try refused(
        project("const t = `<svg><![CDATA[><a b=\"]]><g c=${esc(v)} d=\"></a></svg><p>\"</p>`;"),
        .client_markup_declaration,
        "<![CDATA[",
    );
}

test "audit 2: raw text where a browser reads none, inside select" {
    // Chromium does not read `<xmp>` in a select as raw text; the build
    // did, and `<option>` got the visitor's attributes.
    try refused(
        project("const t = `<select><xmp><option a=\"</xmp>" ++
            "<b c=\"${esc(v)}\">x</option></select>`;"),
        .client_raw_text_read_two_ways,
        "<xmp>",
    );
}

test "a literal in a hole ends in the tag and the attribute it began in" {
    // It begins and ends in a "..." value, of another tag: the build
    // read what follows the hole as the first tag's.
    try refused(
        project("const t = `<p title=\"${v ? `a\"><p title=\"b` : ``}\">x</p>`;"),
        .client_nested_literal_changes_context,
        "a\"><p",
    );
    try refused(
        project("const t = `<p ${v ? ` hidden><p ` : ``}>x</p>`;"),
        .client_nested_literal_changes_context,
        " hidden><p ",
    );
    try refused(
        project("const t = `<p title=\"${v ? `a\" title=\"b` : ``}\">x</p>`;"),
        .client_nested_literal_changes_context,
        "a\" title=\"b",
    );
}
