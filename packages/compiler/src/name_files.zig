//! A build says which files it is made of, and which readings that are of no
//! file (`limits.Reading`), at most 150 at a time. It is told which of them
//! nobody has read yet, and of which of those the source is there already.

const std = @import("std");
const assert = std.debug.assert;
const t = @import("kissly");

const limits = @import("limits.zig");

pub const Status = enum {
    ok,
    build_unknown,
    build_sealed,
    too_many,
    malformed,
    path_refused,
    path_twice,
    named_other,
};

const BuildRow = struct {
    files: u32,
    plans: u32,
    sealed: bool,
    named: u32,
    named_plans: u32,
};
/// Of the files in the request, those the build has named already, and how
/// many of them with the same text.
const BeforeRow = struct { count: u32, same: u32 };
/// A file's place in the request, and whether its text was sent and hashed
/// before: for another Kissly, or under another path.
const UnreadRow = struct { place: u32, text_there: bool };

pub const Prefetch = struct {
    build: ?BuildRow,
    before: ?BeforeRow,
    unread: []const UnreadRow,
};
/// The files as one JSON list of `[path, text_hash]`, for `json_each`.
pub const Data = struct { files: []const u8 };

pub const Request = t.RequestContext(Data);
pub const Context = t.HandlerContext(Prefetch, Data, Status);

const Named = [2][]const u8;

/// Room to read a request's body in, and the list in the handle: twice the
/// most a body is, and the two slices of each file.
const body_memory = 2 * limits.body_bytes_max + 4 * 1024 * @sizeOf(Named);

// [route] .name_files
// match POST /builds/:id/names
pub fn route(params: t.RouteParams, body: []const u8) ?t.Message {
    var buffer: [body_memory]u8 = undefined;
    var memory = std.heap.FixedBufferAllocator.init(&buffer);
    const Body = struct { files: []const Named };
    const sent = std.json.parseFromSliceLeaky(Body, memory.allocator(), body, .{}) catch
        return null;
    const files = std.json.stringifyAlloc(memory.allocator(), sent.files, .{}) catch return null;
    const data: Data = .{ .files = files };
    if (!limits.data_fits(data)) return null;
    return t.Message.init(.name_files, params.get("id"), data);
}

// [prefetch] .name_files
pub fn prefetch(ctx: Request, storage: *t.Storage) t.Queries(Prefetch) {
    return .{
        .build = storage.query(
            BuildRow,
            "SELECT files, plans, sealed, " ++
                "(SELECT count(*) FROM named WHERE named.build = builds.build " ++
                "AND substr(path, 1, 1) <> ':') AS named, " ++
                "(SELECT count(*) FROM named WHERE named.build = builds.build " ++
                "AND substr(path, 1, 6) = ':plan/') AS named_plans FROM builds WHERE id = ?1",
            .{ctx.id},
        ),
        .before = storage.query(
            BeforeRow,
            "SELECT count(*) AS count, coalesce(sum(named.text_hash = value->>1), 0) AS same " ++
                "FROM json_each(?2) CROSS JOIN named ON named.path = value->>0 " ++
                "AND named.build = (SELECT build FROM builds WHERE id = ?1)",
            .{ ctx.id, ctx.data.files },
        ),
        .unread = storage.query_all(
            UnreadRow,
            limits.names_max,
            "SELECT key AS place, EXISTS (SELECT 1 FROM texts " ++
                "WHERE texts.text_hash = value->>1) AS text_there " ++
                "FROM json_each(?2) WHERE NOT EXISTS (" ++
                "SELECT 1 FROM files, builds WHERE builds.id = ?1 " ++
                "AND files.path = value->>0 AND files.text_hash = value->>1 " ++
                "AND files.made_by = builds.made_by AND files.zig = builds.zig) " ++
                "ORDER BY key LIMIT 150",
            .{ ctx.id, ctx.data.files },
        ),
    };
}

// [handle] .name_files
pub fn handle(ctx: Context, db: *t.Db) t.HandleResult {
    const build = ctx.prefetched.build orelse return .{ .status = .build_unknown };
    if (build.sealed) return .{ .status = .build_sealed };

    var buffer: [body_memory]u8 = undefined;
    var memory = std.heap.FixedBufferAllocator.init(&buffer);
    // The route wrote this list from one it had read.
    const files = std.json.parseFromSliceLeaky(
        []const Named,
        memory.allocator(),
        ctx.data.files,
        .{},
    ) catch unreachable;
    if (files.len == 0) return .{ .status = .malformed };
    if (files.len > limits.names_max) return .{ .status = .too_many };
    var counts = std.EnumArray(limits.Reading, u32).initFill(0);
    for (files, 0..) |file, place| {
        const reading = limits.reading_of(file[0]) orelse return .{ .status = .path_refused };
        counts.getPtr(reading).* += 1;
        if (!limits.hash_valid(file[1])) return .{ .status = .malformed };
        for (files[0..place]) |before| {
            if (std.mem.eql(u8, before[0], file[0])) return .{ .status = .path_twice };
        }
    }
    const before = ctx.prefetched.before.?;
    assert(before.same <= before.count);
    // No path is twice in the request, nor in a build.
    assert(before.count <= files.len);
    assert(ctx.prefetched.unread.len <= files.len);
    assert(build.named <= build.files);
    assert(build.named_plans <= build.plans);
    if (before.count > 0) {
        // The same request again, whose answer was lost: it is answered
        // again. Another text under a name would change the build.
        if (before.same == files.len) return .{ .status = .ok };
        return .{ .status = .named_other };
    }
    if (counts.get(.file) > build.files - build.named) return .{ .status = .too_many };
    if (counts.get(.plan) > build.plans - build.named_plans) return .{ .status = .too_many };
    // Its name is its key, so no build has the numbers twice.
    assert(counts.get(.operations) <= 1);

    // Every file is written, or none, and none to a sealed build.
    db.execute(
        "INSERT INTO named (build, path, text_hash) SELECT builds.build, value->>0, value->>1 " ++
            "FROM json_each(?2), builds WHERE builds.id = ?1 AND builds.sealed = 0",
        .{ ctx.id, ctx.data.files },
        .{ .rows = files.len },
    );
    return .{ .status = .ok };
}

/// Room for `ok` and the place of each file: a space, at most three digits,
/// and a `+`.
const answer_bytes = 64 + 5 * limits.names_max;

// The places of the files that are to be sent, in the request's list. A `+`
// after one: its source is there, and only its facts are to be sent.

// [render] .name_files
pub fn render(ctx: Context, page: *t.Page) void {
    var buffer: [answer_bytes]u8 = undefined;
    page.html(switch (ctx.status) {
        .ok => answer_write(&buffer, ctx.prefetched.unread) catch unreachable, // `answer_bytes`.
        .build_unknown => "<p id=\"answer\">build_unknown</p>",
        .build_sealed => "<p id=\"answer\">build_sealed</p>",
        .too_many => "<p id=\"answer\">too_many</p>",
        .malformed => "<p id=\"answer\">malformed</p>",
        .path_refused => "<p id=\"answer\">path_refused</p>",
        .path_twice => "<p id=\"answer\">path_twice</p>",
        .named_other => "<p id=\"answer\">named_other</p>",
    }, .{});
}

fn answer_write(buffer: []u8, unread: []const UnreadRow) ![]const u8 {
    var stream = std.io.fixedBufferStream(buffer);
    const writer = stream.writer();
    try writer.writeAll("<p id=\"answer\">ok");
    for (unread) |file| {
        try writer.print(" {d}{s}", .{ file.place, if (file.text_there) "+" else "" });
    }
    try writer.writeAll("</p>");
    return stream.getWritten();
}
