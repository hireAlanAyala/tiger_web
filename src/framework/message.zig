//! The request as the pipeline carries it, for any project.
//!
//! Moved here from the reference app's `message.zig`, where `Message`
//! was built from the app's operation list and sized by its largest
//! request. Here those are parameters. Which type a message's body
//! holds was a table kept beside the operation list; it is now read
//! from the project's native handlers, which already declare it.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const protocol = @import("protocol.zig");

/// Session action — set by handle (verify_login_code, logout).
pub const SessionAction = enum { none, set_authenticated, clear };

pub const SessionKind = enum(u8) {
    anonymous = 0,
    authenticated = 1,
};

/// Pipeline response — the framework envelope. Handler decision + auth.
/// No domain data — that flows through handler cache → render.
pub fn PipelineResponseType(comptime Status: type) type {
    return struct {
        status: Status,
        session_action: SessionAction,
        user_id: u128,
        is_authenticated: bool,
        is_new_visitor: bool,
    };
}

/// Prefetch identity — auth context resolved during the prefetch phase.
pub const PrefetchIdentity = extern struct {
    user_id: u128,
    kind: SessionKind,
    is_authenticated: u8,
    is_new: u8,
    reserved: [13]u8,

    comptime {
        assert(stdx.no_padding(PrefetchIdentity));
        assert(@sizeOf(PrefetchIdentity) == 32);
    }
};

/// Fixed-size message — extern struct with no padding for WAL serialization.
/// The operation field determines the body's type; access through body_as().
///
/// `body_max`: the largest body of any operation, in bytes. Any number:
/// the body's buffer is rounded up to a multiple of 16 (`body_size`).
/// `handler_imports`: the project's table of native handler modules
/// (see `handler_dispatch.zig`).
///
/// Fields ordered largest-to-smallest alignment to avoid padding gaps.
/// The message is never stored: the write-ahead log has its own entry
/// header (`wal.zig`), so nothing here is a checksum or a log position.
pub fn MessageType(
    comptime Operation: type,
    comptime body_max: u32,
    comptime handler_imports: type,
) type {
    return extern struct {
        const Message = @This();

        id: u128,
        user_id: u128,
        operation: Operation,
        credential: [credential_max]u8,
        credential_len: u8,
        reserved: [12]u8,
        body: [body_size]u8,

        /// The body's buffer: `body_max` rounded up to a multiple of 16.
        /// The message's alignment is 16 (its `u128` fields), so its size
        /// is a multiple of 16; a body that ended short of one would leave
        /// padding after it, which an extern struct copied whole must not
        /// have. A body is never longer than `body_max`; the bytes past it
        /// are zero (`init` zeroes the message, and nothing writes there).
        pub const body_size = std.mem.alignForward(usize, body_max, 16);

        pub const credential_max = 97; // auth.cookie_value_max

        /// Byte offset where the body begins.
        pub const body_offset = @offsetOf(Message, "body");

        /// What the body of each operation's message is: the body type
        /// its native handler declares (`Context.BodyType`), and nothing
        /// for an operation the sidecar handles (its body is the request's
        /// bytes, which no Zig code reads as a type).
        pub fn BodyType(comptime operation: Operation) type {
            if (!@hasDecl(handler_imports, @tagName(operation))) return void;
            return @field(handler_imports, @tagName(operation)).Context.BodyType;
        }

        comptime {
            assert(stdx.no_padding(Message));
            // An operation is two bytes wherever it is stored.
            assert(@sizeOf(Operation) == @sizeOf(protocol.OperationValue));
            assert(body_offset == 144);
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

        /// Copy raw credential bytes (e.g. cookie value) onto the message.
        pub fn set_credential(self: *Message, cookie_val: ?[]const u8) void {
            if (cookie_val) |cv| {
                assert(cv.len <= credential_max);
                stdx.copy_disjoint(.exact, u8, self.credential[0..cv.len], cv);
                self.credential_len = @intCast(cv.len);
            } else {
                self.credential_len = 0;
            }
        }

        /// Returns the credential slice, or null if no credential is set.
        pub fn credential_slice(self: *const Message) ?[]const u8 {
            if (self.credential_len == 0) return null;
            assert(self.credential_len <= credential_max);
            return self.credential[0..self.credential_len];
        }

        /// Construct a message with a typed event value copied into the body.
        /// Zeroes all fields first, so the bytes no field covers are zero.
        pub fn init(operation: Operation, id: u128, user_id: u128, event: anytype) Message {
            var msg = std.mem.zeroes(Message);
            msg.operation = operation;
            msg.id = id;
            msg.user_id = user_id;
            const T = @TypeOf(event);
            if (T != void) {
                comptime assert(@sizeOf(T) <= body_max);
                stdx.copy_disjoint(.exact, u8, msg.body[0..@sizeOf(T)], std.mem.asBytes(&event));
            }
            return msg;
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
    // 32-byte body, one operation the sidecar handles.
    const Entry = extern struct { key: u128, value: u128 };
    const Operation = enum(u16) { root = 0, put = 1, get = 2 };
    const handler_imports = struct {
        pub const put = struct {
            pub const Context = struct {
                pub const BodyType = Entry;
            };
        };
    };
    const Message = MessageType(Operation, 32, handler_imports);

    try std.testing.expectEqual(@as(usize, 144 + 32), @sizeOf(Message));
    try std.testing.expect(Message.BodyType(.put) == Entry);
    try std.testing.expect(Message.BodyType(.get) == void);
    try std.testing.expect(Message.BodyType(.root) == void);

    const entry = Entry{ .key = 7, .value = 9 };
    const message = Message.init(.put, 1, 2, entry);
    try std.testing.expectEqual(Operation.put, message.operation);
    try std.testing.expectEqual(@as(u128, 9), message.body_as(Entry).value);
}
