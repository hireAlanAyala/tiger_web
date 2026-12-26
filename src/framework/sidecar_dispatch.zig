//! Sidecar dispatch: the layouts of the CALLs to a sidecar's request
//! process, each with the function that builds its frame where it is
//! sent, in the slot's request area of the shared memory
//! (`shm_bus.get_slot_request_buf`): `HandleRenderType.build_frame`,
//! `build_route_prefetch_frame` and `build_submitted_prefetch_frame`.
//!
//! The state machine and pipeline live in framework/server.zig
//! (PipelineSlot.sidecar + commit_dispatch loop).

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const http = @import("http.zig");

/// The request a handler's `route` runs on. Sent with a handle_render
/// CALL when the server matched the route pattern itself and has not
/// run `route`: the sidecar runs it before `handle`, in the same round
/// trip. The path includes the query string.
///
/// To stay at one round trip the server has already run the
/// operation's prefetch queries, on parameters it took from the
/// request itself, before `route` could say what the id and body are.
/// `params` is what it gave them, so that the sidecar can check them
/// against what `route` returns and refuse the rows if they differ:
///
///   [query_count:1] then per query [param_count:1][params...]
///
/// each param in the row format's encoding (`protocol.TypeTag`).
pub const Route = struct {
    method: http.Method,
    path: []const u8,
    params: []const u8,
};

/// The most bytes of query parameters a handle_render CALL carries for
/// that check. An operation whose parameters do not fit takes two
/// round trips.
pub const handle_render_params_max = 1024;

const handle_render_name = "handle_render";

/// The bytes of a CALL's header, before its args:
/// [tag:1][request_id:8 BE][name_len:2 BE][name]
/// (`protocol.write_call_header`).
pub fn call_header_size(comptime name: []const u8) usize {
    comptime assert(name.len <= protocol.function_name_max);
    return 1 + 8 + 2 + name.len;
}

const handle_render_header_size = call_header_size(handle_render_name);

/// The handle_render CALL of a project whose message body is at most
/// `body_max` bytes (the binding's `body_max`): the body a CALL carries
/// is the message's, the request's own bytes on one trip and the body
/// `route` returned on two. Its room for rows shrinks as the body limit
/// grows: the args' fixed part holds a body of `body_max` bytes.
pub fn HandleRenderType(comptime body_max: u32) type {
    return struct {
        /// Everything in handle_render args except the row sets, at its
        /// largest: [context:92][operation:2][id:16][route_len:2][method:1]
        /// [path][params_len:2][params][body_len:2][body][row_set_count:1].
        const args_fixed_max = protocol.operation_context_size + 2 + 16 + 2 + 1 +
            http.max_header_size + 2 + handle_render_params_max + 2 + body_max + 1;

        /// The most row-set bytes a handle_render CALL can carry: every row
        /// set of a request's prefetch, one trip or two, together.
        /// What it bounds: the rows the server reads for a request before the
        /// sidecar's `handle`; prefetch serializes into a buffer of exactly
        /// this size (`rows_buf` in `server.zig`), so a frame built from it
        /// always fits the SHM slot.
        /// Why this number: what is left of a frame (`protocol.frame_max`,
        /// 262,144) after the CALL's header (24) and the rest of its args at
        /// their largest (9,334 bytes and the body limit: the operation's
        /// context, a path of a whole header, a body of `body_max`, the
        /// parameters the 1-RT check carries). At the default body limit
        /// (`http.body_max`, 4,096) that is 248,690 bytes: three values of
        /// `protocol.cell_value_max` fit, with their tags and lengths; four
        /// do not. Each byte a project adds to its body limit is a byte
        /// less here: at the highest limit (`http.body_max_ceiling`,
        /// 65,535) the room is 187,251 bytes, and two such values fit, not
        /// three.
        /// What rows over it get: the query whose rows reach past it fails,
        /// and the request with it, with nothing applied; never a row set cut
        /// short, nor a query left out. On one trip that query was a guess
        /// run before `route`: the request goes to two trips, where the
        /// handler's own declaration runs and its failure is final.
        /// Who checks: `Storage.query_raw`, given what is left of the buffer,
        /// with a warning of the bytes it needed at least; then the server,
        /// naming the operation and the room (`execute_prefetch_query`,
        /// `execute_prefetch_queries` in `server.zig`). A worker's query has
        /// its own room, a QUERY_RESULT's frame, checked the same way.
        pub const rows_max = protocol.frame_max -
            handle_render_header_size - args_fixed_max;

        /// The most bytes of handle_render args: with the header, a frame.
        pub const args_max = args_fixed_max + rows_max;

        comptime {
            // route_len is a u16 and counts the method byte.
            assert(1 + http.max_header_size <= std.math.maxInt(u16));
            assert(body_max > 0);
            assert(body_max <= std.math.maxInt(u16));
            assert(handle_render_params_max <= std.math.maxInt(u16));
            assert(rows_max > protocol.frame_max / 2);
            // At any body limit, at least two of the longest values fit.
            const value_max_encoded = 1 + 2 + protocol.cell_value_max;
            assert(2 * value_max_encoded < rows_max);
            assert(handle_render_header_size + args_max == protocol.frame_max);
        }

        /// What a handle_render CALL carries. Its fields are many and two
        /// are integers a caller could swap: named, not positional.
        pub const Args = struct {
            /// The operation's context (`protocol.operation_context_size`):
            /// its time, who is asking (zeros for a cron's run) and its
            /// seed.
            context: protocol.OperationContext,
            operation: protocol.OperationValue,
            id: u128,
            route: ?Route,
            body: []const u8,
            rows_data: []const u8,
            row_set_count: u8,
        };

        /// Build handle_render args. Single definition of the layout, shared
        /// by the 1-RT direct write and the 2-RT second CALL:
        ///
        ///   [now_us:8 BE][visitor:16 LE][user:16 LE][seed:32][operation:2 BE][id:16 LE]
        ///   [route_len:2 BE][method:1][path: route_len - 1]
        ///   [params_len:2 BE][params]
        ///   [body_len:2 BE][body]
        ///   [row_set_count:1][row sets...]
        ///
        /// `route_len` and `params_len` are 0 when `route` is null: the
        /// handler's `route` has already run (2-RT) or there is no request
        /// (a cron's run, an operation a worker's end submitted), and `id`
        /// and `body` are what it was given. Otherwise
        /// `id` and `body` are what the server took from the request to run
        /// prefetch, and the sidecar runs `route` on method, path and body to
        /// produce the handler's own, then checks `params` against them (see
        /// `Route`).
        pub fn build_args(buffer: []u8, args: *const Args) usize {
            assert(args.context.now_us > 0);
            assert(args.operation != 0); // root (0 in every project) is never dispatched.
            assert(args.body.len <= body_max);
            assert(args.rows_data.len <= rows_max);
            const body = args.body;
            const rows_data = args.rows_data;
            var pos: usize = 0;

            pos += protocol.operation_context_write(buffer[pos..], &args.context);
            std.mem.writeInt(protocol.OperationValue, buffer[pos..][0..2], args.operation, .big);
            pos += 2;
            std.mem.writeInt(u128, buffer[pos..][0..16], args.id, .little);
            pos += 16;
            if (args.route) |r| {
                assert(r.path.len > 0);
                assert(r.path[0] == '/');
                assert(r.path.len <= http.max_header_size);
                std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(1 + r.path.len), .big);
                pos += 2;
                buffer[pos] = @intFromEnum(r.method);
                pos += 1;
                stdx.copy_disjoint(.exact, u8, buffer[pos..][0..r.path.len], r.path);
                pos += r.path.len;
                // At least the query count.
                assert(r.params.len > 0);
                assert(r.params.len <= handle_render_params_max);
                std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(r.params.len), .big);
                pos += 2;
                stdx.copy_disjoint(.exact, u8, buffer[pos..][0..r.params.len], r.params);
                pos += r.params.len;
            } else {
                std.mem.writeInt(u16, buffer[pos..][0..2], 0, .big);
                pos += 2;
                std.mem.writeInt(u16, buffer[pos..][0..2], 0, .big);
                pos += 2;
            }
            std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(body.len), .big);
            pos += 2;
            if (body.len > 0) {
                stdx.copy_disjoint(.exact, u8, buffer[pos..][0..body.len], body);
                pos += body.len;
            }
            buffer[pos] = args.row_set_count;
            pos += 1;
            if (rows_data.len > 0) {
                stdx.copy_disjoint(.exact, u8, buffer[pos..][0..rows_data.len], rows_data);
                pos += rows_data.len;
            }

            assert(pos <= args_max);
            return pos;
        }

        /// Build a handle_render CALL frame directly into the SHM slot buffer.
        /// Returns the total frame length.
        pub fn build_frame(buffer: []u8, request_id: u64, args: *const Args) usize {
            assert(buffer.len >= protocol.frame_max);
            var pos = protocol.write_call_header(buffer, request_id, handle_render_name);
            assert(pos == handle_render_header_size);

            pos += build_args(buffer[pos..], args);

            assert(pos <= protocol.frame_max);
            return pos;
        }
    };
}

comptime {
    // The arithmetic beside `rows_max`, at the default body limit and at
    // the highest.
    assert(handle_render_header_size == 24);
    const default = HandleRenderType(http.body_max);
    assert(default.args_fixed_max == 13_430);
    assert(default.args_fixed_max - http.body_max == 9_334);
    assert(default.rows_max == 248_690);
    const value_max_encoded = 1 + 2 + protocol.cell_value_max;
    assert(3 * value_max_encoded < default.rows_max);
    assert(4 * value_max_encoded > default.rows_max);
    const highest = HandleRenderType(http.body_max_ceiling);
    assert(highest.rows_max == 187_251);
    assert(2 * value_max_encoded < highest.rows_max);
    assert(3 * value_max_encoded > highest.rows_max);
}

/// The name of the first CALL of a request of two round trips.
pub const route_prefetch_name = "route_prefetch";

/// What a route_prefetch CALL carries: the first CALL of a request of
/// two round trips, which runs the handlers' `route` and `prefetch` on
/// the request as it came. Named, as handle_render's are.
pub const RoutePrefetch = struct {
    /// The operation's context: its time, who is asking, its seed.
    context: protocol.OperationContext,
    method: http.Method,
    /// The path and its query string.
    path: []const u8,
    /// The request's body, at most the project's `request_body_max`.
    body: []const u8,
};

/// The most bytes of route_prefetch args for a project whose request
/// bodies are at most `request_body_max`: the context, a path of a
/// whole header and the longest body.
pub fn route_prefetch_args_max(comptime request_body_max: u32) usize {
    return protocol.operation_context_size + 1 + 2 + http.max_header_size + 2 + request_body_max;
}

/// Build route_prefetch args: the one definition of the layout, for the
/// server's CALL and for a CALL encoded from text (`call_text.zig`).
///
///   [context:92][method:1][path_len:2 BE][path][body_len:2 BE][body]
pub fn build_route_prefetch_args(buffer: []u8, args: *const RoutePrefetch) usize {
    assert(args.path.len > 0);
    assert(args.path[0] == '/');
    assert(args.path.len <= http.max_header_size);
    assert(args.body.len <= std.math.maxInt(u16));
    assert(buffer.len >= protocol.operation_context_size + 1 + 2 + args.path.len + 2 +
        args.body.len);
    var pos = protocol.operation_context_write(buffer, &args.context);
    buffer[pos] = @intFromEnum(args.method);
    pos += 1;
    std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(args.path.len), .big);
    pos += 2;
    stdx.copy_disjoint(.exact, u8, buffer[pos..][0..args.path.len], args.path);
    pos += args.path.len;
    std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(args.body.len), .big);
    pos += 2;
    if (args.body.len > 0) {
        stdx.copy_disjoint(.exact, u8, buffer[pos..][0..args.body.len], args.body);
        pos += args.body.len;
    }
    return pos;
}

/// Build a route_prefetch CALL frame into the slot's request area.
/// Returns the frame's length. That the longest args fit a frame is the
/// caller's to assert, at compile time: they follow the project's body
/// limit (`route_prefetch_args_max`).
pub fn build_route_prefetch_frame(
    buffer: []u8,
    request_id: u64,
    args: *const RoutePrefetch,
) usize {
    assert(buffer.len >= protocol.frame_max);
    var pos = protocol.write_call_header(buffer, request_id, route_prefetch_name);
    assert(pos == comptime call_header_size(route_prefetch_name));
    pos += build_route_prefetch_args(buffer[pos..], args);
    assert(pos <= protocol.frame_max);
    return pos;
}

/// The name of the first CALL of an operation a worker's end submitted
/// (function 6 of the SDK's `callFunctions`).
pub const submitted_prefetch_name = "submitted_prefetch";

/// What a submitted_prefetch CALL carries: the first of the two trips
/// of an operation a worker's end submitted, the one it named or the
/// worker's failure operation. It enters at the operation's `prefetch`
/// with the id and body it was given, with no route to run: the
/// sidecar answers with the prefetch's declarations, as a
/// route_prefetch CALL's route result holds them, and the server runs
/// them and sends handle_render with no route section. Named, as
/// handle_render's are: two of its fields are integers a caller could
/// swap.
pub const SubmittedPrefetch = struct {
    /// The operation's own context: its time and seed, and no visitor
    /// and no user (zeros), for it has no browser.
    context: protocol.OperationContext,
    operation: protocol.OperationValue,
    id: u128,
    /// The named data, or the failure operation's
    /// `{"worker", "ended", "data"}`; at most the project's body limit.
    body: []const u8,
};

/// The most bytes of submitted_prefetch args for a project whose
/// message bodies are at most `body_max`: the context, the operation,
/// the id and the longest body.
pub fn submitted_prefetch_args_max(comptime body_max: u32) usize {
    comptime assert(body_max > 0);
    comptime assert(body_max <= std.math.maxInt(u16));
    return protocol.operation_context_size + 2 + 16 + 2 + body_max;
}

/// Build submitted_prefetch args: the one definition of the layout, for
/// the server's CALL and for a CALL encoded from text (`call_text.zig`).
///
///   [context:92][operation:2 BE][id:16 LE][body_len:2 BE][body]
pub fn build_submitted_prefetch_args(buffer: []u8, args: *const SubmittedPrefetch) usize {
    assert(args.context.now_us > 0);
    // No browser: a submitted operation is the server's, not a visitor's.
    assert(args.context.visitor == 0);
    assert(args.context.user == 0);
    assert(args.operation != 0); // root (0 in every project) is never submitted.
    assert(args.body.len <= std.math.maxInt(u16));
    const args_len = protocol.operation_context_size + 2 + 16 + 2 + args.body.len;
    assert(buffer.len >= args_len);

    var pos = protocol.operation_context_write(buffer, &args.context);
    std.mem.writeInt(protocol.OperationValue, buffer[pos..][0..2], args.operation, .big);
    pos += 2;
    std.mem.writeInt(u128, buffer[pos..][0..16], args.id, .little);
    pos += 16;
    std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(args.body.len), .big);
    pos += 2;
    if (args.body.len > 0) {
        stdx.copy_disjoint(.exact, u8, buffer[pos..][0..args.body.len], args.body);
        pos += args.body.len;
    }

    assert(pos == args_len);
    return pos;
}

/// Build a submitted_prefetch CALL frame into the slot's request area.
/// Returns the frame's length. That the longest args fit a frame is the
/// caller's to assert, at compile time (`submitted_prefetch_args_max`).
pub fn build_submitted_prefetch_frame(
    buffer: []u8,
    request_id: u64,
    args: *const SubmittedPrefetch,
) usize {
    assert(buffer.len >= protocol.frame_max);
    var pos = protocol.write_call_header(buffer, request_id, submitted_prefetch_name);
    assert(pos == comptime call_header_size(submitted_prefetch_name));
    pos += build_submitted_prefetch_args(buffer[pos..], args);
    assert(pos <= protocol.frame_max);
    return pos;
}

comptime {
    // At the default body limit and at the highest, the args fit a
    // frame with room to spare: the largest body a project can have.
    assert(submitted_prefetch_args_max(http.body_max) == 4_208);
    assert(submitted_prefetch_args_max(http.body_max_ceiling) < protocol.frame_max);
}

// The three frames against `protocol.build_call`, which writes the
// header on its own: what the server builds in place is the frame that
// function would build from the same args.
const testing = struct {
    const allocator = std.testing.allocator;
    const request_id: u64 = 0x0102_0304_0506_0708;
    const body = "{\"name\":\"pear\"}";
    const path = "/products/1?tab=stock";

    fn context(visitor: u128) protocol.OperationContext {
        return .{
            .now_us = 1_765_000_000_123,
            .visitor = visitor,
            .user = 0,
            .seed = @splat(0x5e),
            .dispatch = http.Dispatch.none,
        };
    }

    /// `frame` (its buffer, and the length its builder returned) is the
    /// CALL of `name` with `args`, byte for byte.
    fn expect_call(name: []const u8, args: []const u8, frame: []const u8) !void {
        const expected = try allocator.alloc(u8, protocol.frame_max);
        defer allocator.free(expected);

        const len = protocol.build_call(expected, request_id, name, args).?;
        try std.testing.expectEqualSlices(u8, expected[0..len], frame);
    }
};

test "handle_render frame: the CALL protocol.build_call builds, with a route and without" {
    const HandleRender = HandleRenderType(http.body_max);
    const frame = try testing.allocator.alloc(u8, protocol.frame_max);
    defer testing.allocator.free(frame);

    const args_buf = try testing.allocator.alloc(u8, HandleRender.args_max);
    defer testing.allocator.free(args_buf);

    const route: Route = .{ .method = .put, .path = testing.path, .params = &.{0} };
    for ([_]?Route{ route, null }) |route_or_null| {
        const args: HandleRender.Args = .{
            .context = testing.context(7),
            .operation = 0x0114,
            .id = 0x0102,
            .route = route_or_null,
            .body = testing.body,
            .rows_data = "rows",
            .row_set_count = 1,
        };
        const len = HandleRender.build_frame(frame, testing.request_id, &args);
        const args_len = HandleRender.build_args(args_buf, &args);
        try testing.expect_call("handle_render", args_buf[0..args_len], frame[0..len]);
    }
}

test "route_prefetch and submitted_prefetch frames: the CALLs protocol.build_call builds" {
    const frame = try testing.allocator.alloc(u8, protocol.frame_max);
    defer testing.allocator.free(frame);

    const route_args: RoutePrefetch = .{
        .context = testing.context(7),
        .method = .post,
        .path = testing.path,
        .body = testing.body,
    };
    var args_buf: [512]u8 = undefined;
    const route_args_len = build_route_prefetch_args(&args_buf, &route_args);
    const route_len = build_route_prefetch_frame(frame, testing.request_id, &route_args);
    try testing.expect_call("route_prefetch", args_buf[0..route_args_len], frame[0..route_len]);

    const submitted_args: SubmittedPrefetch = .{
        .context = testing.context(0),
        .operation = 0x0114,
        .id = 0x0102,
        .body = testing.body,
    };
    const submitted_args_len = build_submitted_prefetch_args(&args_buf, &submitted_args);
    const submitted_len =
        build_submitted_prefetch_frame(frame, testing.request_id, &submitted_args);
    try testing.expect_call(
        "submitted_prefetch",
        args_buf[0..submitted_args_len],
        frame[0..submitted_len],
    );
}
