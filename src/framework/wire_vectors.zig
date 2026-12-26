//! The frames of the wire, as vectors (`packages/vectors/frames.json`):
//! every CALL a process is given and every answer it gives, as hex and
//! field by field, so that an adapter in another language can be built
//! and checked against them alone.
//!
//! Where each frame comes from, and what holds it to the server:
//! - a CALL, a QUERY_RESULT and READY are built by the server's own
//!   builders (`sidecar_dispatch.zig`, `protocol.zig`), and read back
//!   with the process side's reader (`shm_process.call_parse`) and the
//!   context's (`protocol.operation_context_read`);
//! - an answer is written here, by the layout, and then read by the
//!   server's own reader for it (`sidecar_answer.zig`'s readers,
//!   `protocol.parse_worker_result`, `parse_query_payload`,
//!   `parse_ready_frame`), which must take it whole.
//!
//! The fields are written by a walk of the bytes (`Walk`), one reader
//! per frame kind, which must end exactly at the frame's last byte. Each
//! field says where it is, how many bytes it has, its encoding and its
//! value. The same walk gathers each field's encoding by its name, with
//! its indices taken out, into `byte_order`: the byte order of every
//! field, generated (a name read with two encodings fails the test).
//!
//! Compared with the committed file on every run; written again with
//! `TIGER_WEB_VECTORS_WRITE=1` (`framework/vectors.zig`).

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const protocol = @import("protocol.zig");
const sidecar_dispatch = @import("sidecar_dispatch.zig");
const shm_layout = @import("shm_layout.zig");
const shm_process = @import("shm_process.zig");
const http = @import("http.zig");
const SidecarAnswer = @import("sidecar_answer.zig").SidecarAnswerType(App);

/// The project the answers are read for: a few actions of a shop, one
/// of them above 255 (an operation is two bytes), a worker, and the
/// statuses they return. Its own, not the reference app's, which has no
/// worker: what the server's readers ask of a project, and no more.
const App = struct {
    pub const Operation = enum(u16) {
        root = 0,
        get_product = 2,
        complete_order = 17,
        charge_payment = 25,
        create_order = 0x0114,

        pub fn is_worker(operation: Operation) bool {
            return operation == .charge_payment;
        }
        pub fn is_mutation(operation: Operation) bool {
            return operation == .create_order or operation == .complete_order;
        }
        pub fn from_string(name: []const u8) ?Operation {
            return std.meta.stringToEnum(Operation, name);
        }
    };
    pub const Status = enum(u8) {
        ok = 1,
        storage_error = 2,
        insufficient_inventory = 3,
        not_found = 4,

        pub fn from_string(name: []const u8) ?Status {
            return std.meta.stringToEnum(Status, name);
        }
    };
    /// Each action's statuses, by its value.
    pub const operation_statuses = statuses: {
        var table: [@intFromEnum(Operation.create_order) + 1][]const Status = @splat(&.{});
        table[@intFromEnum(Operation.get_product)] = &.{ .not_found, .ok };
        table[@intFromEnum(Operation.complete_order)] = &.{.ok};
        table[@intFromEnum(Operation.create_order)] = &.{ .insufficient_inventory, .ok };
        break :statuses table;
    };
    pub const SessionChange = @import("message.zig").SessionChange;
    pub const route_body_max = http.body_max;
    pub fn is_cron(_: Operation) bool {
        return false;
    }
    /// What a route result fills: the action, its id and its body.
    pub const Message = struct {
        operation: Operation,
        id: u128,
        body: [route_body_max]u8,
        body_len: usize,

        pub fn set_bytes(message: *Message, operation: Operation, id: u128, body: []const u8) void {
            message.operation = operation;
            message.id = id;
            stdx.copy_disjoint(.exact, u8, message.body[0..body.len], body);
            message.body_len = body.len;
        }
    };
};

const testing = std.testing;
const vectors_path = "packages/vectors/frames.json";

/// The encodings a field can have, by the name the vectors give them.
const Encoding = enum {
    u8,
    u16_be,
    u32_be,
    u64_be,
    u128_be,
    u128_le,
    i64_le,
    f64_le,
    bytes,

    fn name(encoding: Encoding) []const u8 {
        return switch (encoding) {
            .u8 => "u8",
            .u16_be => "u16 BE",
            .u32_be => "u32 BE",
            .u64_be => "u64 BE",
            .u128_be => "u128 BE",
            .u128_le => "u128 LE",
            .i64_le => "i64 LE",
            .f64_le => "f64 LE",
            .bytes => "bytes",
        };
    }

    fn size(encoding: Encoding) usize {
        return switch (encoding) {
            .u8 => 1,
            .u16_be => 2,
            .u32_be => 4,
            .u64_be, .i64_le, .f64_le => 8,
            .u128_be, .u128_le => 16,
            .bytes => unreachable,
        };
    }
};

/// Every field's encoding, by its name with the indices taken out
/// (`rows[2].cells[0].tag` is `rows[].cells[].tag`), in the order the
/// frames first name them.
const Orders = std.StringArrayHashMap(Encoding);

/// A walk of one frame's bytes, writing each field as it reads it.
const Walk = struct {
    bytes: []const u8,
    pos: usize = 0,
    out: *std.ArrayList(u8),
    orders: *Orders,
    arena: std.mem.Allocator,
    fields: u32 = 0,
    /// The name of the part being read, with its indices (`path`), and
    /// without them (`key`).
    path: [128]u8 = undefined,
    path_len: usize = 0,
    key: [128]u8 = undefined,
    key_len: usize = 0,
    ends: stdx.BoundedArrayType(struct { path: usize, key: usize }, 8) = .{},

    fn enter(walk: *Walk, comptime part: []const u8, index: ?usize) void {
        walk.ends.push(.{ .path = walk.path_len, .key = walk.key_len });
        const dot = if (walk.path_len > 0) "." else "";
        name_append(&walk.path, &walk.path_len, "{s}" ++ part, .{dot});
        name_append(&walk.key, &walk.key_len, "{s}" ++ part, .{dot});
        if (index) |i| {
            name_append(&walk.path, &walk.path_len, "[{d}]", .{i});
            name_append(&walk.key, &walk.key_len, "[]", .{});
        }
    }

    fn leave(walk: *Walk) void {
        const ends = walk.ends.pop().?;
        walk.path_len = ends.path;
        walk.key_len = ends.key;
    }

    fn name_append(buf: *[128]u8, len: *usize, comptime format: []const u8, args: anytype) void {
        len.* += (std.fmt.bufPrint(buf[len.*..], format, args) catch unreachable).len;
    }

    /// The field's opening, up to its value: its name, place, size and
    /// encoding; and the encoding kept by its name.
    fn begin(walk: *Walk, leaf: []const u8, encoding: Encoding, size: usize) !void {
        assert(walk.pos + size <= walk.bytes.len);
        const writer = walk.out.writer();
        if (walk.fields > 0) try writer.writeAll(",");
        walk.fields += 1;
        const dot = if (walk.path_len > 0) "." else "";
        try writer.print("\n      {{\"name\": \"{s}{s}{s}\", \"at\": {d}, \"size\": {d}, " ++
            "\"encoding\": \"{s}\", \"value\": ", .{
            walk.path[0..walk.path_len], dot, leaf, walk.pos, size, encoding.name(),
        });
        const key = try std.fmt.allocPrint(walk.arena, "{s}{s}{s}", .{
            walk.key[0..walk.key_len], dot, leaf,
        });
        const kept = try walk.orders.getOrPut(key);
        if (kept.found_existing) {
            if (kept.value_ptr.* != encoding) {
                std.debug.print("{s}: two encodings\n", .{key});
                return error.TestUnexpectedResult;
            }
        } else kept.value_ptr.* = encoding;
    }

    /// An integer field, its value read and returned. Its value: a JSON
    /// number to 32 bits, a decimal string for 64, 32 hex digits for
    /// 128 (the number, most significant first, as an id is written).
    fn int(walk: *Walk, comptime encoding: Encoding, leaf: []const u8) !IntType(encoding) {
        const size = comptime encoding.size();
        try walk.begin(leaf, encoding, size);
        const bytes = walk.bytes[walk.pos..][0..size];
        walk.pos += size;
        const writer = walk.out.writer();
        const read = switch (encoding) {
            .u8 => bytes[0],
            .u16_be, .u32_be, .u64_be, .u128_be => std.mem.readInt(IntType(encoding), bytes, .big),
            .u128_le, .i64_le => std.mem.readInt(IntType(encoding), bytes, .little),
            .f64_le => std.mem.readInt(u64, bytes, .little),
            .bytes => unreachable,
        };
        switch (encoding) {
            .u8, .u16_be, .u32_be => try writer.print("{d}}}", .{read}),
            .u64_be, .i64_le => try writer.print("\"{d}\"}}", .{read}),
            .u128_be, .u128_le => try writer.print("\"{x:0>32}\"}}", .{read}),
            // The float's bits, never a decimal.
            .f64_le => try writer.print("\"{x:0>16}\"}}", .{read}),
            .bytes => unreachable,
        }
        return read;
    }

    fn IntType(comptime encoding: Encoding) type {
        return switch (encoding) {
            .u8 => u8,
            .u16_be => u16,
            .u32_be => u32,
            .u64_be, .f64_le => u64,
            .u128_be, .u128_le => u128,
            .i64_le => i64,
            .bytes => unreachable,
        };
    }

    /// `len` bytes, as hex, and as text too when they are UTF-8.
    fn bytes_field(walk: *Walk, leaf: []const u8, len: usize) ![]const u8 {
        try walk.begin(leaf, .bytes, len);
        const bytes = walk.bytes[walk.pos..][0..len];
        walk.pos += len;
        const writer = walk.out.writer();
        try writer.print("\"{s}\"", .{std.fmt.fmtSliceHexLower(bytes)});
        if (std.unicode.utf8ValidateSlice(bytes)) {
            try writer.writeAll(", \"text\": ");
            try std.json.stringify(bytes, .{}, writer);
        }
        try writer.writeAll("}");
        return bytes;
    }

    /// A value of a row or a parameter: its tag, then what the tag gives it.
    fn value(walk: *Walk) !void {
        const tag = std.meta.intToEnum(protocol.TypeTag, try walk.int(.u8, "tag")) catch
            return error.TestUnexpectedResult;
        switch (tag) {
            .integer => _ = try walk.int(.i64_le, "integer"),
            .float => _ = try walk.int(.f64_le, "float"),
            .text, .blob => {
                const len = try walk.int(.u16_be, "length");
                _ = try walk.bytes_field(@tagName(tag), len);
            },
            .null => {},
        }
    }

    fn values(walk: *Walk, comptime part: []const u8, count: usize) !void {
        for (0..count) |index| {
            walk.enter(part, index);
            defer walk.leave();

            try walk.value();
        }
    }

    fn row_set(walk: *Walk) !void {
        const column_count = try walk.int(.u16_be, "column_count");
        for (0..column_count) |index| {
            walk.enter("columns", index);
            defer walk.leave();

            const len = try walk.int(.u16_be, "name_length");
            _ = try walk.bytes_field("name", len);
        }
        const row_count = try walk.int(.u32_be, "row_count");
        for (0..row_count) |index| {
            walk.enter("rows", index);
            defer walk.leave();

            try walk.values("cells", column_count);
        }
    }

    /// A statement: `[sql_len: u16 BE][sql][param_count: u8][params]`.
    fn statement(walk: *Walk) !void {
        const sql_len = try walk.int(.u16_be, "sql_length");
        _ = try walk.bytes_field("sql", sql_len);
        const count = try walk.int(.u8, "parameter_count");
        try walk.values("parameters", count);
    }

    fn rest(walk: *Walk, leaf: []const u8) !void {
        if (walk.pos < walk.bytes.len) _ = try walk.bytes_field(leaf, walk.bytes.len - walk.pos);
    }
};

// =====================================================================
// The walks, one for each kind of frame.
// =====================================================================

fn walk_context(walk: *Walk) !void {
    walk.enter("context", null);
    defer walk.leave();

    _ = try walk.int(.u64_be, "now_ms");
    _ = try walk.int(.u128_le, "visitor");
    _ = try walk.int(.u128_le, "user");
    _ = try walk.bytes_field("seed", 32);
    _ = try walk.int(.u128_le, "dispatch_page");
    _ = try walk.int(.u32_be, "dispatch_order");
}

fn walk_call(walk: *Walk) !void {
    try testing.expectEqual(@intFromEnum(protocol.CallTag.call), try walk.int(.u8, "tag"));
    _ = try walk.int(.u64_be, "request_id");
    const name_len = try walk.int(.u16_be, "name_length");
    const name = try walk.bytes_field("name", name_len);
    if (std.mem.eql(u8, name, sidecar_dispatch.route_prefetch_name)) {
        walk.enter("route_prefetch", null);
        defer walk.leave();

        try walk_context(walk);
        _ = try walk.int(.u8, "method");
        const path_len = try walk.int(.u16_be, "path_length");
        _ = try walk.bytes_field("path", path_len);
        const body_len = try walk.int(.u16_be, "body_length");
        _ = try walk.bytes_field("body", body_len);
    } else if (std.mem.eql(u8, name, "handle_render")) {
        walk.enter("handle_render", null);
        defer walk.leave();

        try walk_handle_render(walk);
    } else if (std.mem.eql(u8, name, sidecar_dispatch.submitted_prefetch_name)) {
        walk.enter("submitted_prefetch", null);
        defer walk.leave();

        try walk_context(walk);
        _ = try walk.int(.u16_be, "operation");
        _ = try walk.int(.u128_le, "id");
        const body_len = try walk.int(.u16_be, "body_length");
        _ = try walk.bytes_field("body", body_len);
    } else {
        // A worker's CALL (the worker region): its name is the worker's,
        // its args the dispatch's, the id and then the body.
        walk.enter("worker", null);
        defer walk.leave();

        _ = try walk.int(.u128_le, "id");
        try walk.rest("body");
    }
}

fn walk_handle_render(walk: *Walk) !void {
    try walk_context(walk);
    _ = try walk.int(.u16_be, "operation");
    _ = try walk.int(.u128_le, "id");
    const route_len = try walk.int(.u16_be, "route_length");
    if (route_len > 0) {
        _ = try walk.int(.u8, "method");
        _ = try walk.bytes_field("path", route_len - 1);
    }
    const params_len = try walk.int(.u16_be, "parameters_length");
    if (params_len > 0) {
        const params_end = walk.pos + params_len;
        const query_count = try walk.int(.u8, "query_count");
        for (0..query_count) |index| {
            walk.enter("queries", index);
            defer walk.leave();

            const count = try walk.int(.u8, "parameter_count");
            try walk.values("parameters", count);
        }
        try testing.expectEqual(params_end, walk.pos);
    }
    const body_len = try walk.int(.u16_be, "body_length");
    _ = try walk.bytes_field("body", body_len);
    const row_set_count = try walk.int(.u8, "row_set_count");
    for (0..row_set_count) |index| {
        walk.enter("row_sets", index);
        defer walk.leave();

        try walk.row_set();
    }
}

/// `[query_count][queries: mode, statement][key_count][keys: len, key, mode]`.
fn walk_declarations(walk: *Walk) !void {
    walk.enter("declarations", null);
    defer walk.leave();

    const query_count = try walk.int(.u8, "query_count");
    for (0..query_count) |index| {
        walk.enter("queries", index);
        defer walk.leave();

        _ = try walk.int(.u8, "mode");
        try walk.statement();
    }
    const key_count = try walk.int(.u8, "key_count");
    for (0..key_count) |index| {
        walk.enter("keys", index);
        defer walk.leave();

        const len = try walk.int(.u8, "key_length");
        _ = try walk.bytes_field("key", len);
        _ = try walk.int(.u8, "mode");
    }
}

fn walk_route_result(walk: *Walk) !void {
    walk.enter("route_result", null);
    defer walk.leave();

    _ = try walk.int(.u16_be, "operation");
    _ = try walk.int(.u128_le, "id");
    const body_len = try walk.int(.u16_be, "body_length");
    _ = try walk.bytes_field("body", body_len);
    try walk_declarations(walk);
}

fn walk_handle_answer(walk: *Walk) !void {
    walk.enter("handle", null);
    defer walk.leave();

    const status_len = try walk.int(.u16_be, "status_length");
    _ = try walk.bytes_field("status", status_len);
    const session = try walk.int(.u8, "session");
    const names_user = (std.meta.intToEnum(protocol.SessionByte, session) catch
        return error.TestUnexpectedResult).names_user();
    if (names_user) _ = try walk.int(.u128_le, "session_user");
    _ = try walk.int(.u8, "keep");
    const write_count = try walk.int(.u8, "write_count");
    for (0..write_count) |index| {
        walk.enter("rows", index);
        defer walk.leave();

        _ = try walk.int(.u8, "kind");
        _ = try walk.int(.u32_be, "count");
    }
    for (0..write_count) |index| {
        walk.enter("writes", index);
        defer walk.leave();

        try walk.statement();
    }
    const dispatch_count = try walk.int(.u8, "dispatch_count");
    for (0..dispatch_count) |index| {
        walk.enter("dispatches", index);
        defer walk.leave();

        const name_len = try walk.int(.u8, "name_length");
        _ = try walk.bytes_field("name", name_len);
        const args_len = try walk.int(.u16_be, "args_length");
        _ = try walk.int(.u128_le, "id");
        _ = try walk.bytes_field("body", args_len - 16);
    }
    const item_count = try walk.int(.u8, "item_count");
    for (0..item_count) |index| {
        walk.enter("items", index);
        defer walk.leave();

        _ = try walk.int(.u8, "kind");
        const len = try walk.int(.u32_be, "length");
        _ = try walk.bytes_field("bytes", len);
    }
}

/// What a RESULT carries depends on the CALL it answers; `answers` names it.
const Answers = enum { route, handle, declarations, worker };

fn walk_result(walk: *Walk, answers: Answers) !void {
    try testing.expectEqual(@intFromEnum(protocol.CallTag.result), try walk.int(.u8, "tag"));
    _ = try walk.int(.u64_be, "request_id");
    const flag = std.meta.intToEnum(protocol.ResultFlag, try walk.int(.u8, "flag")) catch
        return error.TestUnexpectedResult;
    switch (flag) {
        .failure => {
            walk.enter("failure", null);
            defer walk.leave();

            // Its class (protocol 26), then its text.
            _ = std.meta.intToEnum(protocol.FailureClass, try walk.int(.u8, "class")) catch
                return error.TestUnexpectedResult;
            try walk.rest("text");
        },
        .route_declined => {},
        .rerouted => try walk_route_result(walk),
        .success => switch (answers) {
            .route => try walk_route_result(walk),
            .handle => try walk_handle_answer(walk),
            .declarations => try walk_declarations(walk),
            .worker => {
                walk.enter("worker_result", null);
                defer walk.leave();

                if (try walk.int(.u16_be, "operation") != 0) {
                    _ = try walk.int(.u128_le, "id");
                    try walk.rest("data");
                }
            },
        },
    }
}

fn walk_frame(walk: *Walk, answers: ?Answers) !void {
    switch (std.meta.intToEnum(protocol.CallTag, walk.bytes[0]) catch
        return error.TestUnexpectedResult) {
        .call => try walk_call(walk),
        .result => try walk_result(walk, answers.?),
        .query => {
            _ = try walk.int(.u8, "tag");
            _ = try walk.int(.u64_be, "request_id");
            walk.enter("query", null);
            defer walk.leave();

            _ = try walk.int(.u16_be, "query_id");
            const sql_len = try walk.int(.u16_be, "sql_length");
            _ = try walk.bytes_field("sql", sql_len);
            _ = try walk.int(.u8, "mode");
            const count = try walk.int(.u8, "parameter_count");
            try walk.values("parameters", count);
        },
        .query_result => {
            _ = try walk.int(.u8, "tag");
            _ = try walk.int(.u64_be, "request_id");
            walk.enter("query_result", null);
            defer walk.leave();

            _ = try walk.int(.u16_be, "query_id");
            try walk.row_set();
        },
        .ready => {
            _ = try walk.int(.u8, "tag");
            walk.enter("ready", null);
            defer walk.leave();

            _ = try walk.int(.u16_be, "version");
            _ = try walk.int(.u32_be, "registry_checksum");
            _ = try walk.int(.u64_be, "process");
            _ = try walk.int(.u128_be, "handlers_fingerprint");
            _ = try walk.int(.u128_be, "build_digest");
            _ = try walk.int(.u8, "role");
        },
    }
    // Every byte is some field's, and no field is past the frame.
    try testing.expectEqual(walk.bytes.len, walk.pos);
}

// =====================================================================
// The frames.
// =====================================================================

/// Bytes written by the layout, for the answers (and a CALL's parts).
const Bytes = struct {
    buf: []u8,
    len: usize = 0,

    fn int(b: *Bytes, comptime T: type, number: T, endian: std.builtin.Endian) void {
        std.mem.writeInt(T, b.buf[b.len..][0..@sizeOf(T)], number, endian);
        b.len += @sizeOf(T);
    }
    fn byte(b: *Bytes, number: u8) void {
        b.buf[b.len] = number;
        b.len += 1;
    }
    fn slice(b: *Bytes, bytes: []const u8) void {
        stdx.copy_disjoint(.exact, u8, b.buf[b.len..][0..bytes.len], bytes);
        b.len += bytes.len;
    }
    fn text16(b: *Bytes, text: []const u8) void {
        b.int(u16, @intCast(text.len), .big);
        b.slice(text);
    }
    fn text8(b: *Bytes, text: []const u8) void {
        b.byte(@intCast(text.len));
        b.slice(text);
    }
    fn value(b: *Bytes, v: protocol.Value) void {
        b.len = protocol.write_value(b.buf, b.len, v).?;
    }
    fn statement(b: *Bytes, sql: []const u8, params: []const protocol.Value) void {
        b.text16(sql);
        b.byte(@intCast(params.len));
        for (params) |param| b.value(param);
    }
    fn row_set(b: *Bytes, columns: []const []const u8, rows: []const []const protocol.Value) void {
        b.int(u16, @intCast(columns.len), .big);
        for (columns) |column| b.text16(column);
        b.int(u32, @intCast(rows.len), .big);
        for (rows) |row| {
            assert(row.len == columns.len);
            for (row) |cell| b.value(cell);
        }
    }
    fn written(b: *const Bytes) []const u8 {
        return b.buf[0..b.len];
    }
};

/// Ids whose bytes say their order: byte i of the 16 is `first + i`.
fn id_counting(first: u8) u128 {
    var id: u128 = 0;
    for (0..16) |i| id |= @as(u128, first + @as(u8, @intCast(i))) << @intCast(8 * i);
    return id;
}

fn seed_counting(first: u8) [32]u8 {
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*byte, i| byte.* = first + @as(u8, @intCast(i));
    return seed;
}

const now_ms: i64 = 1_765_000_000_123;
const order_id = id_counting(0x01);
const visitor = id_counting(0x21);
const user = id_counting(0x31);
const page = id_counting(0x61);
const product_hex = "8f2c1b0a99e14d3f8a7b6c5d4e3f2a1b";

const context_request: protocol.OperationContext = .{
    .now_ms = now_ms,
    .visitor = visitor,
    .user = user,
    .seed = seed_counting(0x41),
    .dispatch = .{ .page = page, .order = 0x0102_0304 },
};
/// A cron's run, or an operation a worker submitted: no browser.
const context_none: protocol.OperationContext = .{
    .now_ms = now_ms,
    .visitor = 0,
    .user = 0,
    .seed = seed_counting(0x81),
    .dispatch = http.Dispatch.none,
};

/// The rows of one product, a cell of every type, NULL among them.
const product_columns = [_][]const u8{ "id", "name", "price_cents", "weight", "image", "note" };
const product_rows = [_][]const protocol.Value{
    &.{
        .{ .text = product_hex },      .{ .text = "Mug \u{2615}" },
        .{ .integer = 1250 },          .{ .float = 0.35 },
        .{ .blob = &.{ 0xde, 0xad } }, .{ .null = {} },
    },
    &.{
        .{ .text = "00000000000000000000000000000002" }, .{ .text = "" },
        .{ .integer = -9_007_199_254_740_993 },          .{ .float = -0.0 },
        .{ .blob = "" },                                 .{ .text = "x" },
    },
};

const Frame = struct {
    name: []const u8,
    /// Who writes it and where: `server` or `process`, and the region
    /// (`requests`, `workers`) or the control socket (`socket`).
    from: []const u8,
    over: []const u8,
    /// For a RESULT: the CALL it answers.
    answers: ?Answers = null,
    bytes: []const u8,
};

/// The frames, each built and then read by the server's own code.
fn frames_build(arena: std.mem.Allocator) ![]const Frame {
    var list = std.ArrayList(Frame).init(arena);
    const buf = try arena.alloc(u8, protocol.frame_max);
    const HandleRender = sidecar_dispatch.HandleRenderType(http.body_max);

    // --- CALLs, the server's builders.
    {
        const len = sidecar_dispatch.build_route_prefetch_frame(buf, 1, &.{
            .context = context_request,
            .method = .post,
            .path = "/orders?coupon=SAVE%205",
            .body = "{\"items\":[{\"product_id\":\"" ++ product_hex ++ "\",\"quantity\":3}]}",
        });
        try list.append(try call_frame(
            arena,
            "route_prefetch: a request of two trips, its first",
            buf[0..len],
        ));
    }
    {
        // One trip: the route section, with the parameters the server
        // gave its own prefetch, and the rows they found.
        var params_buf: [256]u8 = undefined;
        var params: Bytes = .{ .buf = &params_buf };
        params.byte(2); // query_count
        params.byte(1);
        params.value(.{ .text = product_hex });
        params.byte(3);
        params.value(.{ .integer = now_ms });
        params.value(.{ .null = {} });
        params.value(.{ .text = "0" ** 32 });
        var rows_buf: [1024]u8 = undefined;
        var rows: Bytes = .{ .buf = &rows_buf };
        rows.row_set(&product_columns, product_rows[0..1]);
        rows.row_set(&.{"count"}, &.{&.{.{ .integer = 0 }}});
        const len = HandleRender.build_frame(buf, 2, &.{
            .context = context_request,
            .operation = @intFromEnum(App.Operation.get_product),
            .id = std.fmt.parseInt(u128, product_hex, 16) catch unreachable,
            .route = .{
                .method = .get,
                .path = "/products/" ++ product_hex ++ "?tab=stock",
                .params = params.written(),
            },
            .body = "",
            .rows_data = rows.written(),
            .row_set_count = 2,
        });
        try list.append(try call_frame(
            arena,
            "handle_render: one trip, with its route section",
            buf[0..len],
        ));
    }
    {
        var rows_buf: [1024]u8 = undefined;
        var rows: Bytes = .{ .buf = &rows_buf };
        rows.row_set(&product_columns, &product_rows);
        rows.row_set(&.{"id"}, &.{});
        const len = HandleRender.build_frame(buf, 3, &.{
            .context = context_request,
            .operation = @intFromEnum(App.Operation.create_order),
            .id = order_id,
            .route = null,
            .body = "{\"items\":[]}",
            .rows_data = rows.written(),
            .row_set_count = 2,
        });
        try list.append(try call_frame(
            arena,
            "handle_render: a request's second trip, every type of cell",
            buf[0..len],
        ));
    }
    {
        const len = HandleRender.build_frame(buf, 4, &.{
            .context = context_none,
            .operation = @intFromEnum(App.Operation.create_order),
            .id = 0,
            .route = null,
            .body = "",
            .rows_data = "",
            .row_set_count = 0,
        });
        try list.append(try call_frame(
            arena,
            "handle_render: no browser (a cron's run, a submitted operation)",
            buf[0..len],
        ));
    }
    {
        const len = sidecar_dispatch.build_submitted_prefetch_frame(buf, 5, &.{
            .context = context_none,
            .operation = @intFromEnum(App.Operation.create_order),
            .id = order_id,
            .body = "{\"worker\":\"charge_payment\",\"ended\":\"threw\"," ++
                "\"data\":{\"amount\":4999}}",
        });
        try list.append(try call_frame(arena, "submitted_prefetch", buf[0..len]));
    }
    {
        // A worker's CALL: the dispatch's args as the handle answer gave
        // them, the id and then the body (`worker_dispatch.dispatch`).
        var args_buf: [64]u8 = undefined;
        var args: Bytes = .{ .buf = &args_buf };
        args.int(u128, order_id, .little);
        args.slice("{\"amount\":4999}");
        const len = protocol.build_call(buf, 6, "charge_payment", args.written()).?;
        try testing.expect(shm_process.call_parse(buf[0..len]) != null);
        try list.append(.{
            .name = "a worker's CALL",
            .from = "server",
            .over = "workers",
            .bytes = try arena.dupe(u8, buf[0..len]),
        });
    }
    {
        var rows_buf: [1024]u8 = undefined;
        var rows: Bytes = .{ .buf = &rows_buf };
        rows.row_set(&.{ "id", "inventory" }, &.{
            &.{ .{ .text = product_hex }, .{ .integer = 7 } },
        });
        const len = protocol.build_query_result(buf, 6, 0, rows.written()).?;
        try list.append(.{
            .name = "QUERY_RESULT: a worker's query answered",
            .from = "server",
            .over = "workers",
            .bytes = try arena.dupe(u8, buf[0..len]),
        });
    }
    try answers_build(arena, &list, buf);
    {
        var ready: [protocol.ready_frame_size]u8 = undefined;
        for ([_]protocol.ProcessRole{ .requests, .worker }) |role| {
            protocol.build_ready_frame(
                &ready,
                0xa1b2_c3d4,
                0x0000_0001_0000_0007,
                id_counting(0xa0),
                id_counting(0xc0),
                role,
            );
            const parsed = protocol.parse_ready_frame(&ready).?;
            try testing.expectEqual(role, parsed.role);
            try testing.expectEqual(id_counting(0xa0), parsed.handlers_fingerprint);
            try list.append(.{
                .name = if (role == .requests)
                    "READY: a request process"
                else
                    "READY: a worker process",
                .from = "process",
                .over = "socket",
                .bytes = try arena.dupe(u8, &ready),
            });
        }
    }
    return list.items;
}

/// A CALL of the request region, read back as a process reads it.
fn call_frame(arena: std.mem.Allocator, name: []const u8, frame: []const u8) !Frame {
    const call = shm_process.call_parse(frame).?;
    try testing.expect(protocol.operation_context_read(call.args) != null);
    return .{
        .name = name,
        .from = "server",
        .over = "requests",
        .bytes = try arena.dupe(u8, frame),
    };
}

/// The answers, each written by the layout and taken whole by the
/// server's reader for it.
fn answers_build(arena: std.mem.Allocator, list: *std.ArrayList(Frame), buf: []u8) !void {
    const buffers = try arena.create(SidecarAnswer.Slot.Buffers);
    const message = try arena.create(App.Message);
    var data_buf: [4096]u8 = undefined;

    const list_sql = "SELECT id, name, price_cents FROM products WHERE id IN " ++
        "(SELECT value FROM json_each(?1))";
    // A route result of two trips, and the same as a rerouted one.
    for ([_]protocol.ResultFlag{ .success, .rerouted }) |flag| {
        var data: Bytes = .{ .buf = &data_buf };
        data.int(u16, @intFromEnum(App.Operation.create_order), .big);
        data.int(u128, order_id, .little);
        data.text16("{\"items\":[{\"product_id\":\"" ++ product_hex ++ "\",\"quantity\":3}]}");
        declarations_write(&data, list_sql);
        var slot: SidecarAnswer.Slot = .{
            .declarations_buf = &buffers.declarations,
            .handle_buf = &buffers.handle,
        };
        try testing.expectEqual(null, SidecarAnswer.parse_route_result(
            &slot,
            data.written(),
            message,
            1,
        ));
        try testing.expectEqual(App.Operation.create_order, slot.operation);
        try testing.expectEqual(order_id, message.id);
        try list.append(try result_frame(
            arena,
            buf,
            1,
            flag,
            data.written(),
            .route,
            if (flag == .success)
                "route_prefetch's answer: the route result and declarations"
            else
                "handle_render's answer, rerouted: another action's route accepted",
        ));
    }
    try list.append(try result_frame(
        arena,
        buf,
        1,
        .route_declined,
        "",
        .route,
        "route_declined: no route accepted the request",
    ));
    {
        var data: Bytes = .{ .buf = &data_buf };
        declarations_write(&data, list_sql);
        var slot: SidecarAnswer.Slot = .{
            .declarations_buf = &buffers.declarations,
            .handle_buf = &buffers.handle,
            .operation = .create_order,
            .is_mutation = true,
            .worker_completes_op = 1,
        };
        try testing.expectEqual(null, SidecarAnswer.parse_submitted_prefetch(
            &slot,
            data.written(),
            1,
        ));
        try list.append(try result_frame(
            arena,
            buf,
            5,
            .success,
            data.written(),
            .declarations,
            "submitted_prefetch's answer: declarations alone",
        ));
    }
    for (handle_answers) |answer| {
        var data: Bytes = .{ .buf = &data_buf };
        answer.write(&data);
        var slot: SidecarAnswer.Slot = .{
            .declarations_buf = &buffers.declarations,
            .handle_buf = &buffers.handle,
            .operation = answer.operation,
            .is_mutation = answer.operation.is_mutation(),
            .items_kept = true,
            .items_placeable = true,
        };
        try testing.expectEqual(null, SidecarAnswer.parse_handle_answer(&slot, data.written(), 1));
        try testing.expectEqual(answer.writes.len, slot.handle_write_count);
        try testing.expectEqual(answer.dispatches.len, slot.handle_dispatch_count);
        try testing.expectEqual(answer.items.len, slot.handle_item_count);
        try list.append(try result_frame(
            arena,
            buf,
            3,
            .success,
            data.written(),
            .handle,
            answer.name,
        ));
    }
    // A failure of each class (protocol 26): `[class][text]`.
    const Failure = struct { class: protocol.FailureClass, text: []const u8, name: []const u8 };
    const failures = [_]Failure{
        .{
            .class = .threw,
            .text = "[handle] .create_order threw: TypeError: x is undefined",
            .name = "failure, threw: the CALL failed, its reason for the log",
        },
        .{
            .class = .assertion,
            .text = "[handle] .create_order: assertion failed (handlers/orders.ts:41:3)",
            .name = "failure, assertion: the SDK's assert was given false; where, for the log",
        },
        .{
            .class = .limit,
            .text = "[handle] .create_order: db.execute: more than writes_max (21) writes",
            .name = "failure, limit: the SDK refused a limit at the call, named",
        },
        .{
            .class = .call_unreadable,
            .text = "a CALL's seed is all zeros: no operation's",
            .name = "failure, call_unreadable: the SDK could not read the CALL",
        },
    };
    for (failures) |failure| {
        var failure_data: Bytes = .{ .buf = &data_buf };
        failure_data.byte(@intFromEnum(failure.class));
        failure_data.slice(failure.text);
        const parsed = protocol.parse_failure(failure_data.written()).?;
        try testing.expectEqual(failure.class, parsed.class);
        try list.append(try result_frame(
            arena,
            buf,
            3,
            .failure,
            failure_data.written(),
            .handle,
            failure.name,
        ));
    }

    // A worker's RESULTs, by the writer the simulator answers with.
    const worker_results = [_]struct { name: []const u8, result: protocol.WorkerResult }{
        .{ .name = "a worker's RESULT: it named no action", .result = .none },
        .{ .name = "a worker's RESULT: it named an action", .result = .{ .named = .{
            .operation = @intFromEnum(App.Operation.complete_order),
            .id = order_id,
            .data = "{\"charge\":\"ch_1\",\"amount\":4999}",
        } } },
        .{ .name = "a worker's RESULT: it threw", .result = .{ .failed = .{
            .class = .threw,
            .text = "Error: card declined",
        } } },
        .{ .name = "a worker's RESULT: an assertion failed", .result = .{ .failed = .{
            .class = .assertion,
            .text = "assertion failed (workers/charge.ts:12:5)",
        } } },
    };
    for (worker_results) |entry| {
        const len = protocol.build_worker_result(&data_buf, entry.result);
        const frame = try result_frame(
            arena,
            buf,
            6,
            @enumFromInt(data_buf[0]),
            data_buf[1..len],
            .worker,
            entry.name,
        );
        try testing.expect(protocol.parse_worker_result(frame.bytes[9..]) != null);
        var worker = frame;
        worker.over = "workers";
        try list.append(worker);
    }
    {
        // [query_id: u16 BE][sql_len][sql][mode][param_count][params].
        var payload: Bytes = .{ .buf = &data_buf };
        payload.int(u16, 0, .big);
        payload.text16("SELECT id, inventory FROM products WHERE id = ?1 AND price_cents > ?2");
        payload.byte(@intFromEnum(protocol.QueryMode.query));
        payload.byte(2);
        payload.value(.{ .text = product_hex });
        payload.value(.{ .float = 12.5 });
        const len = shm_process.frame_write(
            buf,
            @intFromEnum(protocol.CallTag.query),
            6,
            payload.written(),
        );
        const frame = protocol.parse_sidecar_frame(buf[0..len]).?;
        const query = protocol.parse_query_payload(frame.payload).?;
        try testing.expect(protocol.skip_params(query.params_buf, 0, query.param_count).? ==
            query.params_buf.len);
        try list.append(.{
            .name = "QUERY: a worker's db.query",
            .from = "process",
            .over = "workers",
            .bytes = try arena.dupe(u8, buf[0..len]),
        });
    }
}

/// Two queries, each under its key: one row by an id, and every row of
/// a list of ids, one parameter (a JSON array, read with `json_each`).
fn declarations_write(data: *Bytes, list_sql: []const u8) void {
    data.byte(2);
    data.byte(@intFromEnum(protocol.QueryMode.query));
    data.statement("SELECT id, status FROM orders WHERE id = ?1", &.{.{ .text = product_hex }});
    data.byte(@intFromEnum(protocol.QueryMode.query_all));
    data.statement(list_sql, &.{.{ .text = "[\"" ++ product_hex ++ "\"]" }});
    data.byte(2);
    data.text8("order");
    data.byte(@intFromEnum(protocol.QueryMode.query));
    data.text8("products");
    data.byte(@intFromEnum(protocol.QueryMode.query_all));
}

fn result_frame(
    arena: std.mem.Allocator,
    buf: []u8,
    request_id: u64,
    flag: protocol.ResultFlag,
    data: []const u8,
    answers: Answers,
    name: []const u8,
) !Frame {
    const len = protocol.build_result(buf, request_id, flag, data).?;
    const frame = protocol.parse_sidecar_frame(buf[0..len]).?;
    try testing.expectEqual(protocol.CallTag.result, frame.tag);
    try testing.expectEqual(flag, protocol.parse_result_payload(frame.payload).?.flag);
    return .{
        .name = name,
        .from = "process",
        .over = "requests",
        .answers = answers,
        .bytes = try arena.dupe(u8, buf[0..len]),
    };
}

const HandleAnswer = struct {
    name: []const u8,
    operation: App.Operation,
    status: []const u8,
    session: protocol.SessionByte,
    keep: bool = false,
    writes: []const Write = &.{},
    dispatches: []const Dispatch = &.{},
    items: []const Item = &.{},

    const Write = struct {
        rows: protocol.RowsKind = .unstated,
        count: u32 = 0,
        sql: []const u8,
        params: []const protocol.Value,
    };
    const Dispatch = struct { name: []const u8, id: u128, body: []const u8 };
    const Item = struct { kind: protocol.ItemKind, bytes: []const u8 };

    fn write(answer: *const HandleAnswer, data: *Bytes) void {
        data.text16(answer.status);
        data.byte(@intFromEnum(answer.session));
        if (answer.session.names_user()) data.int(u128, user, .little);
        data.byte(@intFromBool(answer.keep));
        data.byte(@intCast(answer.writes.len));
        for (answer.writes) |w| {
            data.byte(@intFromEnum(w.rows));
            data.int(u32, w.count, .big);
        }
        for (answer.writes) |w| data.statement(w.sql, w.params);
        data.byte(@intCast(answer.dispatches.len));
        for (answer.dispatches) |d| {
            data.text8(d.name);
            data.int(u16, @intCast(16 + d.body.len), .big);
            data.int(u128, d.id, .little);
            data.slice(d.body);
        }
        data.byte(@intCast(answer.items.len));
        for (answer.items) |item| {
            data.byte(@intFromEnum(item.kind));
            data.int(u32, @intCast(item.bytes.len), .big);
            data.slice(item.bytes);
        }
    }
};

const handle_answers = [_]HandleAnswer{
    .{
        .name = "handle_render's answer: every part " ++
            "(sign-in, writes, a dispatch, each kind of item)",
        .operation = .create_order,
        .status = "ok",
        .session = .sign_in,
        .writes = &.{
            .{
                .rows = .exactly,
                .count = 1,
                .sql = "INSERT INTO orders (id, total_cents, weight, note, receipt) " ++
                    "VALUES (?1, ?2, ?3, ?4, ?5)",
                .params = &.{
                    .{ .text = "0102030405060708090a0b0c0d0e0f10" }, .{ .integer = 4999 },
                    .{ .float = 1.05 },                              .{ .null = {} },
                    .{ .blob = &.{ 0x00, 0xff } },
                },
            },
            .{
                .rows = .any,
                .sql = "UPDATE products SET inventory = inventory - ?1 WHERE id = ?2",
                .params = &.{ .{ .integer = 3 }, .{ .text = product_hex } },
            },
            .{ .sql = "INSERT INTO order_log (order_id) VALUES (?1)", .params = &.{
                .{ .text = "0102030405060708090a0b0c0d0e0f10" },
            } },
        },
        .dispatches = &.{.{
            .name = "charge_payment",
            .id = order_id,
            .body = "{\"order\":\"0102030405060708090a0b0c0d0e0f10\",\"amount\":4999}",
        }},
        .items = &.{
            .{ .kind = .html, .bytes = "<p id=\"o\">Placed \u{2713}</p>\n" },
            .{
                .kind = .js,
                .bytes = "{\"code\":\"f(n)\",\"values\":{\"n\":1,\"s\":\"\\u003c/b\\u003e\"}}",
            },
            .{ .kind = .signals, .bytes = "{\"count\":3,\"ok\":true,\"label\":\"x\"}" },
            .{ .kind = .append, .bytes = "#orders\n<li id=\"o1\">one</li>" },
            .{ .kind = .prepend, .bytes = "ul > li:first-child\n<b>new</b>" },
            .{ .kind = .before, .bytes = "[data-row=\"7\"]\n<hr>" },
            .{ .kind = .after, .bytes = ".cart\n" },
            .{ .kind = .remove, .bytes = "#row-2" },
        },
    },
    .{
        .name = "handle_render's answer: a refusal that keeps its write, signed out",
        .operation = .create_order,
        .status = "insufficient_inventory",
        .session = .sign_out,
        .keep = true,
        .writes = &.{.{ .sql = "INSERT INTO order_log (order_id) VALUES (?1)", .params = &.{
            .{ .text = "0102030405060708090a0b0c0d0e0f10" },
        } }},
        .items = &.{.{ .kind = .html, .bytes = "<p>Out of stock</p>" }},
    },
    .{
        .name = "handle_render's answer: a revoke, and a sign-in after it",
        .operation = .create_order,
        .status = "ok",
        .session = .revoke_sign_in,
    },
    .{
        .name = "handle_render's answer: a read, no change, a page of two pieces",
        .operation = .get_product,
        .status = "not_found",
        .session = .none,
        .items = &.{
            .{ .kind = .html, .bytes = "<h1>Not found</h1>" },
            .{ .kind = .html, .bytes = "" },
        },
    },
};

fn json_write(arena: std.mem.Allocator, frames: []const Frame) ![]const u8 {
    var out = std.ArrayList(u8).init(arena);
    var orders = Orders.init(arena);
    const writer = out.writer();
    try writer.print("{{\n  \"description\": \"Every frame of the wire, as hex and field by " ++
        "field, written by src/framework/wire_vectors.zig from the server's own builders " ++
        "and checked " ++
        "by its own readers. A field's at and size are bytes of the frame. Encodings: u8; " ++
        "u16, u32, u64 BE as numbers (64 bits as a decimal string); u128 LE and BE as 32 hex " ++
        "digits of the number; i64 LE as a decimal string; f64 LE as the 16 hex digits of " ++
        "its bits; bytes as hex, with text when UTF-8. crc is the shared memory's CRC32 of " ++
        "the frame's length (u32 LE) and then its bytes; socket_header, the control " ++
        "socket's header before a frame sent on it (the length u32 BE, then that CRC u32 LE). " ++
        "byte_order: every field's " ++
        "encoding, by its name without indices.\",\n" ++
        "  \"protocol_version\": {d},\n  \"frames\": [", .{protocol.protocol_version});
    for (frames, 0..) |frame, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.print("\n    {{\"name\": \"{s}\", \"from\": \"{s}\", \"over\": \"{s}\", ", .{
            frame.name, frame.from, frame.over,
        });
        if (frame.answers) |answers| {
            try writer.print("\"answers\": \"{s}\", ", .{@tagName(answers)});
        }
        const len: u32 = @intCast(frame.bytes.len);
        const crc = shm_layout.crc_frame(len, frame.bytes);
        try writer.print("\"length\": {d}, \"crc\": {d}, ", .{ len, crc });
        if (std.mem.eql(u8, frame.over, "socket")) {
            // The control socket's framing (`message_bus.zig`, its send):
            // the length big-endian, then the same CRC little-endian.
            var header: [8]u8 = undefined;
            std.mem.writeInt(u32, header[0..4], len, .big);
            std.mem.writeInt(u32, header[4..8], crc, .little);
            try writer.print("\"socket_header\": \"{s}\", ", .{std.fmt.fmtSliceHexLower(&header)});
        }
        try writer.print("\n     \"hex\": \"{s}\",\n     \"fields\": [", .{
            std.fmt.fmtSliceHexLower(frame.bytes),
        });
        var walk: Walk = .{ .bytes = frame.bytes, .out = &out, .orders = &orders, .arena = arena };
        try walk_frame(&walk, frame.answers);
        try writer.writeAll("]}");
    }
    try writer.writeAll("\n  ],\n  \"byte_order\": {");
    for (orders.keys(), orders.values(), 0..) |key, encoding, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.print("\n    \"{s}\": \"{s}\"", .{ key, encoding.name() });
    }
    try writer.writeAll("\n  }\n}\n");
    return out.items;
}

test "wire vectors: every frame, built and read by the server, is the committed one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const frames = try frames_build(arena);
    // Every kind: CALLs of both regions, answers of every flag and kind.
    try testing.expect(frames.len >= 20);
    const written = try json_write(arena, frames);
    try @import("vectors.zig").check(vectors_path, .text, written);
}

// =====================================================================
// JSON, by the field it is written in (`packages/vectors/json_vectors.json`).
//
// Each document is put where it goes, and read by the server's own
// reader of that place: a render's js and signals item in a handle
// answer (`item_check` and `json_validate.zig`), a dispatch's body in a
// handle answer (`json_check.zig`), a worker's named data in its RESULT
// (`parse_worker_result`, then `json_check.valid` as `server_workers.zig`
// checks it). `json_check` is the checker alone, for its depth, which no
// body within the wire's sizes can reach. `canonical`: how an SDK
// writes a string in an item (`JSON.stringify`, then `<`, U+2028,
// U+2029 and DEL escaped), each read back by `std.json` as the string.
// `generated`: documents a seeded PRNG makes from these, near the
// readers' edges, each read in every field as the others are.
// =====================================================================

const JsonField = enum { items_js, items_signals, dispatch_body, worker_data, json_check };

fn json_accepted(
    field: JsonField,
    document: []const u8,
    buffers: *SidecarAnswer.Slot.Buffers,
) !bool {
    var data_buf: [8192]u8 = undefined;
    var data: Bytes = .{ .buf = &data_buf };
    switch (field) {
        .json_check => return @import("json_check.zig").valid(document),
        .worker_data => {
            data.byte(@intFromEnum(protocol.ResultFlag.success));
            data.int(u16, @intFromEnum(App.Operation.complete_order), .big);
            data.int(u128, order_id, .little);
            data.slice(document);
            const result = protocol.parse_worker_result(data.written()) orelse return false;
            return @import("json_check.zig").valid(result.named.data);
        },
        .items_js, .items_signals, .dispatch_body => {},
    }
    const dispatches: []const HandleAnswer.Dispatch = &.{.{
        .name = "charge_payment",
        .id = order_id,
        .body = document,
    }};
    const items: []const HandleAnswer.Item = &.{.{
        .kind = if (field == .items_js) .js else .signals,
        .bytes = document,
    }};
    const answer: HandleAnswer = .{
        .name = "",
        .operation = .create_order,
        .status = "ok",
        .session = .none,
        .dispatches = if (field == .dispatch_body) dispatches else &.{},
        .items = if (field == .dispatch_body) &.{} else items,
    };
    answer.write(&data);
    var slot: SidecarAnswer.Slot = .{
        .declarations_buf = &buffers.declarations,
        .handle_buf = &buffers.handle,
        .operation = answer.operation,
        .is_mutation = true,
        .items_kept = true,
        .items_placeable = true,
    };
    const refusal = SidecarAnswer.parse_handle_answer(&slot, data.written(), 1) orelse return true;
    // Refused as a broken protocol, never for another reason.
    try testing.expectEqual(SidecarAnswer.Refusal.violation, refusal);
    return false;
}

const json_documents = [_]struct { name: []const u8, document: []const u8 }{
    .{ .name = "an empty object", .document = "{}" },
    .{ .name = "names to scalars", .document = "{\"a\":1,\"b\":\"x\",\"c\":true,\"d\":false}" },
    .{
        .name = "a js item's two members",
        .document = "{\"code\":\"f(v)\",\"values\":{\"v\":[1,{\"w\":null}]}}",
    },
    .{
        .name = "a js item's members in the other order",
        .document = "{\"values\":{},\"code\":\"f()\"}",
    },
    .{
        .name = "a js item with a third member",
        .document = "{\"code\":\"f()\",\"values\":{},\"x\":1}",
    },
    .{
        .name = "a js item's code twice",
        .document = "{\"code\":\"f()\",\"code\":\"g()\",\"values\":{}}",
    },
    .{ .name = "a js item's code not a string", .document = "{\"code\":1,\"values\":{}}" },
    .{
        .name = "a js item's name written with an escape",
        .document = "{\"\\u0063ode\":\"f()\",\"values\":{}}",
    },
    .{ .name = "a name repeated", .document = "{\"a\":1,\"a\":2}" },
    .{ .name = "a null", .document = "{\"a\":null}" },
    .{ .name = "an object inside", .document = "{\"a\":{\"b\":1}}" },
    .{ .name = "an array", .document = "[1,\"2\",[3]]" },
    .{ .name = "a string", .document = "\"text\"" },
    .{ .name = "a number", .document = "-1.5e+3" },
    .{ .name = "null", .document = "null" },
    .{ .name = "white space around", .document = " \t\r\n{\"a\":1}\n" },
    .{ .name = "a < in a string", .document = "{\"a\":\"<b>\"}" },
    .{ .name = "a < escaped", .document = "{\"a\":\"\\u003cb>\"}" },
    .{ .name = "U+2028 and U+2029 as they are", .document = "{\"a\":\"\u{2028}\u{2029}\"}" },
    .{ .name = "DEL as it is", .document = "{\"a\":\"\x7f\"}" },
    .{ .name = "DEL escaped", .document = "{\"a\":\"\\u007f\"}" },
    .{ .name = "a line feed in a string", .document = "{\"a\":\"a\nb\"}" },
    .{ .name = "every escape", .document = "{\"a\":\"\\\"\\\\\\/\\b\\f\\n\\r\\t\\u00e9\"}" },
    .{ .name = "an escape that is not one", .document = "{\"a\":\"\\x41\"}" },
    .{ .name = "a surrogate pair escaped", .document = "{\"a\":\"\\ud83d\\ude00\"}" },
    .{ .name = "a lone high surrogate escaped", .document = "{\"a\":\"\\ud83d\"}" },
    .{ .name = "a lone low surrogate escaped", .document = "{\"a\":\"\\ude00\"}" },
    .{ .name = "UTF-8 that is not", .document = "{\"a\":\"\xff\"}" },
    .{ .name = "a byte order mark before it", .document = "\u{feff}{}" },
    .{ .name = "negative zero and an exponent past a float", .document = "{\"a\":-0,\"b\":1e400}" },
    .{ .name = "a leading zero", .document = "{\"a\":01}" },
    .{ .name = "a point with no digit after it", .document = "{\"a\":1.}" },
    .{ .name = "a point with no digit before it", .document = "{\"a\":.5}" },
    .{ .name = "NaN", .document = "{\"a\":NaN}" },
    .{ .name = "a comma after the last", .document = "{\"a\":1,}" },
    .{ .name = "single quotes", .document = "{'a':1}" },
    .{ .name = "two documents", .document = "{}{}" },
    .{ .name = "nothing", .document = "" },
    .{ .name = "nested 16 deep, the most for an item", .document = "{\"code\":\"\",\"values\":" ++
        "{\"a\":" ** 14 ++ "{}" ++ "}" ** 14 ++ "}" },
    .{ .name = "nested 17 deep", .document = "{\"code\":\"\",\"values\":" ++
        "{\"a\":" ** 15 ++ "{}" ++ "}" ** 15 ++ "}" },
};

/// A string as an SDK writes it in an item: `JSON.stringify`'s escapes
/// (`"`, `\`, the control bytes, `\b \f \n \r \t` by name and the rest
/// as `\u00XX`), then `<`, U+2028, U+2029 and DEL as `\uXXXX`.
fn json_canonical_write(text: []const u8, writer: anytype) !void {
    try writer.writeAll("\"");
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (std.mem.startsWith(u8, text[index..], "\u{2028}") or
            std.mem.startsWith(u8, text[index..], "\u{2029}"))
        {
            try writer.print("\\u{x:0>4}", .{try std.unicode.utf8Decode(text[index..][0..3])});
            index += 3;
            continue;
        }
        switch (byte) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            0x08 => try writer.writeAll("\\b"),
            0x0c => try writer.writeAll("\\f"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x00...0x07, 0x0b, 0x0e...0x1f, '<', 0x7f => try writer.print("\\u{x:0>4}", .{byte}),
            else => try writer.writeByte(byte),
        }
        index += 1;
    }
    try writer.writeAll("\"");
}

const json_canonical_strings = [_]struct { name: []const u8, text: []const u8 }{
    .{ .name = "plain", .text = "Saved" },
    .{ .name = "a quote and a backslash", .text = "a\"b\\c" },
    .{ .name = "control bytes by name, the rest as \\u00XX", .text = "\x08\x0c\n\r\t\x00\x1f" },
    .{ .name = "a < and a closing script", .text = "</script><!--" },
    .{ .name = "U+2028, U+2029 and DEL", .text = "\u{2028}\u{2029}\x7f" },
    .{ .name = "other text as it is", .text = "caf\u{e9} \u{1f600} / >" },
};

test "json vectors: each document, read where it is written, as committed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const buffers = try arena.create(SidecarAnswer.Slot.Buffers);
    var out = std.ArrayList(u8).init(arena);
    const writer = out.writer();
    try writer.writeAll("{\n  \"description\": \"JSON documents, each read by the server " ++
        "where it " ++
        "is written: items_js and items_signals, a render's js and signals item (at most 16 " ++
        "deep, no control byte and no < anywhere); dispatch_body, a dispatch's body; " ++
        "worker_data, the data a worker's run names an action with (both RFC 8259, a lone " ++
        "surrogate's escape taken); json_check, that checker alone (4096 deep at most). true " ++
        "is taken. canonical: a string as an SDK writes it in an item. generated: documents " ++
        "made from these by a seeded PRNG, near the readers' edges, each read in every " ++
        "field. Written by src/framework/wire_vectors.zig.\",\n  \"documents\": [");
    var refused = std.EnumArray(JsonField, u32).initFill(0);
    for (json_documents, 0..) |row, index| {
        try writer.print("{s}\n    {{\"name\": \"{s}\", \"hex\": \"{s}\"", .{
            if (index > 0) "," else "", row.name, std.fmt.fmtSliceHexLower(row.document),
        });
        if (std.unicode.utf8ValidateSlice(row.document)) {
            try writer.writeAll(", \"text\": ");
            try std.json.stringify(row.document, .{}, writer);
        }
        for (std.enums.values(JsonField)) |field| {
            const accepted = try json_accepted(field, row.document, buffers);
            if (!accepted) refused.getPtr(field).* += 1;
            try writer.print(", \"{s}\": {}", .{ @tagName(field), accepted });
        }
        try writer.writeAll("}");
    }
    // The checker's own depth: 4096 taken, one more refused.
    for ([_]u32{ 4096, 4097 }) |depth| {
        const document = try arena.alloc(u8, 2 * depth);
        @memset(document[0..depth], '[');
        @memset(document[depth..], ']');
        try testing.expectEqual(depth == 4096, @import("json_check.zig").valid(document));
        try writer.print(",\n    {{\"name\": \"arrays nested {d} deep\", \"repeat\": " ++
            "{{\"open\": \"[\", \"close\": \"]\", \"times\": {d}}}, \"json_check\": {}}}", .{
            depth, depth, depth == 4096,
        });
    }
    // Both spaces, for every field.
    for (std.enums.values(JsonField)) |field| {
        try testing.expect(refused.get(field) > 0);
        try testing.expect(refused.get(field) < json_documents.len);
    }
    try writer.writeAll("\n  ],\n  \"canonical\": [");
    for (json_canonical_strings, 0..) |row, index| {
        var written = std.ArrayList(u8).init(arena);
        try json_canonical_write(row.text, written.writer());
        // It reads back as the string, and an item may hold it.
        const parsed = try std.json.parseFromSliceLeaky([]const u8, arena, written.items, .{});
        try testing.expectEqualStrings(row.text, parsed);
        const document = try std.fmt.allocPrint(arena, "{{\"a\":{s}}}", .{written.items});
        try testing.expect(try json_accepted(.items_signals, document, buffers));
        try writer.print("{s}\n    {{\"name\": ", .{if (index > 0) "," else ""});
        try std.json.stringify(row.name, .{}, writer);
        try writer.writeAll(", \"string\": ");
        try std.json.stringify(row.text, .{}, writer);
        try writer.writeAll(", \"written\": ");
        try std.json.stringify(written.items, .{}, writer);
        try writer.writeAll("}");
    }
    // Near the edges of every reader: each read where it is written.
    try writer.writeAll("\n  ],\n  \"generated\": [");
    var prng = stdx.PRNG.from_seed(json_generated_seed);
    var generated_refused = std.EnumArray(JsonField, u32).initFill(0);
    for (0..json_generated_count) |index| {
        var document_buf: [json_generated_size_max]u8 = undefined;
        const document = json_generate(&prng, &document_buf);
        try writer.print("{s}\n    {{\"hex\": \"{s}\"", .{
            if (index > 0) "," else "", std.fmt.fmtSliceHexLower(document),
        });
        for (std.enums.values(JsonField)) |field| {
            const accepted = try json_accepted(field, document, buffers);
            if (!accepted) generated_refused.getPtr(field).* += 1;
            try writer.print(", \"{s}\": {}", .{ @tagName(field), accepted });
        }
        try writer.writeAll("}");
    }
    for (std.enums.values(JsonField)) |field| {
        try testing.expect(generated_refused.get(field) > 0);
        try testing.expect(generated_refused.get(field) < json_generated_count);
    }
    try writer.writeAll("\n  ]\n}\n");
    try @import("vectors.zig").check("packages/vectors/json_vectors.json", .text, out.items);
}

/// `generated`: documents a PRNG makes from `json_documents`, each
/// changed one to three times by a piece of JSON, a byte that some
/// reader refuses, or a byte taken away, so that most fall near an
/// edge of some reader. The seed is fixed: the file is the same on
/// every run, and an SDK's fuzzer holds its reader to the server's
/// verdict on each.
const json_generated_count = 512;
const json_generated_seed = 0x6b69_7373_6c79_6a73;
const json_generated_changes_max = 3;
const json_generated_pieces = [_][]const u8{
    "{",        "}",       "[",     "]",       "\"",       ",",          ":",
    " ",        "\t",      "\n",    "\\",      "\\u",      "\\ud83d",    "\\ude00",
    "\\u0041",  "\\u003c", "<",     "\x7f",    "\x01",     "0",          "-",
    ".",        "e",       "1e400", "-0",      "true",     "null",       "\u{2028}",
    "\u{feff}", "\xc3",    "\xff",  "{\"a\":", "\"code\"", "\"values\"",
};
/// What a string may hold, and what some reader refuses in one.
const json_generated_text = [_][]const u8{
    "a",       "\\u00e9", "\\ud83d\\ude00", "\\ud83d", "\\ude00",   "\u{2028}", "\x7f",
    "<",       "\\n",     "\\/",            "\u{e9}",  "\u{1f600}", "\\\"",     "\\u0000",
    "\\uD83D", "\\uDe00", "\\x",            "\t",
};
const json_generated_size_max = size_max: {
    var longest: usize = 0;
    for (json_documents) |row| longest = @max(longest, row.document.len);
    var piece_longest: usize = 0;
    for (json_generated_pieces ++ json_generated_text) |piece| {
        piece_longest = @max(piece_longest, piece.len);
    }
    break :size_max longest + json_generated_changes_max * piece_longest;
};

/// A quote of `document` that opens a string (after `{`, `[`, `,`, `:`
/// or nothing, white space aside), picked at random; null for none.
fn json_string_opening(document: []const u8, prng: *stdx.PRNG) ?usize {
    var openings: [json_generated_size_max]u32 = undefined;
    var count: u32 = 0;
    var before: u8 = '[';
    for (document, 0..) |byte, at| {
        if (byte == '"' and std.mem.indexOfScalar(u8, "{[,:", before) != null) {
            openings[count] = @intCast(at);
            count += 1;
        }
        if (!std.ascii.isWhitespace(byte)) before = byte;
    }
    if (count == 0) return null;
    return openings[prng.index(openings[0..count])];
}

fn json_generate(prng: *stdx.PRNG, buf: *[json_generated_size_max]u8) []const u8 {
    // Mostly from a document that is JSON, so that a change lands near
    // an edge rather than past one.
    var base = json_documents[prng.index(&json_documents)].document;
    for (0..json_documents.len) |_| {
        if (prng.chance(stdx.PRNG.ratio(1, 4)) or @import("json_check.zig").valid(base)) break;
        base = json_documents[prng.index(&json_documents)].document;
    }
    var len: usize = base.len;
    stdx.copy_disjoint(.exact, u8, buf[0..len], base);
    const changes = prng.range_inclusive(u32, 1, json_generated_changes_max);
    for (0..changes) |_| {
        var at = prng.int_inclusive(usize, len);
        const change = prng.chances(.{
            .piece = 2,
            .byte_taken = 1,
            .byte_changed = 1,
            .text_piece = 4,
        });
        const piece = if (change == .text_piece)
            json_generated_text[prng.index(&json_generated_text)]
        else
            json_generated_pieces[prng.index(&json_generated_pieces)];
        switch (change) {
            // A piece put in.
            .piece => {},
            .byte_taken => {
                if (at < len) {
                    stdx.copy_left(.exact, u8, buf[at .. len - 1], buf[at + 1 .. len]);
                    len -= 1;
                }
                continue;
            },
            // A byte made a piece's first.
            .byte_changed => {
                if (at < len) buf[at] = piece[0];
                continue;
            },
            // A string's piece put in where a string opens: most stay
            // JSON.
            .text_piece => if (json_string_opening(buf[0..len], prng)) |quote| {
                at = quote + 1;
            },
        }
        assert(at <= len);
        assert(len + piece.len <= buf.len);
        stdx.copy_right(.exact, u8, buf[at + piece.len .. len + piece.len], buf[at..len]);
        stdx.copy_disjoint(.exact, u8, buf[at..][0..piece.len], piece);
        len += piece.len;
    }
    return buf[0..len];
}
