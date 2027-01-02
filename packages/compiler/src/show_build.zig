//! A sealed build: its files, how many facts are known of each, and its
//! errors. One that is not sealed is shown to nobody.

const std = @import("std");
const assert = std.debug.assert;
const t = @import("kissly");

pub const Status = enum { ok, not_found, not_sealed };

const BuildRow = struct { build: i64, files: u32, errors: u32, sealed: bool };
const FileRow = struct { path: []const u8, facts: u32 };

/// The files shown, the first by their paths: a page is read by a person.
const files_shown_max = 200;

pub const Prefetch = struct { build: ?BuildRow, files: []const FileRow };
pub const Data = struct {};

pub const Request = t.RequestContext(Data);
pub const Context = t.HandlerContext(Prefetch, Data, Status);

// [route] .show_build
// match GET /builds/:id
pub fn route(params: t.RouteParams, _: []const u8) ?t.Message {
    return t.Message.init(.show_build, params.get("id"), Data{});
}

// Rule 1: nothing reads a build that is not sealed. Its files are asked for
// only when it is, and the render asserts the same of the row it was given.

// [prefetch] .show_build
pub fn prefetch(ctx: Request, storage: *t.Storage) t.Queries(Prefetch) {
    return .{
        .build = storage.query(
            BuildRow,
            "SELECT build, files, errors, sealed FROM builds WHERE id = ?1",
            .{ctx.id},
        ),
        .files = storage.query_all(
            FileRow,
            files_shown_max,
            "SELECT named.path, (SELECT count(*) FROM facts " ++
                "WHERE facts.version = files.version) AS facts FROM builds " ++
                "JOIN named ON named.build = builds.build JOIN files " ++
                "ON files.path = named.path AND files.text_hash = named.text_hash " ++
                "AND files.made_by = builds.made_by AND files.zig = builds.zig " ++
                "WHERE builds.id = ?1 AND builds.sealed = 1 " ++
                "AND substr(named.path, 1, 1) <> ':' ORDER BY named.path LIMIT 200",
            .{ctx.id},
        ),
    };
}

// [handle] .show_build
pub fn handle(ctx: Context, _: *t.Db) t.HandleResult {
    const build = ctx.prefetched.build orelse return .{ .status = .not_found };
    if (!build.sealed) {
        assert(ctx.prefetched.files.len == 0);
        return .{ .status = .not_sealed };
    }
    // A build that is there has a number, and a shown one is sealed.
    assert(build.build > 0);
    assert(build.sealed);
    // Every file of a sealed build has been read.
    assert(ctx.prefetched.files.len == @min(build.files, files_shown_max));
    return .{ .status = .ok };
}

// [render] .show_build
pub fn render(ctx: Context, page: *t.Page) void {
    var buffer: [t.page_max]u8 = undefined;
    page.html(switch (ctx.status) {
        // A path is at most 255 bytes, so 200 of them fit a page.
        .ok => page_write(&buffer, &ctx.prefetched.build.?, ctx.prefetched.files) catch
            unreachable,
        .not_found => "<p id=\"answer\">not_found</p>",
        .not_sealed => "<p id=\"answer\">not_sealed</p>",
    }, .{});
}

fn page_write(buffer: []u8, build: *const BuildRow, files: []const FileRow) ![]const u8 {
    assert(build.sealed);
    var stream = std.io.fixedBufferStream(buffer);
    const writer = stream.writer();
    try writer.print("<!doctype html>\n<html lang=\"en\">\n" ++
        "<head><title>Build {d}</title></head>\n<body>\n<h1>Build {d}</h1>\n" ++
        "<p id=\"answer\">{d} files, {d} errors</p>\n" ++
        "<ul id=\"files\">\n", .{ build.build, build.build, build.files, build.errors });
    // `limits.path_valid` let no character in that means something here.
    for (files) |file| try writer.print("<li>{s}: {d} facts</li>\n", .{ file.path, file.facts });
    try writer.writeAll("</ul>\n</body>\n</html>");
    return stream.getWritten();
}
