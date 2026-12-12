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

/// Validate that a native handler module has the required interface.
///
/// Called at comptime by `HandlerDispatchType` for every module in a
/// project's handler table, so that a handler with a missing or
/// mistyped phase fails with a message that names the operation and
/// the phase, not with an error from inside the dispatch code.
/// Checks that the handler exports the right types AND full function
/// signatures (parameter types, return types, parameter count).
///
/// The body, identity and status types are the handler's own, read
/// from its `Context` (`HandlerContextType`).
/// Render returns []const u8 or a comptime tuple — validated by the framework.
pub fn ValidateHandlerType(
    comptime handler: type,
    comptime operation: anytype,
    comptime Message: type,
    comptime HandleResult: type,
) void {
    const op_name = @tagName(operation);

    // Handler must export a Prefetch type that is a struct.
    if (!@hasDecl(handler, "Prefetch")) {
        @compileError("handler for ." ++ op_name ++ " must export a Prefetch type");
    }
    const Prefetch = handler.Prefetch;
    if (@typeInfo(Prefetch) != .@"struct") {
        @compileError("handler for ." ++ op_name ++ ": Prefetch must be a struct");
    }

    // Handler must export its Context, built by HandlerContextType
    // over that Prefetch.
    if (!@hasDecl(handler, "Context")) {
        @compileError("handler for ." ++ op_name ++ " must export a Context type");
    }
    const Ctx = handler.Context;
    if (!@hasDecl(Ctx, "PrefetchType") or !@hasDecl(Ctx, "BodyType")) {
        @compileError("handler for ." ++ op_name ++
            ": Context must come from HandlerContextType");
    }
    if (Ctx.PrefetchType != Prefetch) {
        @compileError("handler for ." ++ op_name ++
            ": Context is not built over the handler's Prefetch");
    }

    // --- Validate route ---
    if (!@hasDecl(handler, "route")) {
        @compileError("handler for ." ++ op_name ++ " must export a route function");
    }
    {
        const info = @typeInfo(@TypeOf(handler.route)).@"fn";
        if (info.params.len != 2) {
            @compileError("handler for ." ++ op_name ++ ": route must accept (params, body)");
        }
        if (info.params[0].type != parse.RouteParams) {
            @compileError("handler for ." ++ op_name ++
                ": route first param must be RouteParams");
        }
        if (info.params[1].type != []const u8) {
            @compileError("handler for ." ++ op_name ++
                ": route second param must be []const u8");
        }
        const Return = info.return_type orelse
            @compileError("handler for ." ++ op_name ++ ": route must have a return type");
        if (Return != ?Message) {
            @compileError("handler for ." ++ op_name ++
                ": route must return ?" ++ @typeName(Message));
        }
    }

    // --- Validate prefetch ---
    if (!@hasDecl(handler, "prefetch")) {
        @compileError("handler for ." ++ op_name ++ " must export a prefetch function");
    }
    {
        const info = @typeInfo(@TypeOf(handler.prefetch)).@"fn";
        if (info.params.len != 2) {
            @compileError("handler for ." ++ op_name ++ ": prefetch must accept (storage, msg)");
        }
        // First param is the read-only storage (anytype).
        if (info.params[1].type != *const Message) {
            @compileError("handler for ." ++ op_name ++
                ": prefetch second param must be *const " ++ @typeName(Message));
        }
        const Return = info.return_type orelse
            @compileError("handler for ." ++ op_name ++ ": prefetch must have a return type");
        if (Return != ?Prefetch) {
            @compileError("handler for ." ++ op_name ++
                ": prefetch must return ?" ++ @typeName(Prefetch));
        }
    }

    // --- Validate handle (required) ---
    // Every handler must export handle(). The handler decides the status —
    // the framework can't guess. Even read-only handlers must declare
    // "this always succeeds" explicitly. No default ok, no silent guessing.
    if (!@hasDecl(handler, "handle")) {
        @compileError("handler for ." ++ op_name ++ " must export a handle function");
    }
    {
        const info = @typeInfo(@TypeOf(handler.handle)).@"fn";
        if (info.params.len < 2) {
            @compileError("handler for ." ++ op_name ++ ": handle must accept (ctx, db)");
        }
        // First param should be the Context type.
        if (info.params[0].type) |T| {
            if (T != Ctx) {
                @compileError("handler for ." ++ op_name ++
                    ": handle first param must be " ++ @typeName(Ctx));
            }
        }
        // Second param is WriteView (anytype — validated by usage, not by type check).
        const Return = info.return_type orelse
            @compileError("handler for ." ++ op_name ++ ": handle must have a return type");
        if (Return != HandleResult) {
            @compileError("handler for ." ++ op_name ++
                ": handle must return " ++ @typeName(HandleResult));
        }
    }

    // --- Validate render ---
    // render(ctx) or render(ctx, db) — returns []const u8 or a comptime tuple.
    // First param must be the Context type. Second param (if present) is the
    // read-only db handle (anytype). See decisions/handler-owns-response.md.
    if (!@hasDecl(handler, "render")) {
        @compileError("handler for ." ++ op_name ++ " must export a render function");
    }
    {
        const info = @typeInfo(@TypeOf(handler.render)).@"fn";
        if (info.params.len < 1) {
            @compileError("handler for ." ++ op_name ++ ": render must accept (ctx) or (ctx, db)");
        }
        // First param should be the Context type.
        if (info.params[0].type) |T| {
            if (T != Ctx) {
                @compileError("handler for ." ++ op_name ++
                    ": render first param must be " ++ @typeName(Ctx));
            }
        }
    }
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
};

// Each handler builds its Context over its own Prefetch type;
// ValidateHandlerType reads the body type from it.

const MockReadOnlyHandler = struct {
    pub const Prefetch = struct { product: ?u32 };
    pub const Context = HandlerContextType(Prefetch, void, MockIdentity, MockStatus);
    pub fn route(_: parse.RouteParams, _: []const u8) ?MockMessage {
        return null;
    }
    pub fn prefetch(_: anytype, _: *const MockMessage) ?Prefetch {
        return null;
    }
    pub fn handle(_: Context, _: anytype) MockHandleResult {
        return .{ .status = 1 };
    }
    pub fn render(ctx: Context) []const u8 {
        _ = ctx;
        return "<div>ok</div>";
    }
};

// Mutation handler — correct signatures for a typed body.

const MockMutationHandler = struct {
    pub const Prefetch = struct { existing: ?u32 };
    pub const Context = HandlerContextType(Prefetch, MockBody, MockIdentity, MockStatus);
    const Ctx = Context;
    pub fn route(_: parse.RouteParams, _: []const u8) ?MockMessage {
        return null;
    }
    pub fn prefetch(_: anytype, _: *const MockMessage) ?Prefetch {
        return null;
    }
    pub fn handle(_: Ctx, _: anytype) MockHandleResult {
        return .{ .status = 1 };
    }
    pub fn render(ctx: Ctx) []const u8 {
        _ = ctx;
        return "<div>ok</div>";
    }
};

test "ValidateHandlerType: read-only and mutation handlers pass" {
    comptime ValidateHandlerType(
        MockReadOnlyHandler,
        MockOp.get_thing,
        MockMessage,
        MockHandleResult,
    );
    comptime ValidateHandlerType(
        MockMutationHandler,
        MockOp.create_thing,
        MockMessage,
        MockHandleResult,
    );
}
