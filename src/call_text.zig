//! A CALL as text: one CALL frame written as JSON a developer reads,
//! edits and runs again, and that JSON encoded back into the frame
//! (`docs/internal/decision-failure-record.md`, "A CALL as text").
//!
//! The text names what a CALL holds in a developer's terms: the kind of
//! CALL, the operation by name, its id, the operation's context (time,
//! visitor, user, seed), the request a route runs on, the request's
//! body (`body`) or the operation's data (`data`), the rows each query
//! returned under the key its prefetch gave it. It is
//! not a second wire format: a frame is encoded from it by the builders
//! the server sends CALLs with (`framework/sidecar_dispatch.zig`), and
//! nothing in TypeScript writes a CALL. The handlers answer it through
//! the dispatch the live sidecar and replay answer with.
//!
//! The property that makes it trustworthy: a CALL written as text and
//! encoded again is the same bytes. `export_text` asserts it for every
//! CALL it writes, so every export, in use and in every test, checks
//! it; `call_text_fuzz.zig` checks it over random CALLs and random
//! bytes.
//!
//! The text may carry the CALL's answer too (`Answer`): the RESULT the
//! handlers gave, and the fingerprint of the handlers that gave it, as
//! a record keeps them. An export writes it whenever the record holds
//! one, so a recorded CALL as text says what was sent and what came
//! back; replay then compares the answer now with it, byte for byte,
//! as it compares a record's (`docs/plans/syntax-audit.md`, piece 16,
//! rulings 3 to 5). A text without one is a CALL to run and look at.
//!
//! Text from outside is checked as the server checks what it sends: the
//! limits of a real CALL (body, path, parameters, rows, columns, cells,
//! keys), an operation of this build and a kind of CALL it is given, and
//! no field that does not belong. A refusal names the field and why.
//!
//! The shape, field by field, is in `docs/guide/failures.md` ("A CALL
//! as text"). Byte strings: a JSON string when they are UTF-8, hex when
//! not. A cell, as the row format types it: an integer as a JSON
//! integer, text as a JSON string, null as null, a real as
//! `{"real": 1.5}`, a blob as `{"blob": "<hex>"}`, text that is not
//! UTF-8 as `{"text_hex": "<hex>"}`, a NaN as `{"real_bits": "<hex>"}`
//! (its payload kept).

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const http = @import("framework/http.zig");
const sidecar_dispatch = @import("framework/sidecar_dispatch.zig");
const handler_random = @import("framework/handler_random.zig");
const failures_command = @import("failures_command.zig");
const stdx = @import("stdx");

/// The version of the text's shape, its first field. A file of another
/// is refused: a field read another way would be a CALL not meant.
/// Version 2 is `context.dispatch`, the order of dispatch (protocol 20).
/// Version 3 is `answer`, the answer the CALL was given and the
/// handlers that gave it.
pub const format_version = 3;

/// The versions read: this one, and version 2, whose texts are this
/// version's without an answer, so that a text written before reads as
/// it did. Its answer field is refused, as a field that does not
/// belong.
pub const format_versions_read = [_]u32{ 2, format_version };

comptime {
    assert(format_versions_read[format_versions_read.len - 1] == format_version);
}

/// The most bytes of a CALL's text read, and of one written.
///
/// What it bounds: the file `replay` reads, and the JSON tree parsed
/// from it, in memory at once.
/// Why 16 frames: the text of the largest CALL. A frame is at most
/// `protocol.frame_max` (262,144) bytes, and no frame byte becomes more
/// than 16 bytes of text: the worst are a row of one NULL cell (1 byte
/// of frame; the line `      [null],` and its break, 14 bytes), a
/// control character in text (1 byte; `\u0001`, 6), a real (9 bytes;
/// `{"real": -2.2250738585072014e-308}`, 35), an integer (9 bytes; 20
/// digits and a sign), blobs and text that is not UTF-8 (1 byte; 2 hex
/// digits). A row of no columns, the one shape whose text has no frame
/// bytes behind it, is refused.
/// The answer (`Answer`): at most a frame too, written as hex, 2 bytes
/// of text a byte, with under 100 bytes of its own around them (the
/// field's name, the handlers' fingerprint): under 2 frames more, as a
/// RESULT has at least `protocol.result_prefix_size` bytes, whose 20
/// hex digits and the 16 their frame bytes allow cover those 100.
/// What a text over it gets: refused whole, before it is parsed.
/// Who checks: `import_frame`; `export_text` asserts what it writes is
/// within it, so whatever it writes can be read back.
pub const text_size_max = (16 + 2) * protocol.frame_max;

/// The answer a CALL was given, as a record keeps it: the RESULT frame
/// whole (`[tag][request_id][flag][data]`), and the fingerprint of the
/// handlers that gave it (`SlotHeader.handlers_fingerprint`; 0 when the
/// record does not say). Replay compares the RESULT the handlers give
/// now with `result`, byte for byte, and says from the fingerprint
/// whether the handlers changed since.
pub const Answer = struct {
    handlers: u128,
    result: []const u8,
};

/// The kind of CALL, by the function it names: what the handlers run.
pub const Kind = enum {
    /// The first trip of a request of two: `route`, then `prefetch`,
    /// which declares its queries.
    route_prefetch,
    /// `handle` and `render`, on the rows the prefetch's queries
    /// returned; `route` first when the CALL carries the request (a
    /// request of one trip). A cron's run is one, with no request, and
    /// so is the second trip of an operation a worker submitted.
    handle_render,
    /// The first trip of an operation a worker submitted: its
    /// `prefetch`, given the id and the data the server submits it
    /// with, which declares its queries. No route, no visitor.
    submitted_prefetch,
};

/// What the handlers of an operation are given by the server.
pub const Role = enum {
    /// A request's (and a live page's): `route_prefetch` and
    /// `handle_render`, with a visitor. One a worker submits
    /// (`ProjectType.submitted`) is also given, with no visitor and no
    /// request, `submitted_prefetch` and then `handle_render`: one
    /// operation, two roles, told apart by the visitor.
    request,
    /// A worker's: none. Its function runs in a worker process, which
    /// is given no CALL of these kinds; what it names, or its failure
    /// operation, is submitted as an operation of its own.
    worker,
    /// A cron's: `handle_render` with no request and no visitor.
    cron,
    /// A Zig handler's: the server calls it with no CALL.
    native,
};

/// What a CALL text needs of a project, from the binding (`app.zig`).
pub fn ProjectType(comptime App: type) type {
    return struct {
        pub const Operation = App.Operation;
        pub const request_body_max: u32 = App.request_body_max;
        pub const body_max: u32 = App.body_max;
        pub const prefetch_keys = App.prefetch_keys;

        pub fn role(operation: Operation) Role {
            switch (operation) {
                inline else => |comptime_operation| {
                    if (!App.handler_dispatch.is_sidecar_operation(comptime_operation)) {
                        return .native;
                    }
                },
            }
            if (operation.is_worker()) return .worker;
            if (App.is_cron(operation)) return .cron;
            return .request;
        }

        /// Whether a worker names `operation`, or has it as its failure
        /// operation: then the server submits it, with no visitor.
        pub fn submitted(operation: Operation) bool {
            return App.is_submitted(operation);
        }
    };
}

/// What a text says (`import_frame`): its CALL, encoded into the buffer
/// given, `len` bytes, and its answer, if it carries one.
pub const Imported = struct {
    len: usize,
    answer: ?Answer,
};

/// Why a CALL or a text was refused, naming the field: allocated in the
/// caller's arena.
pub const Diagnostic = struct {
    message: []const u8 = "",
};

pub const Error = error{ Refused, OutOfMemory };

/// The functions of a CALL text for `Project` (`ProjectType`, or a test's
/// own): its operations, its body limits and its prefetch keys.
pub fn CallTextType(comptime Project: type) type {
    return struct {
        const Operation = Project.Operation;
        pub const HandleRender = sidecar_dispatch.HandleRenderType(Project.body_max);

        comptime {
            assert(Project.request_body_max > 0);
            assert(Project.body_max > 0);
            assert(Project.body_max <= std.math.maxInt(u16));
            assert(@typeInfo(Operation).@"enum".tag_type == protocol.OperationValue);
            assert(Project.prefetch_keys.len > 0);
        }

        /// A CALL, as its text says it and its frame holds it.
        pub const Call = struct {
            kind: Kind,
            /// The CALL's number on the wire. Any value replays alike:
            /// kept so that a CALL written and read again is its bytes.
            request_id: u64,
            context: protocol.OperationContext,
            /// Null for a route_prefetch: its `route` names it.
            operation: ?Operation,
            /// Zero for a route_prefetch.
            id: u128,
            /// The request `route` runs on: a route_prefetch's always
            /// (no parameters), a handle_render's of one trip (with the
            /// parameters the server gave its queries), else null.
            route: ?Route,
            body: []const u8,
            /// A handle_render's, one per key of its operation's
            /// prefetch, in order; empty for the others.
            rows: []const RowSet,
            /// What the handlers answered it, when the text carries it.
            /// Not part of the frame: `call_encode` leaves it out.
            answer: ?Answer = null,
        };

        pub const Route = struct {
            method: http.Method,
            /// The path and its query string.
            path: []const u8,
            /// The values the server gave each of its prefetch's
            /// queries, one list per query: a handle_render's of one
            /// trip. Null for a route_prefetch.
            params: ?[]const []const protocol.Value,
        };

        pub const RowSet = struct {
            key: []const u8,
            columns: []const []const u8,
            rows: []const []const protocol.Value,
        };

        // =============================================================
        // Export and import: the two entry points.
        // =============================================================

        /// The text of the CALL `frame`, with its `answer` when given,
        /// or refused when it holds what the text cannot say (a CALL cut
        /// short, bytes past its args, an operation this build does not
        /// have, rows its prefetch does not name, an answer that is not
        /// a RESULT of this CALL) or what no server sends
        /// (`call_check`). Asserts the text encodes back to `frame`,
        /// byte for byte, and reads back to `answer`.
        pub fn export_text(
            arena: std.mem.Allocator,
            frame: []const u8,
            answer: ?Answer,
            diagnostic: *Diagnostic,
        ) Error![]const u8 {
            var call = try call_decode(arena, frame, diagnostic);
            call.answer = answer;
            try call_check(arena, &call, diagnostic);
            var text = std.ArrayList(u8).init(arena);
            try text_write(arena, text.writer(), &call);
            assert(text.items.len <= text_size_max);

            // The property this text rests on: read and encoded again,
            // it is the CALL it was written from.
            const again = text_read(arena, text.items, diagnostic) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Refused => std.debug.panic("call text: its own text refused: {s}\n{s}", .{
                    diagnostic.message,
                    text.items,
                }),
            };
            call_check(arena, &again, diagnostic) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Refused => std.debug.panic("call text: its own text refused: {s}", .{
                    diagnostic.message,
                }),
            };
            const buffer = try arena.create([protocol.frame_max]u8);
            const len = try call_encode(arena, buffer, &again);
            if (!std.mem.eql(u8, buffer[0..len], frame)) {
                std.debug.panic("call text: encoded again, a CALL of {d} bytes is {d} bytes, " ++
                    "differing first at byte {?d}", .{
                    frame.len,
                    len,
                    std.mem.indexOfDiff(u8, buffer[0..len], frame),
                });
            }
            // And its answer is the one given, or none when none was.
            assert((answer == null) == (again.answer == null));
            if (answer) |given| {
                assert(given.handlers == again.answer.?.handlers);
                if (!std.mem.eql(u8, given.result, again.answer.?.result)) {
                    std.debug.panic("call text: read again, an answer of {d} bytes is {d} " ++
                        "bytes", .{ given.result.len, again.answer.?.result.len });
                }
            }
            return text.items;
        }

        /// The CALL frame `text` says, in `buffer`: its length, and the
        /// answer the text carries, if any. Refused, with the field and
        /// the reason, when the text is not one.
        pub fn import_frame(
            arena: std.mem.Allocator,
            text: []const u8,
            buffer: *[protocol.frame_max]u8,
            diagnostic: *Diagnostic,
        ) Error!Imported {
            if (text.len > text_size_max) {
                return refuse(arena, diagnostic, "the text is {d} bytes; the most read is {d} " ++
                    "(text_size_max)", .{ text.len, text_size_max });
            }
            const call = try text_read(arena, text, diagnostic);
            try call_check(arena, &call, diagnostic);
            const len = try call_encode(arena, buffer, &call);
            if (call.answer) |answer| {
                // `answer_check`: the RESULT is of the CALL encoded.
                assert(std.mem.readInt(u64, buffer[1..9], .big) ==
                    std.mem.readInt(u64, answer.result[1..9], .big));
            }
            return .{ .len = len, .answer = call.answer };
        }

        fn refuse(
            arena: std.mem.Allocator,
            diagnostic: *Diagnostic,
            comptime format: []const u8,
            args: anytype,
        ) Error {
            diagnostic.message = try std.fmt.allocPrint(arena, format, args);
            return error.Refused;
        }

        // =============================================================
        // The checks: what a CALL may hold, read from a frame or a text.
        // =============================================================

        /// Whether `call` is one the server could send, by the limits it
        /// holds its own CALLs to, and one these handlers are given.
        pub fn call_check(
            arena: std.mem.Allocator,
            call: *const Call,
            diagnostic: *Diagnostic,
        ) Error!void {
            try context_check(arena, call, diagnostic);
            try operation_check(arena, call, diagnostic);
            try route_check(arena, call, diagnostic);
            try body_check(arena, call, diagnostic);
            try rows_check(arena, call, diagnostic);
            try answer_check(arena, call, diagnostic);
        }

        /// The most milliseconds a time can be: the SDK reads it as a
        /// JavaScript number, exact to 2^53, and refuses a CALL past it
        /// (`operationContextRead` in `answer.ts`).
        const time_ms_max: i64 = 1 << 53;

        fn context_check(arena: std.mem.Allocator, call: *const Call, d: *Diagnostic) Error!void {
            const context = &call.context;
            if (context.now_ms <= 0 or context.now_ms > time_ms_max) {
                return refuse(arena, d, "context.time_ms: {d}: a time is 1 to 2^53 milliseconds " ++
                    "since 1970 (the most the handlers read exactly)", .{context.now_ms});
            }
            if (context.visitor == 0 and context.user != 0) {
                return refuse(arena, d, "context.user: a user with no visitor: who is signed " ++
                    "in is on some browser", .{});
            }
            if (std.mem.allEqual(u8, &context.seed, 0)) {
                return refuse(arena, d, "context.seed: all zeros: no action has that seed, " ++
                    "and the handlers refuse it", .{});
            }
            // `dispatch_read` took both or neither.
            assert(context.dispatch.valid());
            if (context.visitor == 0 and context.dispatch.page != 0) {
                return refuse(arena, d, "context.dispatch: an order of dispatch with no " ++
                    "visitor: a call is a page's, on some browser", .{});
            }
        }

        fn operation_check(arena: std.mem.Allocator, call: *const Call, d: *Diagnostic) Error!void {
            const browser = call.context.visitor != 0;
            const operation = call.operation orelse {
                assert(call.kind == .route_prefetch);
                assert(call.id == 0);
                if (!browser) {
                    return refuse(arena, d, "context.visitor: a route_prefetch is a request's, " ++
                        "and a request has a visitor", .{});
                }
                return;
            };
            assert(call.kind != .route_prefetch);
            const name = @tagName(operation);
            if (@intFromEnum(operation) == 0) {
                return refuse(arena, d, "operation: .{s} is never given to the handlers", .{name});
            }
            switch (Project.role(operation)) {
                .native => return refuse(arena, d, "operation: .{s} has a native Zig handler: " ++
                    "the server calls it with no CALL", .{name}),
                .worker => return refuse(arena, d, "operation: .{s} is a worker: its function " ++
                    "runs in a worker process, which is given no CALL; the action it " ++
                    "names, or its failure action, has CALLs of its own", .{name}),
                .cron => {
                    if (call.kind != .handle_render) {
                        return refuse(arena, d, "kind: .{s} is a cron: its run is a " ++
                            "handle_render", .{name});
                    }
                    if (call.route != null) {
                        return refuse(arena, d, "route: .{s} is a cron, and a cron's run has " ++
                            "no request", .{name});
                    }
                    if (browser) {
                        return refuse(arena, d, "context.visitor: .{s} is a cron, and a " ++
                            "cron's run has no browser: null", .{name});
                    }
                },
                .request => try request_check(arena, call, d),
            }
        }

        /// An operation of the role `.request` has two, told apart by the
        /// visitor. With one, it is a request's: `handle_render` (a
        /// `submitted_prefetch` is refused). With none, it is submitted
        /// by the server for a worker: only an operation a worker names
        /// (`Project.submitted`), only `submitted_prefetch` or a
        /// `handle_render` with no request.
        fn request_check(arena: std.mem.Allocator, call: *const Call, d: *Diagnostic) Error!void {
            const operation = call.operation.?;
            const name = @tagName(operation);
            assert(Project.role(operation) == .request);
            assert(call.kind != .route_prefetch);
            if (call.context.visitor != 0) {
                if (call.kind == .submitted_prefetch) {
                    return refuse(arena, d, "context.visitor: a submitted_prefetch is of an " ++
                        "action the server submits for a worker, which has no browser: " ++
                        "null (with a visitor, .{s} is a request's, and its first trip is a " ++
                        "route_prefetch)", .{name});
                }
                return;
            }
            if (!Project.submitted(operation)) {
                if (call.kind == .submitted_prefetch) {
                    return refuse(arena, d, "kind: .{s} is named by no worker: only an " ++
                        "action a worker submits is given a submitted_prefetch", .{name});
                }
                return refuse(arena, d, "context.visitor: .{s} is a request's " ++
                    "action, and a request has a visitor", .{name});
            }
            // A submitted_prefetch's request, which none has, is
            // `route_check`'s to refuse.
            if (call.kind == .handle_render and call.route != null) {
                return refuse(arena, d, "context.visitor: .{s} carries a request here, and a " ++
                    "request has a visitor (submitted by a worker, it has no request: " ++
                    "route null)", .{name});
            }
            assert(Project.submitted(operation));
            assert(call.context.visitor == 0);
            assert(call.context.user == 0); // `context_check`: no user with no visitor.
        }

        fn route_check(arena: std.mem.Allocator, call: *const Call, d: *Diagnostic) Error!void {
            const route = call.route orelse {
                if (call.kind == .route_prefetch) {
                    return refuse(arena, d, "route: a route_prefetch runs `route` on a " ++
                        "request: give its method and path", .{});
                }
                return;
            };
            if (call.kind == .submitted_prefetch) {
                return refuse(arena, d, "route: a submitted action has no request", .{});
            }
            if (route.path.len == 0 or route.path[0] != '/') {
                return refuse(arena, d, "route.path: a path begins with /", .{});
            }
            if (route.path.len > http.max_header_size) {
                return refuse(arena, d, "route.path: {d} bytes; the most is {d} " ++
                    "(http.max_header_size)", .{ route.path.len, http.max_header_size });
            }
            const params = route.params orelse {
                if (call.kind == .handle_render) {
                    return refuse(arena, d, "route.params: a handle_render that carries the " ++
                        "request carries the values the server gave its queries", .{});
                }
                return;
            };
            if (call.kind == .route_prefetch) {
                return refuse(arena, d, "route.params: a route_prefetch runs no query of the " ++
                    "server's: it has none", .{});
            }
            // One list per query, as the server gives them: its
            // prefetch's queries are the operation's keys, in order
            // (`prefetch_keys_check`).
            const keys = Project.prefetch_keys[@intFromEnum(call.operation.?)];
            if (params.len != keys.len) {
                return refuse(arena, d, "route.params: {d} lists; the prefetch of .{s} makes " ++
                    "{d} queries ({s}), one list each", .{
                    params.len,
                    @tagName(call.operation.?),
                    keys.len,
                    try keys_list(arena, keys),
                });
            }
            var size: usize = 1;
            for (params, 0..) |values, index| {
                if (values.len > protocol.parameters_max) {
                    return refuse(arena, d, "route.params[{d}]: {d} values; the most is {d} " ++
                        "(protocol.parameters_max)", .{
                        index,
                        values.len,
                        protocol.parameters_max,
                    });
                }
                size += 1;
                for (values, 0..) |value, value_index| {
                    try value_check(arena, d, value, "route.params[{d}][{d}]", .{
                        index,
                        value_index,
                    });
                    size += value_size(value);
                }
            }
            if (size > sidecar_dispatch.handle_render_params_max) {
                return refuse(arena, d, "route.params: {d} bytes encoded; the most is {d} " ++
                    "(handle_render_params_max)", .{
                    size,
                    sidecar_dispatch.handle_render_params_max,
                });
            }
        }

        fn body_check(arena: std.mem.Allocator, call: *const Call, d: *Diagnostic) Error!void {
            const max: usize, const name: []const u8 = switch (call.kind) {
                .route_prefetch => .{ Project.request_body_max, "request_body_max" },
                // A request's own body on one trip, which the message
                // carries too; the body `route` returned on two, a
                // cron's, or a submitted operation's.
                .handle_render => if (call.route != null and
                    Project.request_body_max <= Project.body_max)
                    .{ Project.request_body_max, "request_body_max" }
                else
                    .{ Project.body_max, "body_max" },
                // The data a worker named, or its failure's
                // `{worker, ended, data, named}`: the framework sizes
                // `body_max` for both (`protocol.worker_failure_body_max`).
                .submitted_prefetch => .{ Project.body_max, "body_max" },
            };
            if (call.body.len > max) {
                return refuse(arena, d, "{s}: {d} bytes; the most is {d} ({s})", .{
                    bytes_names(call.route != null).json,
                    call.body.len,
                    max,
                    name,
                });
            }
        }

        fn rows_check(arena: std.mem.Allocator, call: *const Call, d: *Diagnostic) Error!void {
            if (call.kind != .handle_render) {
                if (call.rows.len > 0) {
                    return refuse(arena, d, "rows: only a handle_render carries rows", .{});
                }
                return;
            }
            const operation = call.operation.?;
            const keys = Project.prefetch_keys[@intFromEnum(operation)];
            if (call.rows.len != keys.len) {
                return refuse(arena, d, "rows: {d} row sets; the prefetch of .{s} makes {d} " ++
                    "queries ({s}), one row set each", .{
                    call.rows.len,
                    @tagName(operation),
                    keys.len,
                    try keys_list(arena, keys),
                });
            }
            var size: usize = 0;
            for (call.rows, keys, 0..) |row_set, key, index| {
                if (!std.mem.eql(u8, row_set.key, key)) {
                    return refuse(arena, d, "rows[{d}].key: \"{s}\"; the prefetch of .{s} names " ++
                        "its query {d} \"{s}\"", .{
                        index,
                        row_set.key,
                        @tagName(operation),
                        index + 1,
                        key,
                    });
                }
                size += try row_set_check(arena, d, row_set, index);
            }
            if (size > HandleRender.rows_max) {
                return refuse(arena, d, "rows: {d} bytes encoded; a CALL holds at most {d} " ++
                    "(rows_max, at this project's body_max)", .{ size, HandleRender.rows_max });
            }
        }

        /// An answer is a RESULT the size of a frame at most, of this
        /// CALL: its request id is the CALL's, as the server takes no
        /// other (`parse_sidecar_frame`). What it holds past its prefix
        /// is not checked: a record keeps the answer as it came, the
        /// server's refusal of it included, and replay compares bytes.
        fn answer_check(arena: std.mem.Allocator, call: *const Call, d: *Diagnostic) Error!void {
            const answer = call.answer orelse return;
            const result = answer.result;
            if (result.len < protocol.result_prefix_size) {
                return refuse(arena, d, "answer.hex: {d} bytes; a RESULT is at least {d} " ++
                    "(its tag, request id and flag)", .{ result.len, protocol.result_prefix_size });
            }
            if (result.len > protocol.frame_max) {
                return refuse(arena, d, "answer.hex: {d} bytes; the most is {d} " ++
                    "(protocol.frame_max)", .{ result.len, protocol.frame_max });
            }
            if (result[0] != @intFromEnum(protocol.CallTag.result)) {
                return refuse(arena, d, "answer.hex: begins with {x:0>2}; a RESULT begins " ++
                    "with {x:0>2}", .{ result[0], @intFromEnum(protocol.CallTag.result) });
            }
            const request_id = std.mem.readInt(u64, result[1..9], .big);
            if (request_id != call.request_id) {
                return refuse(arena, d, "answer.hex: the RESULT of request {d}, and this CALL " ++
                    "is request {d}: an answer is its CALL's (request_id edited? give it " ++
                    "back, or remove the answer)", .{ request_id, call.request_id });
            }
        }

        fn keys_list(arena: std.mem.Allocator, keys: []const []const u8) ![]const u8 {
            if (keys.len == 0) return "none";
            return std.mem.join(arena, ", ", keys);
        }

        /// A row set's size encoded, after its checks.
        fn row_set_check(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            row_set: RowSet,
            index: usize,
        ) Error!usize {
            if (row_set.columns.len > protocol.columns_max) {
                return refuse(arena, d, "rows[{d}].columns: {d}; the most is {d} " ++
                    "(protocol.columns_max)", .{
                    index,
                    row_set.columns.len,
                    protocol.columns_max,
                });
            }
            if (row_set.columns.len == 0 and row_set.rows.len > 0) {
                return refuse(arena, d, "rows[{d}].columns: none, and {d} rows: a row has a " ++
                    "column at least", .{ index, row_set.rows.len });
            }
            if (row_set.rows.len > std.math.maxInt(u32)) {
                return refuse(arena, d, "rows[{d}].rows: {d}; the most is 2^32 - 1", .{
                    index,
                    row_set.rows.len,
                });
            }
            var size: usize = 2 + 4;
            for (row_set.columns, 0..) |column, column_index| {
                if (column.len > protocol.column_name_max) {
                    return refuse(arena, d, "rows[{d}].columns[{d}]: {d} bytes; the most is " ++
                        "{d} (protocol.column_name_max)", .{
                        index,
                        column_index,
                        column.len,
                        protocol.column_name_max,
                    });
                }
                size += 2 + column.len;
            }
            for (row_set.rows, 0..) |row, row_index| {
                if (row.len != row_set.columns.len) {
                    return refuse(arena, d, "rows[{d}].rows[{d}]: {d} cells for {d} columns", .{
                        index,
                        row_index,
                        row.len,
                        row_set.columns.len,
                    });
                }
                for (row, 0..) |value, cell_index| {
                    try value_check(arena, d, value, "rows[{d}].rows[{d}][{d}]", .{
                        index,
                        row_index,
                        cell_index,
                    });
                    size += value_size(value);
                }
            }
            return size;
        }

        fn value_check(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: protocol.Value,
            comptime field: []const u8,
            field_args: anytype,
        ) Error!void {
            const bytes = switch (value) {
                .text, .blob => |bytes| bytes,
                .integer, .float, .null => return,
            };
            if (bytes.len > protocol.cell_value_max) {
                return refuse(arena, d, field ++ ": {d} bytes; the most is {d} " ++
                    "(protocol.cell_value_max)", field_args ++ .{
                    bytes.len,
                    protocol.cell_value_max,
                });
            }
        }

        fn value_size(value: protocol.Value) usize {
            return 1 + switch (value) {
                .integer, .float => 8,
                .text, .blob => |bytes| 2 + bytes.len,
                .null => 0,
            };
        }

        // =============================================================
        // Encode: a CALL, checked, to its frame, by the server's builders.
        // =============================================================

        /// The frame of a checked CALL (`call_check`), in `buffer`.
        pub fn call_encode(
            arena: std.mem.Allocator,
            buffer: *[protocol.frame_max]u8,
            call: *const Call,
        ) error{OutOfMemory}!usize {
            switch (call.kind) {
                .route_prefetch => {
                    const route = call.route.?;
                    assert(route.params == null);
                    var args: [
                        sidecar_dispatch.route_prefetch_args_max(
                            Project.request_body_max,
                        )
                    ]u8 = undefined;
                    const args_len = sidecar_dispatch.build_route_prefetch_args(&args, &.{
                        .context = call.context,
                        .method = route.method,
                        .path = route.path,
                        .body = call.body,
                    });
                    return protocol.build_call(
                        buffer,
                        call.request_id,
                        "route_prefetch",
                        args[0..args_len],
                    ).?;
                },
                .handle_render => {
                    var params: [sidecar_dispatch.handle_render_params_max]u8 = undefined;
                    const route: ?sidecar_dispatch.Route = if (call.route) |route| .{
                        .method = route.method,
                        .path = route.path,
                        .params = params[0..params_encode(&params, route.params.?)],
                    } else null;
                    const rows = try arena.alloc(u8, HandleRender.rows_max);
                    return HandleRender.build_frame(buffer, call.request_id, &.{
                        .context = call.context,
                        .operation = @intFromEnum(call.operation.?),
                        .id = call.id,
                        .route = route,
                        .body = call.body,
                        .rows_data = rows[0..rows_encode(rows, call.rows)],
                        .row_set_count = @intCast(call.rows.len),
                    });
                },
                .submitted_prefetch => {
                    assert(call.context.visitor == 0);
                    assert(call.context.user == 0);
                    assert(call.route == null);
                    assert(call.rows.len == 0);
                    var args: [
                        sidecar_dispatch.submitted_prefetch_args_max(
                            Project.body_max,
                        )
                    ]u8 = undefined;
                    const args_len = sidecar_dispatch.build_submitted_prefetch_args(&args, &.{
                        .context = call.context,
                        .operation = @intFromEnum(call.operation.?),
                        .id = call.id,
                        .body = call.body,
                    });
                    return protocol.build_call(
                        buffer,
                        call.request_id,
                        "submitted_prefetch",
                        args[0..args_len],
                    ).?;
                },
            }
        }

        /// `[query_count:1]` then per query `[param_count:1][values]`
        /// (`sidecar_dispatch.Route`).
        fn params_encode(buffer: []u8, params: []const []const protocol.Value) usize {
            buffer[0] = @intCast(params.len);
            var pos: usize = 1;
            for (params) |values| {
                buffer[pos] = @intCast(values.len);
                pos += 1;
                for (values) |value| pos = protocol.write_value(buffer, pos, value).?;
            }
            assert(pos > 0);
            return pos;
        }

        /// Each row set: its columns, its row count, its values.
        fn rows_encode(buffer: []u8, row_sets: []const RowSet) usize {
            var pos: usize = 0;
            for (row_sets) |row_set| {
                var names: [protocol.columns_max]protocol.Column = undefined;
                for (row_set.columns, 0..) |column, index| names[index] = .{ .name = column };
                pos += protocol.write_row_set_header(
                    buffer[pos..],
                    names[0..row_set.columns.len],
                ).?;
                pos = protocol.write_row_count(buffer, pos, @intCast(row_set.rows.len)).?;
                for (row_set.rows) |row| {
                    for (row) |value| pos = protocol.write_value(buffer, pos, value).?;
                }
            }
            return pos;
        }

        // =============================================================
        // Decode: a frame to a CALL, every byte accounted for.
        // =============================================================

        /// The CALL `frame` holds, or refused when it is not one the
        /// text can say: every byte of it read, none left over.
        pub fn call_decode(
            arena: std.mem.Allocator,
            frame: []const u8,
            d: *Diagnostic,
        ) Error!Call {
            var reader = Reader{ .bytes = frame, .pos = 0 };
            const tag = reader.int(u8) orelse return cut(arena, d, &reader);
            if (tag != @intFromEnum(protocol.CallTag.call)) {
                return refuse(arena, d, "frame: begins with {x:0>2}, not a CALL", .{tag});
            }
            const request_id = reader.int(u64) orelse return cut(arena, d, &reader);
            const name_len = reader.int(u16) orelse return cut(arena, d, &reader);
            const name = reader.take(name_len) orelse return cut(arena, d, &reader);
            const kind = std.meta.stringToEnum(Kind, name) orelse {
                return refuse(arena, d, "frame: a CALL of \"{}\": not one a sidecar answers", .{
                    std.zig.fmtEscapes(name),
                });
            };
            const context_bytes = reader.take(protocol.operation_context_size) orelse
                return cut(arena, d, &reader);
            const context = protocol.operation_context_read(context_bytes) orelse {
                return refuse(arena, d, "frame: its context is not one a server writes (a time " ++
                    "of zero, a user with no visitor, or a seed of zeros)", .{});
            };
            var call = Call{
                .kind = kind,
                .request_id = request_id,
                .context = context,
                .operation = null,
                .id = 0,
                .route = null,
                .body = "",
                .rows = &.{},
            };
            switch (kind) {
                .route_prefetch => try route_prefetch_decode(arena, d, &reader, &call),
                .handle_render => try handle_render_decode(arena, d, &reader, &call),
                .submitted_prefetch => try submitted_prefetch_decode(arena, d, &reader, &call),
            }
            if (reader.pos != frame.len) {
                return refuse(arena, d, "frame: {d} bytes after its args, which the handlers " ++
                    "do not read and the text cannot say", .{frame.len - reader.pos});
            }
            return call;
        }

        fn cut(arena: std.mem.Allocator, d: *Diagnostic, reader: *const Reader) Error {
            return refuse(arena, d, "frame: cut short at byte {d} of {d}", .{
                reader.pos,
                reader.bytes.len,
            });
        }

        fn method_decode(arena: std.mem.Allocator, d: *Diagnostic, byte: u8) Error!http.Method {
            return std.meta.intToEnum(http.Method, byte) catch
                refuse(arena, d, "frame: method {d}: not one of GET, PUT, POST, DELETE", .{byte});
        }

        fn operation_decode(arena: std.mem.Allocator, d: *Diagnostic, value: u16) Error!Operation {
            return std.meta.intToEnum(Operation, value) catch
                refuse(arena, d, "frame: action {d}: no action of this build has it", .{
                    value,
                });
        }

        /// `[method:1][path_len:2][path][body_len:2][body]`.
        fn route_prefetch_decode(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            reader: *Reader,
            call: *Call,
        ) Error!void {
            const method_byte = reader.int(u8) orelse return cut(arena, d, reader);
            const method = try method_decode(arena, d, method_byte);
            const path_len = reader.int(u16) orelse return cut(arena, d, reader);
            const path = reader.take(path_len) orelse return cut(arena, d, reader);
            const body_len = reader.int(u16) orelse return cut(arena, d, reader);
            call.body = reader.take(body_len) orelse return cut(arena, d, reader);
            call.route = .{ .method = method, .path = path, .params = null };
        }

        /// `[operation:2][id:16 LE][route_len:2][method:1][path][params_len:2]
        /// [params][body_len:2][body][row_set_count:1][row sets]`.
        fn handle_render_decode(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            reader: *Reader,
            call: *Call,
        ) Error!void {
            const operation_value = reader.int(u16) orelse return cut(arena, d, reader);
            const operation = try operation_decode(arena, d, operation_value);
            call.operation = operation;
            call.id = reader.int_little(u128) orelse return cut(arena, d, reader);
            const route_len = reader.int(u16) orelse return cut(arena, d, reader);
            const route_bytes = reader.take(route_len) orelse return cut(arena, d, reader);
            const params_len = reader.int(u16) orelse return cut(arena, d, reader);
            const params_bytes = reader.take(params_len) orelse return cut(arena, d, reader);
            if (route_len == 0) {
                if (params_len > 0) {
                    return refuse(arena, d, "frame: {d} bytes of parameters and no request", .{
                        params_len,
                    });
                }
            } else {
                call.route = .{
                    .method = try method_decode(arena, d, route_bytes[0]),
                    .path = route_bytes[1..],
                    .params = try params_decode(arena, d, params_bytes),
                };
            }
            const body_len = reader.int(u16) orelse return cut(arena, d, reader);
            call.body = reader.take(body_len) orelse return cut(arena, d, reader);
            const row_set_count = reader.int(u8) orelse return cut(arena, d, reader);
            const keys = Project.prefetch_keys[@intFromEnum(operation)];
            if (row_set_count != keys.len) {
                return refuse(arena, d, "frame: {d} row sets, and the prefetch of .{s} names " ++
                    "{d} queries ({s}): the text names a row set by its query's key", .{
                    row_set_count,
                    @tagName(operation),
                    keys.len,
                    try keys_list(arena, keys),
                });
            }
            const rows = try arena.alloc(RowSet, row_set_count);
            for (rows, keys) |*row_set, key| {
                row_set.* = try row_set_decode(arena, d, reader, key);
            }
            call.rows = rows;
        }

        /// `[query_count:1]` then per query `[param_count:1][values]`,
        /// filling the bytes exactly.
        fn params_decode(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            bytes: []const u8,
        ) Error![]const []const protocol.Value {
            var reader = Reader{ .bytes = bytes, .pos = 0 };
            const query_count = reader.int(u8) orelse
                return refuse(arena, d, "frame: a request with no parameters' count", .{});
            const params = try arena.alloc([]const protocol.Value, query_count);
            for (params) |*values| {
                const count = reader.int(u8) orelse
                    return refuse(arena, d, "frame: the parameters are cut short", .{});
                const list = try arena.alloc(protocol.Value, count);
                for (list) |*value| {
                    const read = protocol.read_value(bytes, reader.pos) orelse
                        return refuse(arena, d, "frame: a parameter is not a value", .{});
                    value.* = read.value;
                    reader.pos = read.pos;
                }
                values.* = list;
            }
            if (reader.pos != bytes.len) {
                return refuse(arena, d, "frame: {d} bytes after the parameters", .{
                    bytes.len - reader.pos,
                });
            }
            return params;
        }

        fn row_set_decode(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            reader: *Reader,
            key: []const u8,
        ) Error!RowSet {
            const header = protocol.read_row_set_header(reader.bytes, reader.pos) orelse {
                return refuse(arena, d, "frame: the row set of \"{s}\" has columns that are " ++
                    "not ones (cut short, or over the limits)", .{key});
            };
            const count = protocol.read_row_count(reader.bytes, header.pos) orelse
                return refuse(arena, d, "frame: the row set of \"{s}\" is cut short", .{key});
            reader.pos = count.pos;
            // Each value is a byte at least: rows past what is left are
            // not there, and are not allocated.
            if (header.count == 0 and count.count > 0) {
                return refuse(arena, d, "frame: the row set of \"{s}\" has {d} rows of no " ++
                    "columns, which no query returns", .{ key, count.count });
            }
            if (@as(u64, count.count) * header.count > reader.bytes.len - reader.pos) {
                return refuse(arena, d, "frame: the row set of \"{s}\" is cut short", .{key});
            }
            const columns = try arena.alloc([]const u8, header.count);
            for (columns, header.columns[0..header.count]) |*column, read| column.* = read.name;
            const rows = try arena.alloc([]const protocol.Value, count.count);
            for (rows) |*row| {
                const values = try arena.alloc(protocol.Value, header.count);
                for (values) |*value| {
                    const read = protocol.read_value(reader.bytes, reader.pos) orelse
                        return refuse(arena, d, "frame: a cell of \"{s}\" is not a value", .{key});
                    value.* = read.value;
                    reader.pos = read.pos;
                }
                row.* = values;
            }
            return .{ .key = key, .columns = columns, .rows = rows };
        }

        /// `[operation:2][id:16 LE][body_len:2][body]`
        /// (`sidecar_dispatch.build_submitted_prefetch_args`).
        fn submitted_prefetch_decode(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            reader: *Reader,
            call: *Call,
        ) Error!void {
            const operation_value = reader.int(u16) orelse return cut(arena, d, reader);
            call.operation = try operation_decode(arena, d, operation_value);
            call.id = reader.int_little(u128) orelse return cut(arena, d, reader);
            const body_len = reader.int(u16) orelse return cut(arena, d, reader);
            call.body = reader.take(body_len) orelse return cut(arena, d, reader);
        }

        const Reader = struct {
            bytes: []const u8,
            pos: usize,

            fn take(reader: *Reader, len: usize) ?[]const u8 {
                if (len > reader.bytes.len - reader.pos) return null;
                const bytes = reader.bytes[reader.pos..][0..len];
                reader.pos += len;
                return bytes;
            }

            /// Big-endian, as every length and number of a CALL but ids.
            fn int(reader: *Reader, comptime T: type) ?T {
                const bytes = reader.take(@sizeOf(T)) orelse return null;
                return std.mem.readInt(T, bytes[0..@sizeOf(T)], .big);
            }

            fn int_little(reader: *Reader, comptime T: type) ?T {
                const bytes = reader.take(@sizeOf(T)) orelse return null;
                return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
            }
        };

        // =============================================================
        // Read: a text to a CALL, every field known and in its place.
        // =============================================================

        /// The CALL `text` says, or refused naming the field: not JSON
        /// (with its line and column), a field that does not belong or
        /// is missing, a value of the wrong type. What the CALL may hold
        /// is `call_check`'s.
        pub fn text_read(arena: std.mem.Allocator, text: []const u8, d: *Diagnostic) Error!Call {
            var scanner = std.json.Scanner.initCompleteInput(arena, text);
            var diagnostics: std.json.Diagnostics = .{};
            scanner.enableDiagnostics(&diagnostics);
            const root = std.json.parseFromTokenSourceLeaky(std.json.Value, arena, &scanner, .{
                .duplicate_field_behavior = .@"error",
                .parse_numbers = false,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.DuplicateField => return refuse(arena, d, "a field given twice, by line " ++
                    "{d} column {d}", .{ diagnostics.getLine(), diagnostics.getColumn() }),
                else => return refuse(arena, d, "not JSON, at line {d} column {d} ({s})", .{
                    diagnostics.getLine(),
                    diagnostics.getColumn(),
                    @errorName(err),
                }),
            };
            const top = try object_of(arena, d, root, "the text");
            const version_field = try field_get(arena, d, top, "", "tiger_web_call");
            const version: u32 = version: {
                if (version_field == .number_string) {
                    for (format_versions_read) |known| {
                        var buffer: [10]u8 = undefined;
                        const known_text = std.fmt.bufPrint(&buffer, "{d}", .{known}) catch
                            unreachable;
                        if (std.mem.eql(u8, version_field.number_string, known_text)) {
                            break :version known;
                        }
                    }
                }
                return refuse(arena, d, "tiger_web_call: this build reads the text of version " ++
                    "{d}, and of version 2 (the same, with no answer)", .{format_version});
            };
            const kind_field = try field_get(arena, d, top, "", "kind");
            const kind_name = try string_of(arena, d, kind_field, "kind");
            const kind = std.meta.stringToEnum(Kind, kind_name) orelse {
                return refuse(arena, d, "kind: \"{s}\": one of route_prefetch, handle_render, " ++
                    "submitted_prefetch", .{kind_name});
            };
            const fields: []const []const u8 = switch (kind) {
                .route_prefetch => &.{ "tiger_web_call", "kind", "context", "route" },
                .handle_render => &.{
                    "tiger_web_call", "kind", "operation", "id", "context", "route",
                    "rows",
                },
                .submitted_prefetch => &.{ "tiger_web_call", "kind", "operation", "id", "context" },
            };
            // A CALL that carries a request holds the request's own body
            // (`req.body`); one that does not, the operation's data
            // (`ctx.data`): the field is named for which it is, and the
            // other name is a field that does not belong.
            const names = bytes_names(kind != .submitted_prefetch and
                (top.get("route") orelse .null) != .null);
            // Version 2 has no answer: its field is not one of a
            // text of version 2.
            const optional: []const []const u8 = if (version == format_version)
                &.{ "request_id", names.json, names.text, names.hex, "answer" }
            else
                &.{ "request_id", names.json, names.text, names.hex };
            try fields_known(arena, d, top, "", fields, optional);
            // Past `fields_known`, a required field is there: `get(...).?`.

            var call = Call{
                .kind = kind,
                .request_id = 1,
                .context = try context_read(arena, d, top.get("context").?),
                .operation = null,
                .id = 0,
                .route = null,
                .body = try body_read(arena, d, top, names),
                .rows = &.{},
            };
            if (top.get("request_id")) |value| {
                call.request_id = try integer_of(arena, d, u64, value, "request_id");
            }
            if (kind != .route_prefetch) {
                const name = try string_of(arena, d, top.get("operation").?, "operation");
                call.operation = std.meta.stringToEnum(Operation, name) orelse return refuse(
                    arena,
                    d,
                    "operation: \"{s}\": no action of this build has that name",
                    .{name},
                );
                call.id = try id_of(arena, d, top.get("id").?, "id");
            }
            switch (kind) {
                .route_prefetch, .handle_render => {
                    const route = top.get("route").?;
                    if (route != .null) call.route = try route_read(arena, d, kind, route);
                },
                // No request: not a field of its text (`fields_known`).
                .submitted_prefetch => assert(top.get("route") == null),
            }
            if (kind == .handle_render) {
                call.rows = try rows_read(arena, d, top.get("rows").?);
            }
            if (top.get("answer")) |answer| call.answer = try answer_read(arena, d, answer);
            return call;
        }

        /// `{"handlers": <32 hex digits> or null, "hex": <the RESULT>}`.
        /// What the RESULT may be is `answer_check`'s.
        fn answer_read(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: std.json.Value,
        ) Error!Answer {
            const object = try object_of(arena, d, value, "answer");
            try fields_known(arena, d, object, "answer.", &.{ "handlers", "hex" }, &.{});
            const handlers_value = object.get("handlers").?;
            var handlers: u128 = 0;
            if (handlers_value != .null) {
                handlers = try id_of(arena, d, handlers_value, "answer.handlers");
                if (handlers == 0) {
                    return refuse(arena, d, "answer.handlers: handlers not known are " ++
                        "written null, not zeros", .{});
                }
            }
            const hex = try string_of(arena, d, object.get("hex").?, "answer.hex");
            return .{
                .handlers = handlers,
                .result = try hex_bytes(arena, d, hex, "answer.hex"),
            };
        }

        fn context_read(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: std.json.Value,
        ) Error!protocol.OperationContext {
            const object = try object_of(arena, d, value, "context");
            try fields_known(arena, d, object, "context.", &.{
                "visitor",
                "user",
                "seed",
                "dispatch",
            }, &.{
                "time_ms",
                "time",
            });
            const time_ms: ?i64 = if (object.get("time_ms")) |time_ms|
                try integer_of(arena, d, i64, time_ms, "context.time_ms")
            else
                null;
            const time: ?i64 = if (object.get("time")) |time_value| time: {
                const time_text = try string_of(arena, d, time_value, "context.time");
                break :time time_parse(time_text) orelse return refuse(arena, d, "context.time: " ++
                    "\"{s}\": a time is written 2026-12-12T07:29:47.123Z (UTC, to the " ++
                    "millisecond)", .{time_text});
            } else null;
            if (time_ms == null and time == null) {
                return refuse(arena, d, "context.time_ms: missing (or context.time)", .{});
            }
            if (time_ms != null and time != null and time_ms.? != time.?) {
                return refuse(arena, d, "context.time: says {d} ms and context.time_ms {d}: " ++
                    "give one, or both alike", .{ time.?, time_ms.? });
            }
            var seed: handler_random.Seed = undefined;
            try hex_fixed(arena, d, &seed, object.get("seed").?, "context.seed");
            return .{
                .now_ms = time_ms orelse time.?,
                .visitor = try id_or_null_of(arena, d, object.get("visitor").?, "context.visitor"),
                .user = try id_or_null_of(arena, d, object.get("user").?, "context.user"),
                .seed = seed,
                .dispatch = try dispatch_read(arena, d, object.get("dispatch").?),
            };
        }

        /// `null`, or `{"page": <32 hex digits>, "order": <1 to 2^32-1>}`.
        fn dispatch_read(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: std.json.Value,
        ) Error!http.Dispatch {
            if (value == .null) return http.Dispatch.none;
            const object = try object_of(arena, d, value, "context.dispatch");
            try fields_known(arena, d, object, "context.dispatch.", &.{ "page", "order" }, &.{});
            const page = try id_of(arena, d, object.get("page").?, "context.dispatch.page");
            if (page == 0) {
                return refuse(arena, d, "context.dispatch.page: zeros: a page is never zero; " ++
                    "with no order of dispatch, context.dispatch is null", .{});
            }
            const order_value = object.get("order").?;
            const order = try integer_of(arena, d, u32, order_value, "context.dispatch.order");
            if (order == 0) {
                return refuse(arena, d, "context.dispatch.order: 0: a page's calls are counted " ++
                    "from 1", .{});
            }
            const dispatch: http.Dispatch = .{ .page = page, .order = order };
            assert(dispatch.valid());
            return dispatch;
        }

        fn route_read(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            kind: Kind,
            value: std.json.Value,
        ) Error!Route {
            const object = try object_of(arena, d, value, "route");
            const fields: []const []const u8 = switch (kind) {
                .route_prefetch => &.{ "method", "path" },
                .handle_render => &.{ "method", "path", "params" },
                .submitted_prefetch => unreachable,
            };
            try fields_known(arena, d, object, "route.", fields, &.{});
            const method_text = try string_of(arena, d, object.get("method").?, "route.method");
            const method: http.Method = for (std.enums.values(http.Method)) |method| {
                if (std.mem.eql(u8, method_name(method), method_text)) break method;
            } else return refuse(arena, d, "route.method: \"{s}\": one of GET, PUT, POST, " ++
                "DELETE", .{method_text});
            var route = Route{
                .method = method,
                .path = try bytes_of(arena, d, object.get("path").?, "route.path"),
                .params = null,
            };
            if (kind == .handle_render) {
                const params = try array_of(arena, d, object.get("params").?, "route.params");
                const lists = try arena.alloc([]const protocol.Value, params.len);
                for (lists, params, 0..) |*list, values, index| {
                    const field = try std.fmt.allocPrint(arena, "route.params[{d}]", .{index});
                    list.* = try values_read(arena, d, values, field);
                }
                route.params = lists;
            }
            return route;
        }

        /// The names of a CALL's bytes in its three encodings: `body`
        /// for the request's own body, when the CALL carries the
        /// request a route runs on (`req.body`), else `data`, the
        /// operation's data (`ctx.data`).
        const BytesNames = struct { json: []const u8, text: []const u8, hex: []const u8 };

        fn bytes_names(carries_request: bool) BytesNames {
            return if (carries_request)
                .{ .json = "body", .text = "body_text", .hex = "body_hex" }
            else
                .{ .json = "data", .text = "data_text", .hex = "data_hex" };
        }

        /// The CALL's bytes, from exactly one of `names.json` (JSON,
        /// written compact as `JSON.stringify` writes it), `names.text`
        /// and `names.hex`.
        fn body_read(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            top: std.json.ObjectMap,
            names: BytesNames,
        ) Error![]const u8 {
            const given = @as(u8, @intFromBool(top.contains(names.json))) +
                @intFromBool(top.contains(names.text)) + @intFromBool(top.contains(names.hex));
            if (given != 1) {
                return refuse(arena, d, "{s}: give one of {s} (JSON), {s} or {s}; " ++
                    "{d} are given", .{ names.json, names.json, names.text, names.hex, given });
            }
            if (top.get(names.json)) |body| {
                var bytes = std.ArrayList(u8).init(arena);
                std.json.stringify(body, .{}, bytes.writer()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                };
                return bytes.items;
            }
            if (top.get(names.text)) |body| return string_of(arena, d, body, names.text);
            const hex = try string_of(arena, d, top.get(names.hex).?, names.hex);
            return hex_bytes(arena, d, hex, names.hex);
        }

        fn rows_read(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: std.json.Value,
        ) Error![]const RowSet {
            const sets = try array_of(arena, d, value, "rows");
            const rows = try arena.alloc(RowSet, sets.len);
            for (rows, sets, 0..) |*row_set, set, index| {
                const where = try std.fmt.allocPrint(arena, "rows[{d}].", .{index});
                const object = try object_of(arena, d, set, where[0 .. where.len - 1]);
                try fields_known(arena, d, object, where, &.{ "key", "columns", "rows" }, &.{});
                const key_field = object.get("key").?;
                row_set.key = try string_of(arena, d, key_field, try concat(arena, where, "key"));
                const columns_field = try concat(arena, where, "columns");
                const columns = try array_of(arena, d, object.get("columns").?, columns_field);
                const names = try arena.alloc([]const u8, columns.len);
                for (names, columns, 0..) |*name, column, column_index| {
                    const field = try std.fmt.allocPrint(arena, "{s}[{d}]", .{
                        columns_field,
                        column_index,
                    });
                    name.* = try bytes_of(arena, d, column, field);
                }
                row_set.columns = names;
                const rows_field = try concat(arena, where, "rows");
                const lines = try array_of(arena, d, object.get("rows").?, rows_field);
                const values = try arena.alloc([]const protocol.Value, lines.len);
                for (values, lines, 0..) |*row, line, row_index| {
                    const field = try std.fmt.allocPrint(arena, "{s}[{d}]", .{
                        rows_field,
                        row_index,
                    });
                    row.* = try values_read(arena, d, line, field);
                }
                row_set.rows = values;
            }
            return rows;
        }

        fn values_read(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: std.json.Value,
            field: []const u8,
        ) Error![]const protocol.Value {
            const cells = try array_of(arena, d, value, field);
            const values = try arena.alloc(protocol.Value, cells.len);
            for (values, cells, 0..) |*cell, json, index| {
                const cell_field = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ field, index });
                cell.* = try value_read(arena, d, json, cell_field);
            }
            return values;
        }

        /// A cell: an integer, a string (text), null, or an object of one
        /// field: `real`, `real_bits`, `blob` or `text_hex`.
        fn value_read(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            json: std.json.Value,
            field: []const u8,
        ) Error!protocol.Value {
            switch (json) {
                .null => return .null,
                .string => |text| return .{ .text = text },
                .number_string => |number| {
                    const integer = std.fmt.parseInt(i64, number, 10) catch {
                        return refuse(arena, d, "{s}: {s} is not an integer of 64 bits; a " ++
                            "real is written {{\"real\": {s}}}", .{ field, number, number });
                    };
                    return .{ .integer = integer };
                },
                .object => |object| {
                    if (object.count() != 1) {
                        return refuse(arena, d, "{s}: a cell's object has one field: real, " ++
                            "real_bits, blob or text_hex", .{field});
                    }
                    const name = object.keys()[0];
                    const inner = object.values()[0];
                    const inner_field = try std.fmt.allocPrint(arena, "{s}.{s}", .{ field, name });
                    if (std.mem.eql(u8, name, "real")) return .{
                        .float = try real_read(arena, d, inner, inner_field),
                    };
                    if (std.mem.eql(u8, name, "real_bits")) {
                        var bits: [8]u8 = undefined;
                        try hex_fixed(arena, d, &bits, inner, inner_field);
                        return .{ .float = @bitCast(std.mem.readInt(u64, &bits, .big)) };
                    }
                    if (std.mem.eql(u8, name, "blob")) {
                        const hex = try string_of(arena, d, inner, inner_field);
                        return .{ .blob = try hex_bytes(arena, d, hex, inner_field) };
                    }
                    if (std.mem.eql(u8, name, "text_hex")) {
                        const hex = try string_of(arena, d, inner, inner_field);
                        return .{ .text = try hex_bytes(arena, d, hex, inner_field) };
                    }
                    return refuse(arena, d, "{s}: \"{s}\": a cell's object is one of real, " ++
                        "real_bits, blob, text_hex", .{ field, name });
                },
                else => return refuse(arena, d, "{s}: a cell is an integer, a string, null, " ++
                    "or {{\"real\"}}, {{\"real_bits\"}}, {{\"blob\"}}, {{\"text_hex\"}}", .{field}),
            }
        }

        fn real_read(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            json: std.json.Value,
            field: []const u8,
        ) Error!f64 {
            switch (json) {
                .number_string => |number| {
                    const real = std.fmt.parseFloat(f64, number) catch unreachable;
                    if (std.math.isInf(real)) {
                        return refuse(arena, d, "{s}: {s} is past the largest real; an " ++
                            "infinity is written \"Infinity\"", .{ field, number });
                    }
                    return real;
                },
                .string => |name| {
                    if (std.mem.eql(u8, name, "Infinity")) return std.math.inf(f64);
                    if (std.mem.eql(u8, name, "-Infinity")) return -std.math.inf(f64);
                    return refuse(arena, d, "{s}: \"{s}\": a real is a number, \"Infinity\" " ++
                        "or \"-Infinity\" (a NaN is written {{\"real_bits\": ...}})", .{
                        field,
                        name,
                    });
                },
                else => return refuse(arena, d, "{s}: a real is a number", .{field}),
            }
        }

        // The JSON's shapes, each refusal naming its field.

        fn concat(arena: std.mem.Allocator, a: []const u8, b: []const u8) Error![]const u8 {
            return std.mem.concat(arena, u8, &.{ a, b });
        }

        /// Refuses a field of `object` that is in neither list, and one
        /// of `required` that is missing.
        fn fields_known(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            object: std.json.ObjectMap,
            where: []const u8,
            required: []const []const u8,
            optional: []const []const u8,
        ) Error!void {
            for (object.keys()) |key| {
                for (required) |name| {
                    if (std.mem.eql(u8, key, name)) break;
                } else for (optional) |name| {
                    if (std.mem.eql(u8, key, name)) break;
                } else return refuse(arena, d, "{s}{s}: not a field of this CALL", .{ where, key });
            }
            for (required) |name| {
                if (!object.contains(name)) {
                    return refuse(arena, d, "{s}{s}: missing", .{ where, name });
                }
            }
        }

        fn field_get(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            object: std.json.ObjectMap,
            where: []const u8,
            name: []const u8,
        ) Error!std.json.Value {
            return object.get(name) orelse refuse(arena, d, "{s}{s}: missing", .{ where, name });
        }

        fn object_of(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: std.json.Value,
            field: []const u8,
        ) Error!std.json.ObjectMap {
            if (value != .object) return refuse(arena, d, "{s}: an object {{...}}", .{field});
            return value.object;
        }

        fn array_of(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: std.json.Value,
            field: []const u8,
        ) Error![]const std.json.Value {
            if (value != .array) return refuse(arena, d, "{s}: a list [...]", .{field});
            return value.array.items;
        }

        fn string_of(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: std.json.Value,
            field: []const u8,
        ) Error![]const u8 {
            if (value != .string) return refuse(arena, d, "{s}: a string", .{field});
            return value.string;
        }

        fn integer_of(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            comptime T: type,
            value: std.json.Value,
            field: []const u8,
        ) Error!T {
            if (value != .number_string) return refuse(arena, d, "{s}: an integer", .{field});
            return std.fmt.parseInt(T, value.number_string, 10) catch refuse(arena, d, "{s}: " ++
                "{s}: an integer from {d} to {d}", .{
                field,
                value.number_string,
                std.math.minInt(T),
                std.math.maxInt(T),
            });
        }

        /// A byte string: a JSON string, or `{"hex": ...}` for bytes that
        /// are not UTF-8.
        fn bytes_of(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: std.json.Value,
            field: []const u8,
        ) Error![]const u8 {
            if (value == .string) return value.string;
            if (value == .object and value.object.count() == 1) {
                if (value.object.get("hex")) |hex| {
                    const hex_field = try concat(arena, field, ".hex");
                    return hex_bytes(arena, d, try string_of(arena, d, hex, hex_field), hex_field);
                }
            }
            return refuse(arena, d, "{s}: a string, or {{\"hex\": ...}}", .{field});
        }

        fn hex_bytes(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            hex: []const u8,
            field: []const u8,
        ) Error![]const u8 {
            const bytes = try arena.alloc(u8, hex.len / 2);
            if (hex.len % 2 != 0) {
                return refuse(arena, d, "{s}: hex is two digits a byte", .{field});
            }
            return std.fmt.hexToBytes(bytes, hex) catch
                refuse(arena, d, "{s}: not hex digits", .{field});
        }

        /// Exactly `bytes.len` bytes of hex.
        fn hex_fixed(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            bytes: []u8,
            value: std.json.Value,
            field: []const u8,
        ) Error!void {
            const hex = try string_of(arena, d, value, field);
            if (hex.len != 2 * bytes.len) {
                return refuse(arena, d, "{s}: {d} hex digits", .{ field, 2 * bytes.len });
            }
            _ = std.fmt.hexToBytes(bytes, hex) catch
                return refuse(arena, d, "{s}: not hex digits", .{field});
        }

        /// An id: 32 hex digits, as the server writes them.
        fn id_of(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: std.json.Value,
            field: []const u8,
        ) Error!u128 {
            var bytes: [16]u8 = undefined;
            try hex_fixed(arena, d, &bytes, value, field);
            return std.mem.readInt(u128, &bytes, .big);
        }

        fn id_or_null_of(
            arena: std.mem.Allocator,
            d: *Diagnostic,
            value: std.json.Value,
            field: []const u8,
        ) Error!u128 {
            if (value == .null) return 0;
            const id = try id_of(arena, d, value, field);
            if (id == 0) {
                return refuse(arena, d, "{s}: nobody is written null, not zeros", .{field});
            }
            return id;
        }

        // =============================================================
        // Write: a CALL as text.
        // =============================================================

        /// The text of a checked CALL: its fields in one order, two
        /// spaces an indent, a row to a line.
        pub fn text_write(arena: std.mem.Allocator, w: anytype, call: *const Call) !void {
            try w.print("{{\n  \"tiger_web_call\": {d},\n", .{format_version});
            try w.print("  \"kind\": \"{s}\",\n", .{@tagName(call.kind)});
            try w.print("  \"request_id\": {d},\n", .{call.request_id});
            if (call.operation) |operation| {
                try w.print("  \"operation\": \"{s}\",\n", .{@tagName(operation)});
                try w.print("  \"id\": \"{x:0>32}\",\n", .{call.id});
            }
            try context_write(w, &call.context);
            switch (call.kind) {
                .route_prefetch, .handle_render => try route_write(w, call.route),
                .submitted_prefetch => assert(call.route == null),
            }
            try body_write(arena, w, call.body, bytes_names(call.route != null));
            if (call.kind == .handle_render) {
                try w.writeAll(",\n  \"rows\": [");
                for (call.rows, 0..) |row_set, index| {
                    try w.writeAll(if (index == 0) "\n" else ",\n");
                    try row_set_write(w, row_set);
                }
                try w.writeAll(if (call.rows.len == 0) "]" else "\n  ]");
            }
            if (call.answer) |answer| {
                try w.writeAll(",\n  \"answer\": {\n    \"handlers\": ");
                if (answer.handlers == 0) {
                    try w.writeAll("null");
                } else {
                    try w.print("\"{x:0>32}\"", .{answer.handlers});
                }
                try w.print(",\n    \"hex\": \"{s}\"\n  }}", .{
                    std.fmt.fmtSliceHexLower(answer.result),
                });
            }
            try w.writeAll("\n}\n");
        }

        fn context_write(w: anytype, context: *const protocol.OperationContext) !void {
            try w.print("  \"context\": {{\n    \"time_ms\": {d},\n", .{context.now_ms});
            if (time_readable(context.now_ms)) {
                try w.writeAll("    \"time\": \"");
                try failures_command.time_write(w, context.now_ms);
                try w.writeAll("\",\n");
            }
            try w.writeAll("    \"visitor\": ");
            try id_or_null_write(w, context.visitor);
            try w.writeAll(",\n    \"user\": ");
            try id_or_null_write(w, context.user);
            try w.print(",\n    \"seed\": \"{s}\",\n    \"dispatch\": ", .{
                std.fmt.fmtSliceHexLower(&context.seed),
            });
            assert(context.dispatch.valid());
            if (context.dispatch.page == 0) {
                try w.writeAll("null");
            } else {
                try w.print("{{\"page\": \"{x:0>32}\", \"order\": {d}}}", .{
                    context.dispatch.page,
                    context.dispatch.order,
                });
            }
            try w.writeAll("\n  },\n");
        }

        fn id_or_null_write(w: anytype, id: u128) !void {
            if (id == 0) return w.writeAll("null");
            try w.print("\"{x:0>32}\"", .{id});
        }

        fn route_write(w: anytype, route_maybe: ?Route) !void {
            const route = route_maybe orelse return w.writeAll("  \"route\": null,\n");
            try w.print("  \"route\": {{\n    \"method\": \"{s}\",\n    \"path\": ", .{
                method_name(route.method),
            });
            try bytes_write(w, route.path);
            if (route.params) |params| {
                try w.writeAll(",\n    \"params\": [");
                for (params, 0..) |values, index| {
                    try w.writeAll(if (index == 0) "\n      " else ",\n      ");
                    try values_write(w, values);
                }
                try w.writeAll(if (params.len == 0) "]" else "\n    ]");
            }
            try w.writeAll("\n  },\n");
        }

        /// A byte string: a JSON string when it is UTF-8, else
        /// `{"hex": ...}`.
        fn bytes_write(w: anytype, bytes: []const u8) !void {
            if (std.unicode.utf8ValidateSlice(bytes)) {
                return std.json.encodeJsonString(bytes, .{}, w);
            }
            try w.print("{{\"hex\": \"{s}\"}}", .{std.fmt.fmtSliceHexLower(bytes)});
        }

        /// The body: as JSON when it is JSON written as the text writes
        /// it (compact, as `JSON.stringify` writes it), so that it reads
        /// and edits as JSON; else its text, or its hex.
        fn body_write(
            arena: std.mem.Allocator,
            w: anytype,
            body: []const u8,
            names: BytesNames,
        ) !void {
            if (try body_json(arena, body)) return w.print("  \"{s}\": {s}", .{ names.json, body });
            if (std.unicode.utf8ValidateSlice(body)) {
                try w.print("  \"{s}\": ", .{names.text});
                return std.json.encodeJsonString(body, .{}, w);
            }
            try w.print("  \"{s}\": \"{s}\"", .{ names.hex, std.fmt.fmtSliceHexLower(body) });
        }

        /// Whether `body` is JSON that, parsed and written compact, is
        /// these bytes again: then the text holds it as JSON and gives
        /// it back exactly.
        fn body_json(arena: std.mem.Allocator, body: []const u8) error{OutOfMemory}!bool {
            if (body.len == 0) return false;
            if (!std.unicode.utf8ValidateSlice(body)) return false;
            const value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{
                .duplicate_field_behavior = .@"error",
                .parse_numbers = false,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return false,
            };
            var again = std.ArrayList(u8).init(arena);
            std.json.stringify(value, .{}, again.writer()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
            };
            return std.mem.eql(u8, again.items, body);
        }

        fn row_set_write(w: anytype, row_set: RowSet) !void {
            try w.writeAll("    {\n      \"key\": ");
            try std.json.encodeJsonString(row_set.key, .{}, w);
            try w.writeAll(",\n      \"columns\": [");
            for (row_set.columns, 0..) |column, index| {
                if (index > 0) try w.writeAll(", ");
                try bytes_write(w, column);
            }
            try w.writeAll("],\n      \"rows\": [");
            for (row_set.rows, 0..) |row, index| {
                try w.writeAll(if (index == 0) "\n        " else ",\n        ");
                try values_write(w, row);
            }
            try w.writeAll(if (row_set.rows.len == 0) "]\n    }" else "\n      ]\n    }");
        }

        fn values_write(w: anytype, values: []const protocol.Value) !void {
            try w.writeAll("[");
            for (values, 0..) |value, index| {
                if (index > 0) try w.writeAll(", ");
                try value_write(w, value);
            }
            try w.writeAll("]");
        }

        fn value_write(w: anytype, value: protocol.Value) !void {
            switch (value) {
                .integer => |integer| try w.print("{d}", .{integer}),
                .float => |real| try real_write(w, real),
                .text => |bytes| if (std.unicode.utf8ValidateSlice(bytes)) {
                    try std.json.encodeJsonString(bytes, .{}, w);
                } else {
                    try w.print("{{\"text_hex\": \"{s}\"}}", .{std.fmt.fmtSliceHexLower(bytes)});
                },
                .blob => |bytes| try w.print("{{\"blob\": \"{s}\"}}", .{
                    std.fmt.fmtSliceHexLower(bytes),
                }),
                .null => try w.writeAll("null"),
            }
        }
    };
}

/// A real as the text writes it: its shortest digits that read back as
/// the same 64 bits, in plain decimals between 10^-5 and 10^16 and in
/// scientific notation outside; infinities by name; a NaN by its bits,
/// as NaNs differ in their payload and JSON has no word for one.
fn real_write(w: anytype, real: f64) !void {
    if (std.math.isNan(real)) {
        return w.print("{{\"real_bits\": \"{x:0>16}\"}}", .{@as(u64, @bitCast(real))});
    }
    if (std.math.isInf(real)) {
        return w.print("{{\"real\": \"{s}\"}}", .{if (real > 0) "Infinity" else "-Infinity"});
    }
    const magnitude = @abs(real);
    const decimal = magnitude == 0 or (magnitude >= 1e-5 and magnitude < 1e16);
    var buffer: [std.fmt.format_float.bufferSize(.decimal, f64)]u8 = undefined;
    const digits = std.fmt.formatFloat(&buffer, real, .{
        .mode = if (decimal) .decimal else .scientific,
    }) catch unreachable;
    try w.print("{{\"real\": {s}}}", .{digits});
}

/// Whether a time is written in its readable form too: the calendar's
/// arithmetic holds from 1970 to the year 9999.
fn time_readable(time_ms: i64) bool {
    return time_ms >= 0 and time_ms < year_10000_ms;
}

const year_10000_ms: i64 = 253_402_300_800_000;

fn method_name(method: http.Method) []const u8 {
    return switch (method) {
        .get => "GET",
        .put => "PUT",
        .post => "POST",
        .delete => "DELETE",
    };
}

/// `2026-12-12T07:29:47.123Z` (`failures_command.time_write`'s form,
/// exactly) as milliseconds since 1970, or null when it is not that
/// form, or not a day of the calendar.
pub fn time_parse(text: []const u8) ?i64 {
    if (text.len != "2026-12-12T07:29:47.123Z".len) return null;
    for (text, "dddd-dd-ddTdd:dd:dd.dddZ") |char, shape| {
        if (shape == 'd') {
            if (!std.ascii.isDigit(char)) return null;
        } else if (char != shape) return null;
    }
    const year = std.fmt.parseInt(u16, text[0..4], 10) catch unreachable;
    const month = std.fmt.parseInt(u8, text[5..7], 10) catch unreachable;
    const day = std.fmt.parseInt(u8, text[8..10], 10) catch unreachable;
    const hour = std.fmt.parseInt(u8, text[11..13], 10) catch unreachable;
    const minute = std.fmt.parseInt(u8, text[14..16], 10) catch unreachable;
    const second = std.fmt.parseInt(u8, text[17..19], 10) catch unreachable;
    const milli = std.fmt.parseInt(u16, text[20..23], 10) catch unreachable;
    if (year < 1970) return null;
    if (month < 1 or month > 12) return null;
    const leap: std.time.epoch.YearLeapKind =
        if (std.time.epoch.isLeapYear(year)) .leap else .not_leap;
    const month_days = std.time.epoch.getDaysInMonth(leap, @enumFromInt(month));
    if (day < 1 or day > month_days) return null;
    if (hour > 23 or minute > 59 or second > 59) return null;
    // Days since 1970 of the year's first day, then of the month's.
    var days: i64 = 0;
    var y: u16 = 1970;
    while (y < year) : (y += 1) days += std.time.epoch.getDaysInYear(y);
    var m: u8 = 1;
    while (m < month) : (m += 1) days += std.time.epoch.getDaysInMonth(leap, @enumFromInt(m));
    days += day - 1;
    const seconds = days * std.time.s_per_day + @as(i64, hour) * 3600 + @as(i64, minute) * 60 +
        second;
    return seconds * std.time.ms_per_s + milli;
}

// =====================================================================
// Tests
// =====================================================================

/// A project of every role, for the tests here and `call_text_fuzz.zig`:
/// reads of none, one and two queries, a worker, a cron, a native one,
/// and two operations the worker submits: `thing_made`, which it names
/// and which has no address, and `add_thing`, its failure operation,
/// which is a request's too.
pub const TestProject = struct {
    pub const Operation = enum(protocol.OperationValue) {
        root = 0,
        get_thing = 1,
        list_things = 2,
        make_thing = 3,
        sweep = 4,
        native_thing = 5,
        add_thing = 6,
        thing_made = 7,
    };
    pub const request_body_max: u32 = 64;
    pub const body_max: u32 = 128;
    pub const prefetch_keys = [_][]const []const u8{
        &.{},
        &.{"thing"},
        &.{ "things", "count" },
        &.{},
        &.{"stale"},
        &.{},
        &.{},
        &.{"thing"},
    };

    pub fn role(operation: Operation) Role {
        return switch (operation) {
            .root, .get_thing, .list_things, .add_thing, .thing_made => .request,
            .make_thing => .worker,
            .sweep => .cron,
            .native_thing => .native,
        };
    }

    pub fn submitted(operation: Operation) bool {
        return switch (operation) {
            .thing_made, .add_thing => true,
            .root, .get_thing, .list_things, .make_thing, .sweep, .native_thing => false,
        };
    }
};

const testing = std.testing;
const TestText = CallTextType(TestProject);

fn test_contains(text: []const u8, expected: []const u8) !void {
    if (std.mem.indexOf(u8, text, expected) == null) {
        std.debug.print("missing {s} in\n{s}\n", .{ expected, text });
        return error.TestUnexpectedResult;
    }
}

const test_seed: handler_random.Seed = .{0x5e} ** handler_random.seed_size;
const test_visitor: u128 = 0x0123456789abcdef0123456789abcdef;

/// A CALL of each kind, as a server sends them: one trip with
/// parameters and every type of cell, two trips, a cron's, the two trips
/// of an operation a worker named, its failure operation's first trip,
/// and a route_prefetch.
fn test_calls(arena: std.mem.Allocator) ![]const TestText.Call {
    const nan_payload: f64 = @bitCast(@as(u64, 0x7ff8_0000_dead_beef));
    const thing_rows = try arena.dupe([]const protocol.Value, &.{
        &.{ .{ .integer = -7 }, .{ .text = "a \"thing\"\n\u{e9}" }, .{ .float = 1.5 } },
        &.{ .{ .integer = std.math.maxInt(i64) }, .{ .text = "\xff\xfe" }, .{ .float = -0.0 } },
        &.{ .null, .{ .blob = "\x00\x01\xff" }, .{ .float = nan_payload } },
        &.{
            .{ .integer = std.math.minInt(i64) },
            .{ .text = "" },
            .{ .float = std.math.inf(f64) },
        },
        &.{ .{ .integer = 0 }, .{ .blob = "" }, .{ .float = 1e-300 } },
        &.{ .{ .integer = 1 }, .null, .{ .float = 123456789012345678 } },
    });
    const one_trip: TestText.Call = .{
        .kind = .handle_render,
        .request_id = 42,
        .context = .{
            .now_ms = 1_765_000_000_123,
            .visitor = test_visitor,
            .user = 9,
            .seed = test_seed,
            .dispatch = .{ .page = 0xfeedface, .order = 4_294_967_295 },
        },
        .operation = .get_thing,
        .id = 0xfeed,
        .route = .{
            .method = .get,
            .path = "/things/000000000000000000000000000000fe?x=%20",
            .params = &.{&.{ .{ .text = "fe" }, .{ .integer = 3 }, .null }},
        },
        .body = "",
        .rows = try arena.dupe(TestText.RowSet, &.{.{
            .key = "thing",
            .columns = &.{ "id", "name", "\xffprice" },
            .rows = thing_rows,
        }}),
    };
    const two_trips: TestText.Call = .{
        .kind = .handle_render,
        .request_id = 7,
        .context = .{
            .now_ms = 1,
            .visitor = 1,
            .user = 0,
            .seed = test_seed,
            .dispatch = http.Dispatch.none,
        },
        .operation = .list_things,
        .id = 0,
        .route = null,
        .body = "{\"name\":\"x\",\"n\":[1,2.5e3,-0]}",
        .rows = &.{
            .{ .key = "things", .columns = &.{}, .rows = &.{} },
            .{ .key = "count", .columns = &.{"n"}, .rows = &.{&.{.{ .integer = 2 }}} },
        },
    };
    const cron: TestText.Call = .{
        .kind = .handle_render,
        .request_id = std.math.maxInt(u64),
        .context = .{
            .now_ms = 1 << 53,
            .visitor = 0,
            .user = 0,
            .seed = test_seed,
            .dispatch = http.Dispatch.none,
        },
        .operation = .sweep,
        .id = 0,
        .route = null,
        .body = "\x00not text\xff",
        .rows = &.{.{ .key = "stale", .columns = &.{"id"}, .rows = &.{} }},
    };
    const named: TestText.Call = .{
        .kind = .submitted_prefetch,
        .request_id = 1,
        .context = .{
            .now_ms = 1_765_000_000_000,
            .visitor = 0,
            .user = 0,
            .seed = test_seed,
            .dispatch = http.Dispatch.none,
        },
        .operation = .thing_made,
        .id = std.math.maxInt(u128),
        .route = null,
        .body = "{ \"spaced\": true }",
        .rows = &.{},
    };
    var named_handle = named;
    named_handle.kind = .handle_render;
    named_handle.request_id = 2;
    named_handle.rows = &.{.{ .key = "thing", .columns = &.{"id"}, .rows = &.{&.{.null}} }};
    var failure = named;
    failure.operation = .add_thing;
    failure.body = "{\"worker\":\"make_thing\",\"ended\":\"no_answer\",\"data\":{\"n\":1}}";
    const route_prefetch: TestText.Call = .{
        .kind = .route_prefetch,
        .request_id = 3,
        .context = .{
            .now_ms = 1_765_000_000_000,
            .visitor = test_visitor,
            .user = 0,
            .seed = test_seed,
            .dispatch = http.Dispatch.none,
        },
        .operation = null,
        .id = 0,
        .route = .{ .method = .post, .path = "/things", .params = null },
        .body = "{\"name\":\"x\"}",
        .rows = &.{},
    };
    return arena.dupe(TestText.Call, &.{
        one_trip,
        two_trips,
        cron,
        named,
        named_handle,
        failure,
        route_prefetch,
    });
}

test "call text: a CALL of each kind, written and encoded again, is its bytes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};
    for (try test_calls(arena)) |call| {
        try TestText.call_check(arena, &call, &diagnostic);
        const frame = try arena.create([protocol.frame_max]u8);
        const len = try TestText.call_encode(arena, frame, &call);
        // export_text asserts the round trip; import gives the bytes.
        const text = try TestText.export_text(arena, frame[0..len], null, &diagnostic);
        const again = try arena.create([protocol.frame_max]u8);
        const imported = try TestText.import_frame(arena, text, again, &diagnostic);
        try testing.expectEqualSlices(u8, frame[0..len], again[0..imported.len]);
        try testing.expectEqual(null, imported.answer);
    }
}

test "call text: the text names its fields in a developer's terms" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};
    const calls = try test_calls(arena);
    const frame = try arena.create([protocol.frame_max]u8);
    var len = try TestText.call_encode(arena, frame, &calls[0]);
    var text = try TestText.export_text(arena, frame[0..len], null, &diagnostic);
    for ([_][]const u8{
        "\"kind\": \"handle_render\"",
        "\"operation\": \"get_thing\"",
        "\"id\": \"0000000000000000000000000000feed\"",
        "\"time_ms\": 1765000000123",
        "\"time\": \"2025-12-06T05:46:40.123Z\"",
        "\"user\": \"00000000000000000000000000000009\"",
        "\"method\": \"GET\"",
        "[\"fe\", 3, null]",
        "\"key\": \"thing\"",
        "\"columns\": [\"id\", \"name\", {\"hex\": \"ff7072696365\"}]",
        "[-7, \"a \\\"thing\\\"\\n\u{e9}\", {\"real\": 1.5}]",
        "{\"text_hex\": \"fffe\"}, {\"real\": -0}",
        "[null, {\"blob\": \"0001ff\"}, {\"real_bits\": \"7ff80000deadbeef\"}]",
        "{\"real\": \"Infinity\"}",
        "{\"real\": 1e-300}",
        "{\"real\": 1.2345678901234568e17}",
        "\"body_text\": \"\"",
    }) |expected| try test_contains(text, expected);
    // A JSON body written compact is JSON in the text; one that is not
    // is its text, and bytes that are not UTF-8 are hex.
    len = try TestText.call_encode(arena, frame, &calls[1]);
    text = try TestText.export_text(arena, frame[0..len], null, &diagnostic);
    try test_contains(text, "\"data\": {\"name\":\"x\",\"n\":[1,2.5e3,-0]}");
    try test_contains(text, "\"visitor\": \"00000000000000000000000000000001\"");
    len = try TestText.call_encode(arena, frame, &calls[2]);
    text = try TestText.export_text(arena, frame[0..len], null, &diagnostic);
    try test_contains(text, "\"data_hex\": \"006e6f742074657874ff\"");
    try test_contains(text, "\"route\": null");
    // A submitted operation's first trip: no request, no browser.
    len = try TestText.call_encode(arena, frame, &calls[3]);
    text = try TestText.export_text(arena, frame[0..len], null, &diagnostic);
    try test_contains(text, "\"kind\": \"submitted_prefetch\"");
    try test_contains(text, "\"operation\": \"thing_made\"");
    try test_contains(text, "\"id\": \"ffffffffffffffffffffffffffffffff\"");
    try test_contains(text, "\"visitor\": null");
    try test_contains(text, "\"data_text\": \"{ \\\"spaced\\\": true }\"");
    try testing.expect(std.mem.indexOf(u8, text, "\"route\"") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\"rows\"") == null);
    len = try TestText.call_encode(arena, frame, &calls[5]);
    text = try TestText.export_text(arena, frame[0..len], null, &diagnostic);
    try test_contains(text, "\"data\": {\"worker\":\"make_thing\",\"ended\":\"no_answer\",");
}

test "call text: an edited text is encoded as edited" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};
    const text =
        \\{
        \\  "tiger_web_call": 2,
        \\  "kind": "handle_render",
        \\  "operation": "list_things",
        \\  "id": "00000000000000000000000000000000",
        \\  "context": {"time": "2026-12-12T07:29:47.123Z",
        \\    "visitor": "00000000000000000000000000000001", "user": null,
        \\    "seed": "5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e",
        \\    "dispatch": {"page": "000000000000000000000000000000ff", "order": 2}},
        \\  "route": null,
        \\  "data": { "name": "edited", "n": [1, 2] },
        \\  "rows": [
        \\    {"key": "things", "columns": ["id"], "rows": [[1], [2]]},
        \\    {"key": "count", "columns": ["n"], "rows": [[{"real": 2}]]}
        \\  ]
        \\}
    ;
    const frame = try arena.create([protocol.frame_max]u8);
    const len = (try TestText.import_frame(arena, text, frame, &diagnostic)).len;
    const call = try TestText.call_decode(arena, frame[0..len], &diagnostic);
    try testing.expectEqual(@as(u64, 1), call.request_id);
    try testing.expectEqual(http.Dispatch{ .page = 0xff, .order = 2 }, call.context.dispatch);
    try testing.expectEqual(@as(i64, 1_797_060_587_123), call.context.now_ms);
    try testing.expectEqualStrings("{\"name\":\"edited\",\"n\":[1,2]}", call.body);
    try testing.expectEqual(@as(usize, 2), call.rows[0].rows.len);
    try testing.expectEqual(@as(f64, 2), call.rows[1].rows[0][0].float);
    // The frame it gives is one its export accepts.
    _ = try TestText.export_text(arena, frame[0..len], null, &diagnostic);
}

test "call text: what is not a CALL is refused, naming the field" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const calls = try test_calls(arena);
    var diagnostic: Diagnostic = .{};
    const frame = try arena.create([protocol.frame_max]u8);
    const len = try TestText.call_encode(arena, frame, &calls[1]);
    const text = try TestText.export_text(arena, frame[0..len], null, &diagnostic);
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{
            "\"operation\": \"list_things\"",
            "\"operation\": \"lost_things\"",
            "operation: \"lost_things\": no action",
        },
        .{
            "\"operation\": \"list_things\"",
            "\"operation\": \"native_thing\"",
            "native Zig handler",
        },
        .{
            "\"operation\": \"list_things\"",
            "\"operation\": \"make_thing\"",
            "operation: .make_thing is a worker: its function runs in a worker process",
        },
        .{ "\"operation\": \"list_things\"", "\"operation\": \"root\"", "never given" },
        .{ "\"kind\": \"handle_render\"", "\"kind\": \"handle\"", "kind: \"handle\"" },
        .{
            "\"kind\": \"handle_render\"",
            "\"kind\": \"submitted_prefetch\"",
            "route: not a field",
        },
        .{ "\"tiger_web_call\": 3", "\"tiger_web_call\": 1", "tiger_web_call:" },
        .{ "\"tiger_web_call\": 3", "\"tiger_web_call\": 4", "tiger_web_call:" },
        .{ "\"request_id\": 7", "\"request_id\": 7, \"extra\": 1", "extra: not a field" },
        .{ "\"request_id\": 7", "\"request_id\": -7", "request_id: -7" },
        .{
            "\"user\": null",
            "\"user\": \"00000000000000000000000000000000\"",
            "context.user: nobody",
        },
        .{ "\"user\": null", "\"user\": null, \"who\": 1", "context.who: not a field" },
        .{
            "\"time_ms\": 1,\n    \"time\": \"1970-01-01T00:00:00.001Z\",",
            "\"time_ms\": 0,",
            "context.time_ms: 0",
        },
        .{
            "\"time\": \"1970-01-01T00:00:00.001Z\"",
            "\"time\": \"1970-01-01T00:00:00.002Z\"",
            "context.time: says 2 ms and context.time_ms 1",
        },
        .{
            "\"time\": \"1970-01-01T00:00:00.001Z\"",
            "\"time\": \"1970-02-30T00:00:00.001Z\"",
            "context.time: \"1970-02-30",
        },
        .{ "\"seed\": \"5e", "\"seed\": \"5", "context.seed: 64 hex digits" },
        .{ "\"dispatch\": null", "\"dispatch\": 1", "context.dispatch: an object" },
        .{ ",\n    \"dispatch\": null", "", "context.dispatch: missing" },
        .{
            "\"dispatch\": null",
            "\"dispatch\": {\"page\": \"" ++ "0" ** 32 ++ "\", \"order\": 1}",
            "context.dispatch.page: zeros",
        },
        .{
            "\"dispatch\": null",
            "\"dispatch\": {\"page\": \"" ++ "0" ** 31 ++ "1\", \"order\": 0}",
            "context.dispatch.order: 0",
        },
        .{
            "\"dispatch\": null",
            "\"dispatch\": {\"page\": \"" ++ "0" ** 31 ++ "1\", \"order\": 4294967296}",
            "context.dispatch.order: 4294967296",
        },
        .{
            "\"dispatch\": null",
            "\"dispatch\": {\"page\": \"" ++ "0" ** 31 ++ "1\"}",
            "context.dispatch.order: missing",
        },
        .{
            "\"dispatch\": null",
            "\"dispatch\": {\"page\": \"1\", \"order\": 1}",
            "context.dispatch.page: 32 hex digits",
        },
        .{
            "\"dispatch\": null",
            "\"dispatch\": {\"page\": \"" ++ "0" ** 31 ++ "1\", \"order\": 1, \"x\": 1}",
            "context.dispatch.x: not a field",
        },
        .{ "\"data\": {", "\"data_text\": \"\", \"data\": {", "data: give one of" },
        // `body` is the request's own body: on a CALL with no request,
        // the field's name before `data` does not belong.
        .{ "\"data\": {", "\"body\": {", "body: not a field" },
        .{ "\"key\": \"count\"", "\"key\": \"total\"", "rows[1].key: \"total\"" },
        .{
            "\"columns\": [\"n\"]",
            "\"columns\": [\"n\", \"m\"]",
            "rows[1].rows[0]: 1 cells for 2 columns",
        },
        .{ "[2]", "[2.5]", "rows[1].rows[0][0]: 2.5 is not an integer" },
        .{ "[2]", "[{\"real\": 1e999}]", "past the largest real" },
        .{ "[2]", "[true]", "rows[1].rows[0][0]: a cell is" },
        .{ "[2]", "[{\"blob\": \"0g\"}]", "rows[1].rows[0][0].blob: not hex" },
        // A CALL that carries the request holds its body as `body`.
        .{
            "\"route\": null,\n  \"data\":",
            "\"route\": {\"method\": \"GET\", \"path\": \"/x\"},\n  \"body\":",
            "route.params: missing",
        },
        .{
            "\"route\": null,\n  \"data\":",
            "\"route\": {\"method\": \"GET\", \"path\": \"x\", \"params\": [[], []]},\n  \"body\":",
            "route.path: a path begins",
        },
        .{
            "\"route\": null,\n  \"data\":",
            "\"route\": {\"method\": \"GOT\", \"path\": \"/x\", \"params\": [[], []]}," ++
                "\n  \"body\":",
            "route.method: \"GOT\"",
        },
        .{
            "\"route\": null,\n  \"data\":",
            "\"route\": {\"method\": \"GET\", \"path\": \"/x\", \"params\": [[]]},\n  \"body\":",
            "route.params: 1 lists; the prefetch of .list_things makes 2",
        },
        .{
            "\"route\": null",
            "\"route\": {\"method\": \"GET\", \"path\": \"/x\", \"params\": [[], []]}",
            "data: not a field",
        },
        .{ "\"rows\": [", "\"rows\": [], \"x\": [", "x: not a field" },
        .{ "\n}\n", "\n", "not JSON, at line" },
        .{ "\"request_id\": 7", "\"request_id\": 7, \"request_id\": 8", "a field given twice" },
    };
    for (cases) |case| {
        const edited = try std.mem.replaceOwned(u8, arena, text, case[0], case[1]);
        try testing.expect(!std.mem.eql(u8, edited, text));
        diagnostic = .{};
        if (TestText.import_frame(arena, edited, frame, &diagnostic)) |_| {
            std.debug.print("not refused: \"{s}\"\n", .{case[1]});
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.Refused, err);
        if (std.mem.indexOf(u8, diagnostic.message, case[2]) == null) {
            std.debug.print("expected \"{s}\" in \"{s}\"\n", .{ case[2], diagnostic.message });
            return error.TestUnexpectedResult;
        }
    }
}

/// A RESULT of `request_id`: its flag, then `data`.
fn test_result(
    arena: std.mem.Allocator,
    request_id: u64,
    flag: protocol.ResultFlag,
    data: []const u8,
) ![]u8 {
    const result = try arena.alloc(u8, protocol.result_prefix_size + data.len);
    const len = protocol.build_result(result, request_id, flag, data).?;
    assert(len == result.len);
    return result;
}

test "call text: a CALL with its answer, written and read again, is its bytes and its answer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};
    const fingerprint: u128 = 0x9f3a51c0e2d4_0000_0000_0000_0000_0001;
    for (try test_calls(arena), 0..) |call, index| {
        const frame = try arena.create([protocol.frame_max]u8);
        const len = try TestText.call_encode(arena, frame, &call);
        // A flag of each kind, a byte past them (a record keeps an
        // answer as it came), data and none, handlers known and not.
        const flags = [_]u8{ 0x00, 0x01, 0x02, 0x03, 0xee };
        const flag = flags[index % flags.len];
        const result = try test_result(arena, call.request_id, .success, "\x00\xff answer");
        result[protocol.result_prefix_size - 1] = flag;
        const answers = [_]Answer{
            .{ .handlers = fingerprint, .result = result },
            .{ .handlers = 0, .result = result[0..protocol.result_prefix_size] },
        };
        for (answers) |answer| {
            const text = try TestText.export_text(arena, frame[0..len], answer, &diagnostic);
            try test_contains(text, "\"tiger_web_call\": 3,\n");
            try test_contains(text, if (answer.handlers == 0)
                "\n  \"answer\": {\n    \"handlers\": null,\n    \"hex\": \"11"
            else
                "\n  \"answer\": {\n    \"handlers\": \"9f3a51c0e2d40000000000000000" ++
                    "0001\",\n    \"hex\": \"11");
            const again = try arena.create([protocol.frame_max]u8);
            const imported = try TestText.import_frame(arena, text, again, &diagnostic);
            try testing.expectEqualSlices(u8, frame[0..len], again[0..imported.len]);
            try testing.expectEqual(answer.handlers, imported.answer.?.handlers);
            try testing.expectEqualSlices(u8, answer.result, imported.answer.?.result);
        }
    }
}

test "call text: an answer that is not a RESULT of its CALL is refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const calls = try test_calls(arena);
    var diagnostic: Diagnostic = .{};
    const frame = try arena.create([protocol.frame_max]u8);
    const len = try TestText.call_encode(arena, frame, &calls[1]);
    assert(calls[1].request_id == 7);
    const answer: Answer = .{
        .handlers = 0xab,
        .result = try test_result(arena, 7, .success, "data"),
    };
    const text = try TestText.export_text(arena, frame[0..len], answer, &diagnostic);
    // The RESULT: its tag, request 7, the flag `success`, then "data".
    const hex = "\"hex\": \"11" ++ "0000000000000007" ++ "00" ++ "64617461\"";
    try test_contains(text, hex);
    const handlers = "\"handlers\": \"000000000000000000000000000000ab\"";
    try test_contains(text, handlers);
    const answer_field = "\"answer\": {\n    " ++ handlers ++ ",\n    " ++ hex ++ "\n  }";
    try test_contains(text, answer_field);
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        // The request id: a CALL's answer is its own.
        .{ "\"request_id\": 7", "\"request_id\": 8", "the RESULT of request 7, and this CALL " ++
            "is request 8" },
        .{ hex, "\"hex\": \"110000000000000007\"", "answer.hex: 9 bytes; a RESULT is at least 10" },
        .{ hex, "\"hex\": \"10000000000000000700\"", "answer.hex: begins with 10; a RESULT" },
        .{ hex, "\"hex\": \"1100000000000000070\"", "answer.hex: hex is two digits a byte" },
        .{ hex, "\"hex\": \"11000000000000000700zz\"", "answer.hex: not hex digits" },
        .{ hex, "\"hex\": 17", "answer.hex: a string" },
        .{ ",\n    " ++ hex, "", "answer.hex: missing" },
        .{ handlers, "\"handlers\": \"" ++ "0" ** 32 ++ "\"", "answer.handlers: handlers not " ++
            "known are written null" },
        .{ handlers, "\"handlers\": \"ab\"", "answer.handlers: 32 hex digits" },
        .{ handlers ++ ",", "", "answer.handlers: missing" },
        .{ handlers, handlers ++ ", \"page\": \"\"", "answer.page: not a field" },
        .{ answer_field, "\"answer\": null", "answer: an object" },
        // Version 2 has no answer.
        .{ "\"tiger_web_call\": 3", "\"tiger_web_call\": 2", "answer: not a field of this CALL" },
    };
    for (cases) |case| {
        const edited = try std.mem.replaceOwned(u8, arena, text, case[0], case[1]);
        try testing.expect(!std.mem.eql(u8, edited, text));
        diagnostic = .{};
        if (TestText.import_frame(arena, edited, frame, &diagnostic)) |_| {
            std.debug.print("not refused: \"{s}\"\n", .{case[1]});
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.Refused, err);
        if (std.mem.indexOf(u8, diagnostic.message, case[2]) == null) {
            std.debug.print("expected \"{s}\" in \"{s}\"\n", .{ case[2], diagnostic.message });
            return error.TestUnexpectedResult;
        }
    }
    // An export refuses an answer of another CALL, so a text it writes
    // always reads back.
    diagnostic = .{};
    const other: Answer = .{ .handlers = 0, .result = try test_result(arena, 8, .success, "") };
    try testing.expectError(
        error.Refused,
        TestText.export_text(arena, frame[0..len], other, &diagnostic),
    );
    try test_contains(diagnostic.message, "the RESULT of request 8, and this CALL is request 7");
    // A text of version 2, as written before the answer, reads as it did:
    // the same CALL, and no answer.
    const unanswered = try TestText.export_text(arena, frame[0..len], null, &diagnostic);
    const version_2 = try std.mem.replaceOwned(
        u8,
        arena,
        unanswered,
        "\"tiger_web_call\": 3",
        "\"tiger_web_call\": 2",
    );
    const again = try arena.create([protocol.frame_max]u8);
    const imported = try TestText.import_frame(arena, version_2, again, &diagnostic);
    try testing.expectEqualSlices(u8, frame[0..len], again[0..imported.len]);
    try testing.expectEqual(null, imported.answer);
}

test "call text: a submitted operation has no visitor; with one, it is a request's" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};
    const calls = try test_calls(arena);
    const named = calls[3];
    const named_handle = calls[4];
    const visitor = test_visitor;

    // Accepted: each road an operation is given, by its visitor.
    var accepted: [5]TestText.Call = .{ named, calls[5], named_handle, calls[1], calls[0] };
    accepted[3].operation = .add_thing; // A request's two trips, with a visitor.
    accepted[3].rows = &.{};
    for (accepted) |call| try TestText.call_check(arena, &call, &diagnostic);

    const Case = struct { call: TestText.Call, message: []const u8 };
    var cases: [12]Case = undefined;
    for (&cases) |*case| case.call = named;
    cases[0].call.context.visitor = visitor;
    cases[0].message = "context.visitor: a submitted_prefetch is of an action the server " ++
        "submits for a worker, which has no browser";
    cases[1].call.operation = .get_thing;
    cases[1].message = "kind: .get_thing is named by no worker";
    cases[2].call = calls[0];
    cases[2].call.context.visitor = 0;
    cases[2].call.context.user = 0;
    cases[2].call.context.dispatch = http.Dispatch.none;
    cases[2].message = "context.visitor: .get_thing is a request's action, and a request " ++
        "has a visitor";
    cases[3].call = calls[1];
    cases[3].call.operation = .add_thing;
    cases[3].call.rows = &.{};
    cases[3].call.context.visitor = 0;
    cases[3].call.route = .{ .method = .post, .path = "/things", .params = &.{} };
    cases[3].message = "context.visitor: .add_thing carries a request here";
    cases[4].call.operation = .make_thing;
    cases[4].message = "operation: .make_thing is a worker";
    cases[5].call = named_handle;
    cases[5].call.operation = .make_thing;
    cases[5].call.rows = &.{};
    cases[5].message = "operation: .make_thing is a worker";
    cases[6].call.operation = .sweep;
    cases[6].message = "kind: .sweep is a cron";
    cases[7].call.operation = .native_thing;
    cases[7].message = "native Zig handler";
    cases[8].call.operation = .root;
    cases[8].message = "never given";
    cases[9].call.route = .{ .method = .get, .path = "/x", .params = null };
    cases[9].message = "route: a submitted action has no request";
    cases[10].call.rows = named_handle.rows;
    cases[10].message = "rows: only a handle_render carries rows";
    cases[11].call.context.dispatch = .{ .page = 1, .order = 1 };
    cases[11].message = "context.dispatch: an order of dispatch with no visitor";
    for (cases) |case| {
        diagnostic = .{};
        try testing.expectError(error.Refused, TestText.call_check(arena, &case.call, &diagnostic));
        if (std.mem.indexOf(u8, diagnostic.message, case.message) == null) {
            std.debug.print("expected \"{s}\" in \"{s}\"\n", .{ case.message, diagnostic.message });
            return error.TestUnexpectedResult;
        }
    }

    // And from a text: the first trip given a visitor.
    const frame = try arena.create([protocol.frame_max]u8);
    const len = try TestText.call_encode(arena, frame, &named);
    const text = try TestText.export_text(arena, frame[0..len], null, &diagnostic);
    const given = try std.fmt.allocPrint(arena, "\"visitor\": \"{x:0>32}\"", .{visitor});
    const edited = try std.mem.replaceOwned(u8, arena, text, "\"visitor\": null", given);
    try testing.expect(!std.mem.eql(u8, edited, text));
    diagnostic = .{};
    const imported = TestText.import_frame(arena, edited, frame, &diagnostic);
    try testing.expectError(error.Refused, imported);
    try test_contains(diagnostic.message, "a submitted_prefetch is of an action");
}

test "call text: the limits a server holds its CALLs to" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};
    const calls = try test_calls(arena);
    const long = try arena.alloc(u8, protocol.cell_value_max + 1);
    @memset(long, 'a');
    const many_columns = try arena.alloc([]const u8, protocol.columns_max + 1);
    @memset(many_columns, "c");
    const Case = struct { call: TestText.Call, message: []const u8 };
    var cases: [7]Case = undefined;
    for (&cases) |*case| case.call = calls[0];
    cases[0].call.body = long[0 .. TestProject.request_body_max + 1];
    cases[0].message = "body: 65 bytes; the most is 64 (request_body_max)";
    cases[1].call = calls[1];
    cases[1].call.body = long[0 .. TestProject.body_max + 1];
    cases[1].message = "data: 129 bytes; the most is 128 (body_max)";
    cases[2].call.rows = &.{.{
        .key = "thing",
        .columns = &.{"x"},
        .rows = &.{&.{.{ .text = long }}},
    }};
    cases[2].message = "rows[0].rows[0][0]: 65536 bytes; the most is 65535";
    cases[3].call.rows = &.{.{
        .key = "thing",
        .columns = &.{long[0 .. protocol.column_name_max + 1]},
        .rows = &.{},
    }};
    cases[3].message = "rows[0].columns[0]: 129 bytes";
    cases[4].call.rows = &.{.{ .key = "thing", .columns = many_columns, .rows = &.{} }};
    cases[4].message = "rows[0].columns: 33; the most is 32";
    cases[5].call.route.?.path = try std.mem.concat(arena, u8, &.{
        "/",
        long[0..http.max_header_size],
    });
    cases[5].message = "route.path: 8193 bytes; the most is 8192";
    cases[6].call = calls[3];
    cases[6].call.body = long[0 .. TestProject.body_max + 1];
    cases[6].message = "data: 129 bytes; the most is 128 (body_max)";
    for (cases) |case| {
        diagnostic = .{};
        try testing.expectError(error.Refused, TestText.call_check(arena, &case.call, &diagnostic));
        if (std.mem.indexOf(u8, diagnostic.message, case.message) == null) {
            std.debug.print("expected \"{s}\" in \"{s}\"\n", .{ case.message, diagnostic.message });
            return error.TestUnexpectedResult;
        }
    }
    // A text over its most is refused before it is read.
    const frame = try arena.create([protocol.frame_max]u8);
    const huge = try arena.alloc(u8, text_size_max + 1);
    @memset(huge, ' ');
    diagnostic = .{};
    try testing.expectError(error.Refused, TestText.import_frame(arena, huge, frame, &diagnostic));
    try test_contains(diagnostic.message, "text_size_max");
}

test "call text: a time read is the time written, and only a day of the calendar is read" {
    var prng = stdx.PRNG.from_seed(0x5eed);
    var buffer: [64]u8 = undefined;
    for (0..10_000) |index| {
        const time_ms: i64 = switch (index) {
            0 => 0,
            1 => year_10000_ms - 1,
            2 => 951_782_400_000, // 2000-02-29
            else => @intCast(prng.int_inclusive(u64, year_10000_ms - 1)),
        };
        var stream = std.io.fixedBufferStream(&buffer);
        try failures_command.time_write(stream.writer(), time_ms);
        try testing.expectEqual(@as(?i64, time_ms), time_parse(stream.getWritten()));
    }
    for ([_][]const u8{
        "1969-12-31T23:59:59.999Z",
        "2026-02-29T00:00:00.000Z",
        "2026-13-01T00:00:00.000Z",
        "2026-00-01T00:00:00.000Z",
        "2026-01-00T00:00:00.000Z",
        "2026-01-01T24:00:00.000Z",
        "2026-01-01T00:60:00.000Z",
        "2026-01-01T00:00:60.000Z",
        "2026-01-01T00:00:00.000",
        "2026-01-01 00:00:00.000Z",
        "+026-01-01T00:00:00.000Z",
    }) |text| try testing.expectEqual(@as(?i64, null), time_parse(text));
}

test "call text: a real written is the same 64 bits read" {
    var prng = stdx.PRNG.from_seed(0x5eed);
    var buffer: [64]u8 = undefined;
    for (0..20_000) |index| {
        const bits: u64 = switch (index) {
            0 => @bitCast(@as(f64, 1e-5)),
            1 => @bitCast(@as(f64, 1e16)),
            2 => @bitCast(std.math.floatMin(f64)),
            3 => @bitCast(std.math.floatMax(f64)),
            4 => @bitCast(std.math.floatTrueMin(f64)),
            else => prng.int(u64),
        };
        const real: f64 = @bitCast(bits);
        var stream = std.io.fixedBufferStream(&buffer);
        try real_write(stream.writer(), real);
        const written = stream.getWritten();
        assert(written.len < buffer.len);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, written, .{
            .parse_numbers = false,
        });
        var diagnostic: Diagnostic = .{};
        const value = try TestText.value_read(arena_state.allocator(), &diagnostic, parsed, "cell");
        try testing.expectEqual(bits, @as(u64, @bitCast(value.float)));
    }
}
