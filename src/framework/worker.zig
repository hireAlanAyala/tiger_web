//! `worker.<name>(id, body)` in a native handler: the Zig side of
//! `packages/ts/src/worker.ts`.
//!
//! A `[handle]` asks for a worker by calling it. The call runs
//! nothing: it records a dispatch in the scope of the handle that is
//! running, and the server commits what the scope holds with the
//! handle's writes, in the one log entry, exactly as it commits the
//! dispatches a sidecar's handle returned. What is recorded is the
//! bytes that entry holds (`pending_dispatch.parse_one_dispatch`), so
//! a dispatch from Zig and one from a sidecar are the same thing from
//! here on: the same room check, the same marker, the same recovery.
//!
//! The scope is found, not passed: the server runs one handle at a
//! time, to its end, on one thread (`scope_running`). That is what
//! lets the call be written as it is in TypeScript, and lets the
//! build read a handler's dispatches off its source in either
//! language.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const constants = @import("constants.zig");
const pd = @import("pending_dispatch.zig");

const id_size = pd.dispatch_args_id_size;

/// One dispatch: [u8 name_len][name][u16 BE args_len][args], and
/// args = [id: 16 bytes LE][body: JSON].
pub const entry_max: usize = 1 + @as(usize, constants.worker_name_max) + 2 +
    @as(usize, constants.worker_args_max);
pub const section_max: usize = @as(usize, constants.dispatches_per_handle_max) * entry_max;

/// The most a body may be, as JSON.
pub const body_max: usize = constants.worker_args_max - id_size;

comptime {
    assert(id_size == @sizeOf(u128));
    assert(constants.worker_args_max > id_size);
    assert(constants.dispatches_per_handle_max >= 1);
}

/// Why a handle's dispatches cannot be committed. The request fails
/// and none of its writes are kept, as when a sidecar's handle throws
/// at the same call.
pub const Refusal = enum {
    /// More than `dispatches_per_handle_max` calls.
    too_many,
    /// A body past `body_max` bytes of JSON.
    body_too_large,
};

/// The dispatches of one run of one handle.
pub const DispatchScope = struct {
    buf: *[section_max]u8,
    len: u32 = 0,
    count: u8 = 0,
    refused: ?Refusal = null,
    /// The worker the refused call named.
    refused_name: []const u8 = "",

    pub fn init(buf: *[section_max]u8) DispatchScope {
        return .{ .buf = buf };
    }

    /// The entries, in the order the calls were made.
    pub fn bytes(scope: *const DispatchScope) []const u8 {
        assert(scope.len <= section_max);
        return scope.buf[0..scope.len];
    }
};

/// The scope of the handle that is running; null between handles.
var scope_running: ?*DispatchScope = null;

/// Before a native `handle` is called. Pair: `run_end`.
pub fn run_begin(scope: *DispatchScope) void {
    assert(scope_running == null);
    assert(scope.count == 0);
    assert(scope.len == 0);
    assert(scope.refused == null);
    scope_running = scope;
}

/// After it has returned: what it dispatched is complete.
pub fn run_end(scope: *DispatchScope) void {
    assert(scope_running.? == scope);
    assert(scope.count <= constants.dispatches_per_handle_max);
    if (scope.refused != null) assert(scope.refused_name.len > 0);
    scope_running = null;
}

fn dispatch(comptime name: []const u8, id: u128, body: anytype) void {
    comptime assert(name.len >= 1);
    comptime assert(name.len <= constants.worker_name_max);
    comptime body_check(name, @TypeOf(body));

    // The build refuses a call that is not in the body of a [handle]
    // (annotation_body_checks.zig, `worker_uses_check`), so this is a
    // helper the scanner was not shown.
    const scope = scope_running orelse
        @panic("worker." ++ name ++ ": called while no [handle] is running");
    // The first refusal is the request's; what follows it is not kept.
    if (scope.refused != null) return;
    if (scope.count == constants.dispatches_per_handle_max) {
        scope.refused = .too_many;
        scope.refused_name = name;
        return;
    }
    assert(scope.len + entry_max <= section_max);

    const entry = scope.buf[scope.len..][0..entry_max];
    entry[0] = @intCast(name.len);
    stdx.copy_disjoint(.exact, u8, entry[1..][0..name.len], name);
    const args = entry[1 + name.len + 2 ..][0..constants.worker_args_max];
    std.mem.writeInt(u128, args[0..id_size], id, .little);

    var stream = std.io.fixedBufferStream(args[id_size..]);
    if (@typeInfo(@TypeOf(body)).@"struct".fields.len == 0) {
        // No body: what TypeScript sends for one left out.
        stream.writer().writeAll("{}") catch unreachable;
    } else {
        std.json.stringify(body, .{}, stream.writer()) catch |err| switch (err) {
            error.NoSpaceLeft => {
                scope.refused = .body_too_large;
                scope.refused_name = name;
                return;
            },
        };
    }
    const args_len: u16 = @intCast(id_size + stream.pos);
    assert(args_len <= constants.worker_args_max);
    std.mem.writeInt(u16, entry[1 + name.len ..][0..2], args_len, .big);

    scope.len += @intCast(1 + name.len + 2 + args_len);
    scope.count += 1;
}

/// A body is an object, as in TypeScript: a struct with named fields,
/// or `.{}` for none.
fn body_check(comptime name: []const u8, comptime Body: type) void {
    const info = @typeInfo(Body);
    if (info != .@"struct" or (info.@"struct".is_tuple and info.@"struct".fields.len > 0)) {
        @compileError("worker." ++ name ++ ": the body is a struct with named fields " ++
            "(.{ .amount = total }), or .{} for none; got " ++ @typeName(Body));
    }
}

fn DispatcherType(comptime name: []const u8) type {
    return struct {
        fn call(id: u128, body: anytype) void {
            dispatch(name, id, body);
        }
    };
}

/// The type of a project's `worker`: one callable per worker operation,
/// named as the operation is, so that a handle writes
/// `worker.charge_payment(order.id, .{ .amount = total })`. A name
/// that is no worker's does not compile.
pub fn WorkerType(comptime Operation: type) type {
    comptime {
        const Call = fn (u128, anytype) void;
        var fields: []const std.builtin.Type.StructField = &.{};
        for (@typeInfo(Operation).@"enum".fields) |field| {
            const operation: Operation = @enumFromInt(field.value);
            if (!operation.is_worker()) continue;
            const call: Call = DispatcherType(field.name).call;
            fields = fields ++ [_]std.builtin.Type.StructField{.{
                .name = field.name,
                .type = Call,
                .default_value_ptr = @ptrCast(&call),
                .is_comptime = true,
                .alignment = 0,
            }};
        }
        return @Type(.{ .@"struct" = .{
            .layout = .auto,
            .fields = fields,
            .decls = &.{},
            .is_tuple = false,
        } });
    }
}

// =========================================================================
// Tests
// =========================================================================

const TestOperation = enum(u16) {
    create_order = 1,
    charge_payment = 2,
    send_email = 3,

    pub fn is_worker(operation: TestOperation) bool {
        return operation != .create_order;
    }
};

const test_worker: WorkerType(TestOperation) = .{};

test "worker: only worker operations can be called" {
    try std.testing.expect(@hasField(@TypeOf(test_worker), "charge_payment"));
    try std.testing.expect(@hasField(@TypeOf(test_worker), "send_email"));
    try std.testing.expect(!@hasField(@TypeOf(test_worker), "create_order"));
}

test "worker: a handle's calls are the entries the log and the pending index read" {
    var buf: [section_max]u8 = undefined;
    var scope = DispatchScope.init(&buf);
    run_begin(&scope);
    test_worker.charge_payment(0x0102030405060708090a0b0c0d0e0f10, .{ .amount = 500 });
    test_worker.send_email(7, .{});
    run_end(&scope);

    try std.testing.expectEqual(@as(u8, 2), scope.count);
    try std.testing.expect(scope.refused == null);

    var pos: usize = 0;
    const first = pd.parse_one_dispatch(scope.bytes(), &pos).?;
    try std.testing.expectEqualStrings("charge_payment", first.name);
    try std.testing.expectEqual(
        @as(u128, 0x0102030405060708090a0b0c0d0e0f10),
        pd.args_entity_id(first.args),
    );
    try std.testing.expectEqualStrings("{\"amount\":500}", first.args[id_size..]);
    const second = pd.parse_one_dispatch(scope.bytes(), &pos).?;
    try std.testing.expectEqualStrings("send_email", second.name);
    try std.testing.expectEqual(@as(u128, 7), pd.args_entity_id(second.args));
    try std.testing.expectEqualStrings("{}", second.args[id_size..]);
    try std.testing.expectEqual(scope.bytes().len, pos);
}

test "worker: one call too many is refused, and names its worker" {
    var buf: [section_max]u8 = undefined;
    var scope = DispatchScope.init(&buf);
    run_begin(&scope);
    for (0..constants.dispatches_per_handle_max) |index| {
        test_worker.charge_payment(@as(u128, index) + 1, .{});
    }
    try std.testing.expect(scope.refused == null);
    const len_before = scope.len;
    test_worker.send_email(99, .{});
    test_worker.charge_payment(100, .{});
    run_end(&scope);

    try std.testing.expectEqual(Refusal.too_many, scope.refused.?);
    try std.testing.expectEqualStrings("send_email", scope.refused_name);
    try std.testing.expectEqual(constants.dispatches_per_handle_max, scope.count);
    try std.testing.expectEqual(len_before, scope.len);
}

test "worker: a body is refused past the limit, and taken at it" {
    var buf: [section_max]u8 = undefined;
    // {"text":"..."}: 11 bytes around the text.
    const text_max = body_max - 11;
    const text = [_]u8{'a'} ** (text_max + 1);
    {
        var scope = DispatchScope.init(&buf);
        run_begin(&scope);
        test_worker.send_email(1, .{ .text = @as([]const u8, text[0..text_max]) });
        run_end(&scope);
        try std.testing.expect(scope.refused == null);
        var pos: usize = 0;
        const parsed = pd.parse_one_dispatch(scope.bytes(), &pos).?;
        try std.testing.expectEqual(@as(usize, constants.worker_args_max), parsed.args.len);
    }
    {
        var scope = DispatchScope.init(&buf);
        run_begin(&scope);
        test_worker.send_email(1, .{ .text = @as([]const u8, &text) });
        run_end(&scope);
        try std.testing.expectEqual(Refusal.body_too_large, scope.refused.?);
        try std.testing.expectEqualStrings("send_email", scope.refused_name);
        try std.testing.expectEqual(@as(u8, 0), scope.count);
        try std.testing.expectEqual(@as(u32, 0), scope.len);
    }
}
