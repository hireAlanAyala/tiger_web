const std = @import("std");
const stdx = @import("stdx");
const parse = @import("parse.zig");
const handler_random = @import("handler_random.zig");

/// Handler interface types — comptime-generated per operation.
///
/// The framework's App() function calls these with app-specific types
/// to generate per-operation Context structs and validate handler signatures.
/// The framework never imports app types directly.
/// Framework-provided context — resolved once before prefetch, immutable
/// through the entire request lifecycle. Available in all handler phases
/// (prefetch, handle, render).
///
/// Three fields, deliberately small:
/// - identity: who is asking: the visitor and user of the request's cookie,
///   resolved once per request (`docs/internal/decision-sessions.md`)
/// - now: the operation's time, in seconds since the epoch: the server's
///   wall clock when the operation took its pipeline slot, the same in
///   every phase (`PipelineSlot.now_ms`, in milliseconds, which a
///   sidecar's handlers are given). Stable within an operation, not an
///   ordering between operations: the wall clock may step back.
/// - random: the operation's randomness, `random.id(name)`,
///   `random.int(name, n)` and `random.bytes(name, buffer)`: values
///   drawn by name from the operation's seed, the one its CALLs carry
///   to a sidecar, by the derivation every SDK implements
///   (`handler_random.zig`). The same call gives the same value in
///   handle and render.
///
/// Everything else the handler needs is either in the message body (user
/// input) or in the prefetch data (storage results). The framework context
/// is "things about the request environment that aren't the request itself."
///
/// Response wrapping (full-page HTML vs SSE-framed datastar fragment) is
/// chosen by the framework at encode time from the connection's request
/// headers — handlers do not see or branch on the wrapping mode.
pub fn FrameworkCtxType(comptime Identity: type) type {
    return struct {
        identity: Identity,
        now: i64,
        random: handler_random.HandlerRandom,
    };
}

/// Generate a per-operation context type.
///
/// Handlers receive this in handle and render. The framework assembles it
/// from prefetched data, the typed request body, status, and framework
/// context (identity, timestamp, request metadata).
///
/// Render may also receive a read-only db handle as a second parameter
/// for post-mutation queries. See decisions/render-db-access.md.
///
/// Usage (in handler):
///   pub const Context = HandlerContextType(Prefetch, Body, Identity, Status);
///   pub fn handle(ctx: Context, writes: *WriteQueue) HandleResult { ... }
///   pub fn render(ctx: Context) []const u8 { ... }
///   pub fn render(ctx: Context, db: anytype) []const u8 { ... }  // with db
pub fn HandlerContextType(
    comptime Prefetch: type,
    comptime Body: type,
    comptime Identity: type,
    comptime Status: type,
) type {
    if (@typeInfo(Prefetch) != .@"struct") {
        @compileError("Prefetch must be a struct, got " ++ @typeName(Prefetch));
    }
    if (@typeInfo(Identity) != .@"struct") {
        @compileError("Identity must be a struct, got " ++ @typeName(Identity));
    }
    if (@typeInfo(Status) != .@"enum") {
        @compileError("Status must be an enum, got " ++ @typeName(Status));
    }
    const FwCtx = FrameworkCtxType(Identity);
    return struct {
        prefetched: Prefetch,
        body: if (Body == void) void else *const Body,
        fw: FwCtx,
        render_buf: []u8,
        /// Handler status — set by the framework after handle() returns.
        /// Available in render(). Default .ok for handle phase (unused).
        status: Status = .ok,

        pub const PrefetchType = Prefetch;
        pub const BodyType = Body;
        pub const IdentityType = Identity;
        pub const StatusType = Status;
        pub const FwCtxType = FwCtx;

        /// Access body — asserts non-void at comptime.
        pub fn body_val(
            self: @This(),
        ) if (Body == void) @compileError("this operation has no body") else *const Body {
            return self.body;
        }
    };
}

/// What the scanner writes for an operation whose `[handle]` has no
/// function under it (`pub const handle = null;`): a request that
/// changes nothing, whose status is `ok`. Read it only through this:
/// `H.handle` is `null`, not a function, so `H.handle == null` and
/// `@typeInfo(@TypeOf(H.handle))` mean nothing for a bound one.
pub fn handle_skipped(comptime H: type) bool {
    return @TypeOf(H.handle) == @TypeOf(null);
}

/// What the function under `[prefetch]` returns when it finds what the
/// operation needs: the child of its optional return type. The
/// operation's slot in the prefetch cache holds it.
pub fn PrefetchType(comptime H: type) type {
    const operation = operation_name(H);
    const refusal = "the function under [prefetch] ." ++ operation ++
        " must return an optional struct";
    const info = phase_function(H, "prefetch");
    const Return = info.return_type orelse @compileError(refusal);
    if (@typeInfo(Return) != .optional) @compileError(refusal);
    const Prefetch = @typeInfo(Return).optional.child;
    if (@typeInfo(Prefetch) != .@"struct") @compileError(refusal);
    return Prefetch;
}

/// The operation's Context (`HandlerContextType`): the first parameter
/// of the function under `[render]`. Read from render, never from
/// handle: handle returns the project's `HandleResult`, which reaches
/// the binding (`src/app.zig`), and `MessageType` asks for the body type
/// while the binding is still building `Message`; render's signature
/// names only the Context and the page. A render whose first parameter
/// is `anytype` names no Context, so it is refused here, by name.
pub fn ContextType(comptime H: type) type {
    const operation = operation_name(H);
    const refusal = "the first parameter of the function under [render] ." ++
        operation ++ " must be a HandlerContextType";
    const info = phase_function(H, "render");
    if (info.params.len == 0) @compileError(refusal);
    const Context = info.params[0].type orelse
        @compileError(refusal ++ ", not `anytype`: the framework builds its Context");
    if (@typeInfo(Context) != .@"struct") @compileError(refusal);
    if (!@hasDecl(Context, "PrefetchType")) @compileError(refusal);
    if (!@hasDecl(Context, "BodyType")) @compileError(refusal);
    if (!@hasDecl(Context, "StatusType")) @compileError(refusal);
    return Context;
}

/// Validate one operation's entry in a project's `handlers` table: the
/// four phases as the scanner writes them, each the function under its
/// annotation (or `null` for a skipped `[handle]`), with the signatures
/// the dispatch calls them with.
///
/// Called at comptime by `HandlerDispatchType` for every entry, so that
/// a function with a mistyped signature fails with a message that names
/// the operation and the phase, not with an error from inside the
/// dispatch code. The function names are the developer's: every message
/// says "the function under [phase] .operation".
///
/// The body, identity and status types are the operation's own, read
/// from its Context (`ContextType`). Render returns []const u8 or a
/// comptime tuple, which the framework checks where it encodes it.
pub fn ValidateHandlerType(
    comptime H: type,
    comptime operation: anytype,
    comptime Message: type,
    comptime HandleResult: type,
) void {
    const name = @tagName(operation);
    table_check(H, name);
    route_check(H, name, Message);
    prefetch_check(H, name, Message);
    const Prefetch = PrefetchType(H);
    const Context = ContextType(H);
    if (Context.PrefetchType != Prefetch) {
        @compileError("[render] ." ++ name ++ " takes a Context that is not built over " ++
            "what [prefetch] ." ++ name ++ " returns");
    }
    render_check(H, name);
    if (comptime handle_skipped(H)) {
        // A skipped handle's status is `ok` (`HandleResult{}`), which
        // the render is given as its Context's status.
        if (!@hasField(Context.StatusType, "ok")) {
            @compileError("[handle] ." ++ name ++ " is skipped, so its status is `ok`: " ++
                "the Status of the Context [render] ." ++ name ++ " takes has no `ok`");
        }
    } else {
        handle_check(H, name, Context, HandleResult);
    }
}

/// The entry is a struct of the four phases and nothing else. Only
/// public declarations are counted (`@typeInfo`), as the scanner writes
/// only those.
fn table_check(comptime H: type, comptime name: []const u8) void {
    const refusal = "handlers." ++ name ++ " is not a table of the four phases " ++
        "as the scanner writes it";
    if (@typeInfo(H) != .@"struct") @compileError(refusal);
    if (@typeInfo(H).@"struct".fields.len != 0) @compileError(refusal);
    if (@typeInfo(H).@"struct".decls.len != 4) @compileError(refusal);
    inline for (.{ "route", "prefetch", "handle", "render" }) |phase| {
        if (!@hasDecl(H, phase)) @compileError(refusal);
    }
}

fn route_check(comptime H: type, comptime name: []const u8, comptime Message: type) void {
    const under = "the function under [route] ." ++ name;
    const info = phase_function(H, "route");
    if (info.params.len != 2) {
        @compileError(under ++ " must take (params, body)");
    }
    if (info.params[0].type != parse.RouteParams) {
        @compileError(under ++ ": its first parameter must be RouteParams");
    }
    if (info.params[1].type != []const u8) {
        @compileError(under ++ ": its second parameter must be []const u8");
    }
    const Return = info.return_type orelse
        @compileError(under ++ " must name its return type");
    if (Return != ?Message) {
        @compileError(under ++ " must return ?" ++ @typeName(Message));
    }
}

/// Its return type is checked where it is read (`PrefetchType`).
fn prefetch_check(comptime H: type, comptime name: []const u8, comptime Message: type) void {
    const under = "the function under [prefetch] ." ++ name;
    const info = phase_function(H, "prefetch");
    if (info.params.len != 2) {
        @compileError(under ++ " must take (storage, msg)");
    }
    // The first parameter is the read-only storage (anytype).
    if (info.params[1].type != *const Message) {
        @compileError(under ++ ": its second parameter must be *const " ++
            @typeName(Message));
    }
}

/// Every handle decides its status: the framework does not guess one.
/// The one exception is written as such: a skipped `[handle]`.
fn handle_check(
    comptime H: type,
    comptime name: []const u8,
    comptime Context: type,
    comptime HandleResult: type,
) void {
    const under = "the function under [handle] ." ++ name;
    const info = phase_function(H, "handle");
    if (info.params.len != 2) {
        @compileError(under ++ " must take (ctx, db)");
    }
    // The second parameter is the write view (anytype).
    const First = info.params[0].type orelse
        @compileError(under ++ ": its first parameter must be the operation's Context, " ++
            "not `anytype`");
    if (First != Context) {
        @compileError("[handle] ." ++ name ++ " and [render] ." ++ name ++
            " take different Contexts");
    }
    const Return = info.return_type orelse
        @compileError(under ++ " must name its return type");
    if (Return != HandleResult) {
        @compileError(under ++ " must return " ++ @typeName(HandleResult));
    }
}

/// render(ctx) or render(ctx, db): the second is the read-only storage
/// (anytype; decisions/handler-owns-response.md). Its first parameter
/// is checked where it is read (`ContextType`).
fn render_check(comptime H: type, comptime name: []const u8) void {
    const info = phase_function(H, "render");
    if (info.params.len > 2) {
        @compileError("the function under [render] ." ++ name ++
            " must take (ctx) or (ctx, db)");
    }
}

/// The function a table binds to one phase. `phase` is both the
/// declaration's name in the table and the annotation's word.
fn phase_function(comptime H: type, comptime phase: []const u8) std.builtin.Type.Fn {
    const operation = operation_name(H);
    if (@typeInfo(H) != .@"struct") {
        @compileError("handlers." ++ operation ++ " is not a table of the four phases " ++
            "as the scanner writes it");
    }
    if (!@hasDecl(H, phase)) {
        @compileError("handlers." ++ operation ++ " has no " ++ phase ++
            ": it is not a table of the four phases as the scanner writes it");
    }
    const info = @typeInfo(@TypeOf(@field(H, phase)));
    if (info != .@"fn") {
        @compileError("handlers." ++ operation ++ "." ++ phase ++
            " is not a function: the table binds the function under [" ++ phase ++
            "] ." ++ operation);
    }
    return info.@"fn";
}

/// The operation an entry is for, for the messages of the functions
/// that are given the entry alone: the scanner writes each entry as
/// `pub const <operation> = struct { ... }`, and Zig names a struct by
/// the declaration whose value it is, so the name ends in the
/// operation's.
fn operation_name(comptime H: type) []const u8 {
    const name = @typeName(H);
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name;
    return name[dot + 1 ..];
}

// =====================================================================
// Tests
// =====================================================================

const MockStatus = enum { ok, not_found };

test "HandlerContextType void body" {
    const Identity = struct { user_id: u128 };
    const Prefetch = struct { product: ?u32 };
    const Ctx = HandlerContextType(Prefetch, void, Identity, MockStatus);

    var render_buf: [1024]u8 = undefined;
    const ctx = Ctx{
        .prefetched = .{ .product = 42 },
        .body = {},
        .fw = .{ .identity = .{ .user_id = 1 }, .now = 0, .random = .{ .seed = @splat(0x5e) } },
        .render_buf = &render_buf,
    };

    try std.testing.expectEqual(@as(?u32, 42), ctx.prefetched.product);
    try std.testing.expectEqual(@as(u128, 1), ctx.fw.identity.user_id);
    try std.testing.expectEqual(MockStatus.ok, ctx.status);
}

test "HandlerContextType typed body" {
    const Identity = struct { user_id: u128 };
    const Prefetch = struct { existing: ?u32 };
    const Body = struct { name: [8]u8, name_len: u8 };
    const Ctx = HandlerContextType(Prefetch, Body, Identity, MockStatus);

    var body = Body{ .name = .{0} ** 8, .name_len = 4 };
    stdx.copy_disjoint(.exact, u8, body.name[0..4], "test");

    var render_buf: [1024]u8 = undefined;
    const ctx = Ctx{
        .prefetched = .{ .existing = null },
        .body = &body,
        .fw = .{ .identity = .{ .user_id = 2 }, .now = 0, .random = .{ .seed = @splat(0x5e) } },
        .render_buf = &render_buf,
    };

    try std.testing.expectEqual(@as(?u32, null), ctx.prefetched.existing);
    try std.testing.expectEqual(@as(u8, 4), ctx.body_val().name_len);
}

test "HandlerContextType status field" {
    const Identity = struct { user_id: u128 };
    const Prefetch = struct { product: ?u32 };
    const Ctx = HandlerContextType(Prefetch, void, Identity, MockStatus);

    var render_buf: [1024]u8 = undefined;
    const ctx = Ctx{
        .prefetched = .{ .product = null },
        .body = {},
        .fw = .{ .identity = .{ .user_id = 1 }, .now = 0, .random = .{ .seed = @splat(0x5e) } },
        .render_buf = &render_buf,
        .status = .not_found,
    };

    try std.testing.expectEqual(MockStatus.not_found, ctx.status);
}

test "HandlerContextType exposes type aliases" {
    const Identity = struct { user_id: u128 };
    const Prefetch = struct { product: ?u32 };
    const Ctx = HandlerContextType(Prefetch, void, Identity, MockStatus);

    try std.testing.expect(Ctx.PrefetchType == Prefetch);
    try std.testing.expect(Ctx.BodyType == void);
    try std.testing.expect(Ctx.IdentityType == Identity);
    try std.testing.expect(Ctx.StatusType == MockStatus);
}

// --- Mock types for testing ---

const MockIdentity = struct { user_id: u128 };
const MockMessage = struct { operation: MockOp };
const MockHandleResult = struct {
    status: u8,
};
const MockBody = struct { name: u8 };

const MockOp = enum(u16) {
    root = 0,
    get_thing = 1,
    create_thing = 2,
    ping = 3,
};

// Handler files as a developer writes them: each function is the one
// under an annotation (`// [route] .get_thing` above `accept`, and so
// on), named as the developer likes. `mock_handlers` is the table the
// scanner writes over them, one entry per operation.

const mock_read_only = struct {
    pub const Prefetch = struct { product: ?u32 };
    pub const Context = HandlerContextType(Prefetch, void, MockIdentity, MockStatus);
    pub fn accept(_: parse.RouteParams, _: []const u8) ?MockMessage {
        return null;
    }
    pub fn load(_: anytype, _: *const MockMessage) ?Prefetch {
        return null;
    }
    pub fn commit(_: Context, _: anytype) MockHandleResult {
        return .{ .status = 1 };
    }
    pub fn page(ctx: Context) []const u8 {
        _ = ctx;
        return "<div>ok</div>";
    }
};

const mock_mutation = struct {
    pub const Prefetch = struct { existing: ?u32 };
    pub const Context = HandlerContextType(Prefetch, MockBody, MockIdentity, MockStatus);
    pub fn create_accept(_: parse.RouteParams, _: []const u8) ?MockMessage {
        return null;
    }
    pub fn create_load(_: anytype, _: *const MockMessage) ?Prefetch {
        return null;
    }
    pub fn create_commit(_: Context, _: anytype) MockHandleResult {
        return .{ .status = 1 };
    }
    pub fn create_page(ctx: Context, db: anytype) []const u8 {
        _ = ctx;
        _ = db;
        return "<div>ok</div>";
    }
};

/// An operation whose `[handle]` has no function under it.
const mock_ping = struct {
    pub const Prefetch = struct {};
    pub const Context = HandlerContextType(Prefetch, void, MockIdentity, MockStatus);
    pub fn ping_accept(_: parse.RouteParams, _: []const u8) ?MockMessage {
        return null;
    }
    pub fn ping_load(_: anytype, _: *const MockMessage) ?Prefetch {
        return .{};
    }
    pub fn ping_page(ctx: Context) []const u8 {
        _ = ctx;
        return "<div>pong</div>";
    }
};

const mock_handlers = struct {
    pub const get_thing = struct {
        pub const route = mock_read_only.accept;
        pub const prefetch = mock_read_only.load;
        pub const handle = mock_read_only.commit;
        pub const render = mock_read_only.page;
    };
    pub const create_thing = struct {
        pub const route = mock_mutation.create_accept;
        pub const prefetch = mock_mutation.create_load;
        pub const handle = mock_mutation.create_commit;
        pub const render = mock_mutation.create_page;
    };
    pub const ping = struct {
        pub const route = mock_ping.ping_accept;
        pub const prefetch = mock_ping.ping_load;
        pub const handle = null;
        pub const render = mock_ping.ping_page;
    };
};

test "ValidateHandlerType: tables as the scanner writes them pass" {
    comptime ValidateHandlerType(
        mock_handlers.get_thing,
        MockOp.get_thing,
        MockMessage,
        MockHandleResult,
    );
    comptime ValidateHandlerType(
        mock_handlers.create_thing,
        MockOp.create_thing,
        MockMessage,
        MockHandleResult,
    );
    comptime ValidateHandlerType(
        mock_handlers.ping,
        MockOp.ping,
        MockMessage,
        MockHandleResult,
    );
}

test "handle_skipped, PrefetchType and ContextType: read from the bound functions" {
    try std.testing.expect(!handle_skipped(mock_handlers.get_thing));
    try std.testing.expect(!handle_skipped(mock_handlers.create_thing));
    try std.testing.expect(handle_skipped(mock_handlers.ping));

    try std.testing.expect(PrefetchType(mock_handlers.get_thing) == mock_read_only.Prefetch);
    try std.testing.expect(PrefetchType(mock_handlers.create_thing) == mock_mutation.Prefetch);
    try std.testing.expect(PrefetchType(mock_handlers.ping) == mock_ping.Prefetch);

    try std.testing.expect(ContextType(mock_handlers.get_thing) == mock_read_only.Context);
    try std.testing.expect(ContextType(mock_handlers.create_thing) == mock_mutation.Context);
    try std.testing.expect(ContextType(mock_handlers.ping) == mock_ping.Context);
    try std.testing.expect(ContextType(mock_handlers.create_thing).BodyType == MockBody);
    try std.testing.expect(ContextType(mock_handlers.ping).BodyType == void);
}

test "operation_name: the entry's declaration name" {
    try std.testing.expectEqualStrings("get_thing", operation_name(mock_handlers.get_thing));
    try std.testing.expectEqualStrings("ping", operation_name(mock_handlers.ping));
}
