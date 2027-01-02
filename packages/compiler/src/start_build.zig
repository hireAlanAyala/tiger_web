//! A build begins: who starts it gives it an id, and it gets a number,
//! greater than every number before it. Nobody reads it until it is sealed.

const std = @import("std");
const assert = std.debug.assert;
const t = @import("kissly");

const facts = @import("compile_facts.zig");
const limits = @import("limits.zig");

pub const Status = enum { ok, exists, made_by_other, other_build, malformed, too_many };

const BuildRow = struct { made_by: i64, files: u32, plans: u32, zig: u8 };
const HighestRow = struct { build: i64 };

pub const Prefetch = struct { same: ?BuildRow, highest: ?HighestRow };
/// The files of the build, and how many of them have something that follows
/// from more than one file (`:plan/`).
pub const Data = struct { files: u32, zig: u8, plans: u32 = 0 };

pub const Request = t.RequestContext(Data);
pub const Context = t.HandlerContext(Prefetch, Data, Status);

/// Room to read a request's body in: it is three numbers.
const body_memory = 4096;

// [route] .start_build
// match POST /builds/:id
pub fn route(params: t.RouteParams, body: []const u8) ?t.Message {
    var buffer: [body_memory]u8 = undefined;
    var memory = std.heap.FixedBufferAllocator.init(&buffer);
    const sent = std.json.parseFromSliceLeaky(Data, memory.allocator(), body, .{}) catch
        return null;
    return t.Message.init(.start_build, params.get("id"), sent);
}

// [prefetch] .start_build
pub fn prefetch(ctx: Request, storage: *t.Storage) t.Queries(Prefetch) {
    return .{
        .same = storage.query(
            BuildRow,
            "SELECT made_by, files, plans, zig FROM builds WHERE id = ?1",
            .{ctx.id},
        ),
        .highest = storage.query(
            HighestRow,
            "SELECT coalesce(max(build), 0) AS build FROM builds",
            .{},
        ),
    };
}

// [handle] .start_build
pub fn handle(ctx: Context, db: *t.Db) t.HandleResult {
    // Where the project's Zig runs: 1 in the server, 2 in a process.
    if (ctx.data.zig != 1 and ctx.data.zig != 2) return .{ .status = .malformed };
    if (ctx.data.files > limits.files_max) return .{ .status = .too_many };
    if (ctx.data.plans > ctx.data.files) return .{ .status = .malformed };
    // The build is this Kissly's, for it will hold this one's facts. Who
    // asks is told which that is, and compares it with its own.
    const made_by: i64 = @intCast(facts.made_by());
    assert(made_by > 0);
    // The same request again, whose answer was lost, or another's id.
    if (ctx.prefetched.same) |same| {
        // A build begun before this Kissly was put in the other's place.
        if (same.made_by != made_by) return .{ .status = .made_by_other };
        // What the lines above let in, and nothing changed since (rule 2).
        assert(same.files <= limits.files_max);
        if (same.files != ctx.data.files) return .{ .status = .other_build };
        if (same.plans != ctx.data.plans) return .{ .status = .other_build };
        if (same.zig != ctx.data.zig) return .{ .status = .other_build };
        return .{ .status = .exists };
    }

    const highest = ctx.prefetched.highest.?.build;
    assert(highest >= 0);
    // The build is not there: nothing below changes one that is.
    assert(ctx.prefetched.same == null);
    const build = highest + 1;
    // Rule 5: a build's number is greater than every earlier one.
    assert(build > highest);
    // Rule 1: a build begins unsealed, and nobody reads it.
    db.execute(
        "INSERT INTO builds (build, id, made_by, zig, started, files, plans, sealed, errors) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0, 0)",
        .{ build, ctx.id, made_by, ctx.data.zig, ctx.now, ctx.data.files, ctx.data.plans },
        .{},
    );
    return .{ .status = .ok };
}

// [render] .start_build
pub fn render(ctx: Context, page: *t.Page) void {
    var buffer: [128]u8 = undefined;
    page.html(switch (ctx.status) {
        // Two words and a number of at most 19 digits.
        .ok => std.fmt.bufPrint(&buffer, "<p id=\"answer\">ok {d}</p>", .{
            facts.made_by(),
        }) catch unreachable,
        .exists => std.fmt.bufPrint(&buffer, "<p id=\"answer\">exists {d}</p>", .{
            facts.made_by(),
        }) catch unreachable,
        .made_by_other => "<p id=\"answer\">made_by_other</p>",
        .other_build => "<p id=\"answer\">other_build</p>",
        .malformed => "<p id=\"answer\">malformed</p>",
        .too_many => "<p id=\"answer\">too_many</p>",
    }, .{});
}
