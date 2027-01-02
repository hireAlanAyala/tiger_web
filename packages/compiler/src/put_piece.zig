//! One piece of a text that is too long for one request: a source file, or
//! the facts of one. It is kept under the build that sent it and the whole
//! text's hash, so a wrong piece is that build's alone, and pieces of two
//! versions of a file never mix.

const std = @import("std");
const assert = std.debug.assert;
const t = @import("kissly");

const limits = @import("limits.zig");

pub const Status = enum {
    ok,
    known,
    build_unknown,
    build_sealed,
    malformed,
    too_large,
    text_differs,
    piece_differs,
};

/// `checked`: the text was whole already, in this build, and hashed to its
/// name (`check_text`).
const BuildRow = struct { sealed: bool, checked: bool };
const PieceRow = struct { part_bytes: t.Blob };

pub const Prefetch = struct { build: ?BuildRow, piece: ?PieceRow };
/// `bytes` and `parts` are of the whole text; `text` is this part of it, as
/// base64.
pub const Data = struct {
    text_hash: []const u8,
    part: u32,
    parts: u32,
    bytes: u32,
    text: []const u8,
};

pub const Request = t.RequestContext(Data);
pub const Context = t.HandlerContext(Prefetch, Data, Status);

/// Room to read a request's body in: twice the most a body is.
const body_memory = 2 * limits.body_bytes_max;

// [route] .put_piece
// match POST /builds/:id/pieces
pub fn route(params: t.RouteParams, body: []const u8) ?t.Message {
    var buffer: [body_memory]u8 = undefined;
    var memory = std.heap.FixedBufferAllocator.init(&buffer);
    const sent = std.json.parseFromSliceLeaky(Data, memory.allocator(), body, .{}) catch
        return null;
    return t.Message.init(.put_piece, params.get("id"), sent);
}

// [prefetch] .put_piece
pub fn prefetch(ctx: Request, storage: *t.Storage) t.Queries(Prefetch) {
    return .{
        .build = storage.query(
            BuildRow,
            "SELECT sealed, EXISTS (SELECT 1 FROM texts WHERE texts.text_hash = ?2 " ++
                "AND texts.build = builds.build) AS checked FROM builds WHERE id = ?1",
            .{ ctx.id, ctx.data.text_hash },
        ),
        .piece = storage.query(
            PieceRow,
            "SELECT part_bytes FROM builds JOIN pieces ON pieces.build = builds.build " ++
                "WHERE builds.id = ?1 AND pieces.text_hash = ?2 AND pieces.part = ?3",
            .{ ctx.id, ctx.data.text_hash, ctx.data.part },
        ),
    };
}

// [handle] .put_piece
pub fn handle(ctx: Context, db: *t.Db) t.HandleResult {
    const data = ctx.data;
    const build = ctx.prefetched.build orelse return .{ .status = .build_unknown };
    if (build.sealed) return .{ .status = .build_sealed };
    if (!limits.hash_valid(data.text_hash)) return .{ .status = .malformed };
    if (data.bytes > limits.source_bytes_max) return .{ .status = .too_large };
    // Rule 3: a text has one way of being cut in pieces.
    if (data.parts != limits.parts_of(data.bytes)) return .{ .status = .malformed };
    if (data.part >= data.parts) return .{ .status = .malformed };
    const size = limits.piece_bytes_of(data.bytes, data.part);
    assert(size <= limits.piece_bytes);

    var buffer: [limits.piece_bytes]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    const sent = decoder.calcSizeForSlice(data.text) catch return .{ .status = .malformed };
    if (sent != size) return .{ .status = .malformed };
    const piece = buffer[0..size];
    decoder.decode(piece, data.text) catch return .{ .status = .malformed };
    // A text of one piece is all here. One of more is compared with its hash
    // when all of it is (`check_text`; the facts' in `save_file`).
    if (data.parts == 1 and !std.mem.eql(u8, &limits.hash_of(piece), data.text_hash)) {
        return .{ .status = .text_differs };
    }

    if (ctx.prefetched.piece) |there| {
        assert(there.part_bytes.bytes.len <= limits.piece_bytes);
        // Rule 2: no row is changed once written.
        if (!std.mem.eql(u8, there.part_bytes.bytes, piece)) return .{ .status = .piece_differs };
        return .{ .status = .known };
    }
    // Rule 7: every piece of a text that was checked is there, so this is one
    // of another text, whatever the request says. Whoever joins the pieces
    // finds the ones that were checked.
    if (build.checked) return .{ .status = .text_differs };
    db.execute(
        "INSERT INTO pieces (build, text_hash, part, part_bytes) SELECT build, " ++
            "?2, ?3, ?4 FROM builds WHERE id = ?1 AND sealed = 0",
        .{ ctx.id, data.text_hash, data.part, t.Blob{ .bytes = piece } },
        .{ .rows = 1 },
    );
    return .{ .status = .ok };
}

// [render] .put_piece
pub fn render(ctx: Context, page: *t.Page) void {
    page.html(switch (ctx.status) {
        .ok => "<p id=\"answer\">ok</p>",
        .known => "<p id=\"answer\">known</p>",
        .build_unknown => "<p id=\"answer\">build_unknown</p>",
        .build_sealed => "<p id=\"answer\">build_sealed</p>",
        .malformed => "<p id=\"answer\">malformed</p>",
        .too_large => "<p id=\"answer\">too_large</p>",
        .text_differs => "<p id=\"answer\">text_differs</p>",
        .piece_differs => "<p id=\"answer\">piece_differs</p>",
    }, .{});
}
