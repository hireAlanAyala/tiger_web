//! The request as the pipeline carries it, for any project.
//!
//! Moved here from the reference app's `message.zig`, where `Message`
//! was built from the app's operation list and sized by its largest
//! request. Here those are parameters. Which type a message's body
//! holds was a table kept beside the operation list; it is now read
//! from the project's native handlers, which already declare it: the
//! Context their render takes (`handler.ContextType`).

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const protocol = @import("protocol.zig");
const handler = @import("handler.zig");

/// What a handle answers about sessions, beside its status: nothing,
/// sign this browser in as a user, sign it out, revoke a user (every
/// cookie of that user issued up to now stops naming it, on every
/// browser), or revoke a user and sign this browser in as it. A user is
/// never zero. The server writes the cookie and the revocation after
/// the commit, from the request's identity with this applied
/// (`http_response.format_cookie_header`, `revocations.zig`);
/// docs/internal/decision-sessions.md.
pub const SessionChange = union(enum) {
    none,
    sign_in: u128,
    sign_out,
    revoke: u128,
    revoke_sign_in: u128,

    /// The user whose cookies this revokes, or null.
    pub fn revokes(session: SessionChange) ?u128 {
        return switch (session) {
            .none, .sign_in, .sign_out => null,
            .revoke, .revoke_sign_in => |user| user,
        };
    }

    /// The change sets this browser's cookie: it signs in or out. A
    /// plain revoke changes no browser's cookie by itself.
    pub fn changes_browser(session: SessionChange) bool {
        return switch (session) {
            .none, .revoke => false,
            .sign_in, .sign_out, .revoke_sign_in => true,
        };
    }

    /// The user this browser has after the change, when it changes it:
    /// the one signed in, or zero after a sign-out.
    pub fn user_after(session: SessionChange) u128 {
        assert(session.changes_browser());
        return switch (session) {
            .none, .revoke => unreachable,
            .sign_in, .revoke_sign_in => |user| user,
            .sign_out => 0,
        };
    }
};

/// Pipeline response — the framework envelope: the handler's decision.
/// No domain data — that flows through handler cache → render. Who is
/// asking is the slot's (`Identity`), not this.
pub fn PipelineResponseType(comptime Status: type) type {
    return struct {
        status: Status,
        session: SessionChange,
    };
}

/// Who is asking: resolved from the request's cookie once per request,
/// before anything runs (`StateMachine.resolve_identity`), and given to
/// every phase. `visitor` is never zero; `user` is zero when nobody is
/// signed in. `is_new_visitor`: the cookie was absent or did not
/// verify, and `visitor` was minted for this request, so the response
/// carries a cookie whatever the handler answers. `user_ended`: the
/// cookie named a user whose session is over (expired, revoked, or
/// stamped ahead of the server's clock): `user` is zero, and the
/// response carries a cookie that says so. `issued_ms`: the time a
/// cookie written for this request is stamped with: the server's clock
/// when the identity was resolved, and, after a commit that signs this
/// browser in, the sign-in's stamp (`Revocations.stamp`).
pub const Identity = struct {
    visitor: u128,
    user: u128,
    is_new_visitor: bool,
    user_ended: bool = false,
    issued_ms: i64 = 1,

    /// The response sets the cookie even with no session change.
    pub fn cookie_stale(identity: *const Identity) bool {
        return identity.is_new_visitor or identity.user_ended;
    }
};

/// Fixed-size message — extern struct with no padding for WAL serialization.
/// The operation field determines the body's type; access through body_as().
///
/// `body_max`: the largest body of any operation, in bytes. Any number:
/// the body's buffer is rounded up to a multiple of 16 (`body_size`).
/// `handlers`: the project's table of native handlers, by operation
/// (see `handler_dispatch.zig`).
///
/// Fields ordered largest-to-smallest alignment to avoid padding gaps.
/// The message is never stored: the write-ahead log has its own entry
/// header (`wal.zig`), so nothing here is a checksum or a log position.
pub fn MessageType(
    comptime Operation: type,
    comptime body_max: u32,
    comptime handlers: type,
) type {
    return extern struct {
        const Message = @This();

        id: u128,
        operation: Operation,
        reserved: [14]u8,
        body: [body_size]u8,

        /// The body's buffer: `body_max` rounded up to a multiple of 16.
        /// The message's alignment is 16 (its `u128` fields), so its size
        /// is a multiple of 16; a body that ended short of one would leave
        /// padding after it, which an extern struct copied whole must not
        /// have. A body is never longer than `body_max`; the bytes past it
        /// are zero for a message `init` built (it zeroes the message, and
        /// nothing writes there), and are not written by `set_bytes`.
        pub const body_size = std.mem.alignForward(usize, body_max, 16);

        /// Byte offset where the body begins.
        pub const body_offset = @offsetOf(Message, "body");

        /// What the body of each operation's message is: the body type
        /// of the Context its native render takes (`ContextType`), and
        /// nothing for an operation the sidecar handles (its body is the
        /// request's bytes, which no Zig code reads as a type). Read from
        /// render, not handle: this is asked while the project's binding
        /// builds this type, and handle's signature names the binding's
        /// `HandleResult`.
        pub fn BodyType(comptime operation: Operation) type {
            if (!@hasDecl(handlers, @tagName(operation))) return void;
            return handler.ContextType(@field(handlers, @tagName(operation))).BodyType;
        }

        comptime {
            assert(stdx.no_padding(Message));
            // An operation is two bytes wherever it is stored.
            assert(@sizeOf(Operation) == @sizeOf(protocol.OperationValue));
            assert(body_offset == 32);
            assert(@sizeOf(Message) == body_offset + body_size);
            assert(body_max > 0);
            assert(body_size >= body_max);
            assert(body_size - body_max < 16);
            // The body sits at 16-byte alignment so a handler's body type
            // can be read in place; its buffer's size keeps the struct
            // unpadded.
            assert(body_offset % 16 == 0);
            assert(body_size % 16 == 0);
        }

        /// Construct a message with a typed event value copied into the body.
        /// Zeroes all fields first, so the bytes no field covers are zero.
        pub fn init(operation: Operation, id: u128, event: anytype) Message {
            var msg = std.mem.zeroes(Message);
            msg.operation = operation;
            msg.id = id;
            const T = @TypeOf(event);
            if (T != void) {
                comptime assert(@sizeOf(T) <= body_max);
                stdx.copy_disjoint(.exact, u8, msg.body[0..@sizeOf(T)], std.mem.asBytes(&event));
            }
            return msg;
        }

        /// Write a message whose body is bytes (an operation a sidecar
        /// handles) in place: the id, the operation and `body.len` bytes
        /// of body. The bytes of `body` past that are not written, and are
        /// whatever the memory held: such a message is read up to its
        /// length only (`SidecarAnswer.Slot.body_len`). `init` is for a
        /// typed body, and zeroes.
        pub fn set_bytes(
            message: *Message,
            operation: Operation,
            id: u128,
            body: []const u8,
        ) void {
            assert(body.len <= body_max);
            message.id = id;
            message.operation = operation;
            message.reserved = @splat(0);
            stdx.copy_disjoint(.exact, u8, message.body[0..body.len], body);
        }

        /// Typed read access to the body region. Returns a pointer into the
        /// message's body — no copy. Runtime assert checks the operation's
        /// event tag matches T (pair assertion with init).
        pub fn body_as(self: *const Message, comptime T: type) *const T {
            comptime {
                assert(@sizeOf(T) > 0);
                assert(@sizeOf(T) <= body_max);
            }
            switch (self.operation) {
                inline else => |comptime_op| assert(comptime BodyType(comptime_op) == T),
            }
            return @ptrCast(@alignCast(&self.body));
        }
    };
}

test "MessageType: a project's own operations, body limit and body types" {
    // Not the reference app: two operations, one native handler with a
    // 32-byte body, one operation the sidecar handles. The body type is
    // read from the Context the function under `[render] .put` takes,
    // whatever it is called; its table entry holds only render, the one
    // phase read here.
    const Entry = extern struct { key: u128, value: u128 };
    const Operation = enum(u16) { root = 0, put = 1, get = 2 };
    const PutContext = handler.HandlerContextType(struct {}, Entry, Identity, enum { ok });
    const put_page = struct {
        pub fn page(ctx: PutContext) []const u8 {
            _ = ctx;
            return "";
        }
    }.page;
    const handlers = struct {
        pub const put = struct {
            pub const render = put_page;
        };
    };
    const Message = MessageType(Operation, 32, handlers);

    try std.testing.expectEqual(@as(usize, 32 + 32), @sizeOf(Message));
    try std.testing.expect(Message.BodyType(.put) == Entry);
    try std.testing.expect(Message.BodyType(.get) == void);
    try std.testing.expect(Message.BodyType(.root) == void);

    const entry = Entry{ .key = 7, .value = 9 };
    const message = Message.init(.put, 1, entry);
    try std.testing.expectEqual(Operation.put, message.operation);
    try std.testing.expectEqual(@as(u128, 9), message.body_as(Entry).value);
}
