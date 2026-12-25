//! The admin socket: a local Unix socket, named after the server's
//! port, through which a person's tools give a running server a
//! command. Its commands:
//!
//! - `start_trace <bytes>`, `stop_trace`: the runtime trace
//!   (`tiger-web trace`), answered `started: <file>`, `stopped: <bytes>
//!   bytes`, and `stopped: limit reached` when the trace fills.
//! - `sidecars-restart`: every sidecar process the server started is
//!   replaced by one started now, from the command as it is on the disk
//!   (`tiger-web dev`, after a handler changed), answered `restarting:
//!   <n> processes`. Refused by a server that started none.
//! - `sidecars-status`: whether a page can be served now
//!   (`SidecarsStatus`), answered at once with the status's name.
//!   `tiger-web dev` asks until it is `ready`, and says it is running
//!   only then.
//!
//! Anything else is answered `error: ...`. A command is one line, sent
//! in one write; the answer is one line.
//!
//! Up to `clients_max` clients at once, each with its own answers, so
//! that a trace that stays attached does not hold `dev`'s reload until
//! it ends. The socket is the server's main loop's: polled between
//! ticks, never blocking. Moved here from main.zig when the second kind
//! of command came (`docs/plans/todo.md`, 16); ours, not TigerBeetle's,
//! which has no admin socket.

const std = @import("std");
const assert = std.debug.assert;
const posix = std.posix;
const stdx = @import("stdx");

const log = std.log.scoped(.admin);

/// The longest path `path_format` writes: the port's five digits.
pub const path_max = path_prefix.len + 5 + path_suffix.len;
const path_prefix = "/tmp/tiger_web_admin_";
const path_suffix = ".sock";

/// Room for any path a socket is at: the port's (`path_format`), or a
/// test's own.
pub const PathBuffer = [64]u8;

comptime {
    assert(path_max < @sizeOf(PathBuffer));
    // The kernel's limit on a socket's address, with its final zero.
    assert(@sizeOf(PathBuffer) <= @typeInfo(@FieldType(posix.sockaddr.un, "path")).array.len);
}

/// The socket of the server on `port`: one server listens on a port, so
/// one admin socket is the port's.
pub fn path_format(buffer: *PathBuffer, port: u16) [:0]const u8 {
    assert(port != 0);
    const formatted = std.fmt.bufPrintZ(buffer, path_prefix ++ "{d}" ++ path_suffix, .{port}) catch
        unreachable;
    assert(formatted.len <= path_max);
    return formatted;
}

/// The command `tiger-web dev` sends to have the sidecars replaced.
pub const sidecars_restart_line = "sidecars-restart\n";
/// What a server that takes it answers first.
pub const sidecars_restart_answer = "restarting: ";

/// The command `tiger-web dev` sends to learn whether a page can be
/// served; the answer is a `SidecarsStatus`, by name.
pub const sidecars_status_line = "sidecars-status\n";

pub const SidecarsStatus = enum {
    /// A process that answers requests has paired: a page can be served.
    ready,
    /// None has paired, and none has failed to start: one is starting.
    starting,
    /// None has paired, and the last one started ended before it did
    /// (its handlers do not load, its command does not run). Another is
    /// started after a wait (`supervisor.zig`).
    failed,
};

/// The most bytes of one command.
pub const command_size_max = 48;

pub const Command = union(enum) {
    /// The trace's most bytes.
    start_trace: u64,
    stop_trace,
    sidecars_restart,
    sidecars_status,
    unknown,
};

/// The command `bytes` say, a line received whole. Pure.
pub fn command_parse(bytes: []const u8) Command {
    assert(bytes.len <= command_size_max);
    const line = std.mem.trimRight(u8, bytes, "\n");
    const start_trace = "start_trace ";
    if (std.mem.startsWith(u8, line, start_trace)) {
        const size = std.fmt.parseInt(u64, line[start_trace.len..], 10) catch return .unknown;
        return .{ .start_trace = size };
    }
    if (std.mem.eql(u8, line, "stop_trace")) return .stop_trace;
    if (std.mem.eql(u8, bytes, sidecars_restart_line)) return .sidecars_restart;
    if (std.mem.eql(u8, bytes, sidecars_status_line)) return .sidecars_status;
    return .unknown;
}

/// How many clients the socket serves at once. A fifth waits in the
/// listen queue until one leaves.
pub const clients_max = 4;

/// A client, by its place and which of the clients that held the place
/// it is: an answer that comes later (the trace filled) reaches the
/// client that asked, and no other that took its place since.
pub const Client = struct {
    index: u8,
    generation: u32,
};

pub const Received = struct {
    command: Command,
    client: Client,
};

/// The server's side.
pub const Socket = struct {
    listen_fd: posix.fd_t,
    /// -1 for a free place.
    clients: [clients_max]posix.fd_t,
    /// Counted at each accept into the place.
    generations: [clients_max]u32,
    /// The place read first at the next poll: each client in turn.
    client_next: u8,
    path_buffer: PathBuffer,
    path_len: u8,

    /// The socket for `port`, listening. One that cannot be made is
    /// said and left closed: the server runs without it.
    pub fn init(port: u16) Socket {
        var path_buffer: PathBuffer = undefined;
        return init_path(path_format(&path_buffer, port));
    }

    /// The socket at `socket_path`: the port's (`init`), or a test's.
    fn init_path(socket_path: [:0]const u8) Socket {
        assert(socket_path.len > 0);
        assert(socket_path.len < @sizeOf(PathBuffer));
        var socket: Socket = .{
            .listen_fd = -1,
            .clients = .{-1} ** clients_max,
            .generations = .{0} ** clients_max,
            .client_next = 0,
            .path_buffer = undefined,
            .path_len = @intCast(socket_path.len),
        };
        stdx.copy_disjoint(.exact, u8, socket.path_buffer[0..socket_path.len], socket_path);
        socket.path_buffer[socket_path.len] = 0;
        // A socket left by a server that was killed.
        posix.unlink(socket_path) catch {};

        var address: posix.sockaddr.un = .{ .family = posix.AF.UNIX, .path = undefined };
        @memset(&address.path, 0);
        stdx.copy_disjoint(.exact, u8, address.path[0..socket_path.len], socket_path);

        const flags = posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC;
        const fd = posix.socket(posix.AF.UNIX, flags, 0) catch |err| {
            log.warn("admin socket failed: {}", .{err});
            return socket;
        };
        posix.bind(fd, @ptrCast(&address), @sizeOf(posix.sockaddr.un)) catch |err| {
            log.warn("admin socket bind failed: {}", .{err});
            posix.close(fd);
            return socket;
        };
        posix.listen(fd, clients_max) catch |err| {
            log.warn("admin socket listen failed: {}", .{err});
            posix.close(fd);
            return socket;
        };
        socket.listen_fd = fd;
        log.info("admin socket: {s}", .{socket_path});
        return socket;
    }

    pub fn deinit(socket: *Socket) void {
        for (&socket.clients) |*fd| {
            if (fd.* >= 0) posix.close(fd.*);
            fd.* = -1;
        }
        if (socket.listen_fd >= 0) {
            posix.close(socket.listen_fd);
            socket.listen_fd = -1;
            posix.unlink(socket.path()) catch {};
        }
    }

    pub fn path(socket: *const Socket) [:0]const u8 {
        assert(socket.path_len > 0);
        return socket.path_buffer[0..socket.path_len :0];
    }

    /// A command, if one is waiting: never blocks. Takes a new client
    /// first, when there is a free place, then reads the clients in
    /// turn, from the one after the last read.
    pub fn poll(socket: *Socket) ?Received {
        if (socket.listen_fd < 0) return null;
        socket.accept();
        for (0..clients_max) |offset| {
            const index: u8 = @intCast((socket.client_next + offset) % clients_max);
            if (socket.clients[index] < 0) continue;
            const command = socket.receive(index) orelse continue;
            socket.client_next = @intCast((index + 1) % clients_max);
            return .{
                .command = command,
                .client = .{ .index = index, .generation = socket.generations[index] },
            };
        }
        return null;
    }

    /// Answer `client`, if it is still connected.
    pub fn respond(socket: *Socket, client: Client, message: []const u8) void {
        assert(client.index < clients_max);
        assert(message.len > 0);
        assert(message[message.len - 1] == '\n');
        if (socket.clients[client.index] < 0) return;
        if (socket.generations[client.index] != client.generation) return;
        _ = posix.sendto(socket.clients[client.index], message, 0, null, 0) catch {};
    }

    fn accept(socket: *Socket) void {
        assert(socket.listen_fd >= 0);
        const index = std.mem.indexOfScalar(posix.fd_t, &socket.clients, -1) orelse return;
        const flags = posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC;
        const fd = posix.accept(socket.listen_fd, null, null, flags) catch return;
        assert(fd >= 0);
        socket.clients[index] = fd;
        socket.generations[index] +%= 1;
    }

    /// The command client `index` sent, if any: no data yet is null and
    /// keeps it; its end or an error closes it.
    fn receive(socket: *Socket, index: u8) ?Command {
        const fd = socket.clients[index];
        assert(fd >= 0);
        var buffer: [command_size_max]u8 = undefined;
        const count = posix.recv(fd, &buffer, 0) catch |err| switch (err) {
            error.WouldBlock => return null,
            else => {
                socket.client_close(index);
                return null;
            },
        };
        if (count == 0) {
            socket.client_close(index);
            return null;
        }
        return command_parse(buffer[0..count]);
    }

    fn client_close(socket: *Socket, index: u8) void {
        assert(socket.clients[index] >= 0);
        posix.close(socket.clients[index]);
        socket.clients[index] = -1;
    }
};

/// The client's side, for one command and its answer: connect to the
/// server on `port`, send `line`, and read the answer into `buffer`,
/// waiting at most `timeout_s`. The answer without its newline.
pub fn request(
    port: u16,
    line: []const u8,
    buffer: []u8,
    timeout_s: u32,
) error{ AdminUnreachable, AdminNoAnswer }![]const u8 {
    assert(line.len > 0);
    assert(line.len <= command_size_max);
    assert(line[line.len - 1] == '\n');
    assert(buffer.len > 0);
    assert(timeout_s > 0);

    var path_buffer: PathBuffer = undefined;
    return request_path(path_format(&path_buffer, port), line, buffer, timeout_s);
}

/// `request` to the socket at `socket_path`: the port's, or a test's.
fn request_path(
    socket_path: [:0]const u8,
    line: []const u8,
    buffer: []u8,
    timeout_s: u32,
) error{ AdminUnreachable, AdminNoAnswer }![]const u8 {
    assert(socket_path.len < @sizeOf(PathBuffer));
    var address: posix.sockaddr.un = .{ .family = posix.AF.UNIX, .path = undefined };
    @memset(&address.path, 0);
    stdx.copy_disjoint(.exact, u8, address.path[0..socket_path.len], socket_path);

    const fd = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0) catch
        return error.AdminUnreachable;
    defer posix.close(fd);

    posix.connect(fd, @ptrCast(&address), @sizeOf(posix.sockaddr.un)) catch
        return error.AdminUnreachable;

    const timeout = posix.timeval{ .sec = @intCast(timeout_s), .usec = 0 };
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch
        return error.AdminUnreachable;
    _ = posix.sendto(fd, line, 0, null, 0) catch return error.AdminUnreachable;

    const count = posix.recv(fd, buffer, 0) catch return error.AdminNoAnswer;
    if (count == 0) return error.AdminNoAnswer;
    return std.mem.trimRight(u8, buffer[0..count], "\n");
}

test "command_parse: each command, and what is none" {
    try std.testing.expectEqual(Command{ .start_trace = 52_428_800 }, command_parse(
        "start_trace 52428800\n",
    ));
    try std.testing.expectEqual(Command.stop_trace, command_parse("stop_trace\n"));
    try std.testing.expectEqual(Command.sidecars_restart, command_parse(sidecars_restart_line));
    try std.testing.expectEqual(Command.sidecars_status, command_parse(sidecars_status_line));
    try std.testing.expectEqual(Command.unknown, command_parse("sidecars-status"));
    // Only the whole line, with its end: a prefix or a longer word is
    // not the command.
    try std.testing.expectEqual(Command.unknown, command_parse("sidecars-restart"));
    try std.testing.expectEqual(Command.unknown, command_parse("sidecars-restarts\n"));
    try std.testing.expectEqual(Command.unknown, command_parse("start_trace ten\n"));
    try std.testing.expectEqual(Command.unknown, command_parse("start_trace\n"));
    try std.testing.expectEqual(Command.unknown, command_parse("\n"));
    try std.testing.expectEqual(Command.unknown, command_parse(""));
}

test "path_format: the port's socket, within the kernel's limit" {
    var buffer: PathBuffer = undefined;
    const expected = "/tmp/tiger_web_admin_3000.sock";
    try std.testing.expectEqualStrings(expected, path_format(&buffer, 3000));
    try std.testing.expectEqual(path_max, path_format(&buffer, 65535).len);
}

test "Socket: two clients at once, each answered; a request is answered" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    // A path of the test's own: a port's could be a running server's.
    const paths = @import("testing/paths.zig");
    var path_buffer: [paths.path_max]u8 = undefined;
    const socket_path = paths.temporary(&path_buffer, "admin_test", ".sock");
    var socket = Socket.init_path(socket_path);
    defer socket.deinit();

    try std.testing.expect(socket.listen_fd >= 0);

    // The first client stays connected, as `tiger-web trace` does.
    var address: posix.sockaddr.un = .{ .family = posix.AF.UNIX, .path = undefined };
    @memset(&address.path, 0);
    stdx.copy_disjoint(.exact, u8, address.path[0..socket_path.len], socket_path);
    const tracer = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    defer posix.close(tracer);

    try posix.connect(tracer, @ptrCast(&address), @sizeOf(posix.sockaddr.un));
    _ = try posix.sendto(tracer, "stop_trace\n", 0, null, 0);

    const first = for (0..1_000) |_| {
        if (socket.poll()) |received| break received;
        std.time.sleep(std.time.ns_per_ms);
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(Command.stop_trace, first.command);
    socket.respond(first.client, "error: tracing not active\n");
    var answer: [64]u8 = undefined;
    const answer_count = try posix.recv(tracer, &answer, 0);
    try std.testing.expectEqualStrings("error: tracing not active\n", answer[0..answer_count]);

    // A second client is served while the first is still there. Its
    // request waits for the answer, so the server's side runs in a
    // thread of its own here.
    const Serve = struct {
        fn serve(served: *Socket, first_index: u8) void {
            for (0..10_000) |_| {
                if (served.poll()) |received| {
                    assert(received.command == .sidecars_restart);
                    assert(received.client.index != first_index);
                    served.respond(received.client, sidecars_restart_answer ++ "3 processes\n");
                    return;
                }
                std.time.sleep(std.time.ns_per_ms);
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, Serve.serve, .{ &socket, first.client.index });
    var buffer: [64]u8 = undefined;
    const got = request_path(socket_path, sidecars_restart_line, &buffer, 5);
    thread.join();
    try std.testing.expectEqualStrings(sidecars_restart_answer ++ "3 processes", try got);

    // An answer for an older client of the first one's place reaches
    // no one; the first is still connected, and is answered.
    const stale: Client = .{
        .index = first.client.index,
        .generation = first.client.generation -% 1,
    };
    socket.respond(stale, "stale\n");
    try std.testing.expectError(error.WouldBlock, posix.recv(tracer, &answer, posix.MSG.DONTWAIT));
    socket.respond(first.client, "stopped: limit reached\n");
    const late_count = try posix.recv(tracer, &answer, 0);
    try std.testing.expectEqualStrings("stopped: limit reached\n", answer[0..late_count]);
}
