const std = @import("std");
const stdx = @import("stdx");
const builtin = @import("builtin");
const posix = std.posix;
const assert = std.debug.assert;
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.io));

const InnerIO = switch (builtin.target.os.tag) {
    .linux => @import("io/linux.zig").IO,
    .macos, .ios, .tvos, .watchos => @import("io/darwin.zig").IO,
    else => @compileError("IO not supported on this platform"),
};

/// IO layer — wraps TigerBeetle's io_uring implementation with the
/// callback signature used by connection.zig and message_bus.zig.
///
/// TB's IO uses typed callbacks: `fn(Context, *Completion, RecvError!usize)`.
/// Our consumers use raw callbacks: `fn(*anyopaque, i32)`.
/// This wrapper bridges the two: each operation stores the raw callback,
/// submits to TB's ring, and the bridge callback unwraps the typed result
/// to i32 before calling our callback.
///
/// This is the production IO seam — in simulation, the entire struct is
/// replaced by SimIO with the same interface.
pub const IO = struct {
    pub const fd_t = posix.fd_t;

    pub const Completion = struct {
        /// Raw callback — fires with (context, i32 result).
        context: *anyopaque = undefined,
        callback: CallbackFn = undefined,

        /// Embedded TB completion — used by the io_uring ring.
        inner: InnerIO.Completion = undefined,

        /// Intrusive linked list for deferred callback queue.
        next: ?*Completion = null,

        /// Operation state — for assertion compatibility with
        /// connection.zig. **Principled addition to TB's shape:**
        /// TB's `src/io/linux.zig:Completion` tracks operation kind
        /// internally via a tagged union; our wrapper's raw-i32
        /// callback shape lost that invariant, so we replay it here
        /// as a minimal enum used only by `assert(.operation == .none)`
        /// preconditions. Variant names match the public verbs.
        operation: Op = .none,
        const Op = enum { none, recv, send, connect };
    };

    pub const CallbackFn = *const fn (*anyopaque, i32) void;

    inner: InnerIO,

    pub fn init() !IO {
        return .{
            // 256 entries — enough for connections_max recv/send + timeouts.
            .inner = try InnerIO.init(256, 0),
        };
    }

    pub fn deinit(self: *IO) void {
        self.inner.deinit();
    }

    /// Create a non-blocking TCP listening socket bound to the given
    /// address. **Principled addition to TB's IO surface:** TB's
    /// `io/linux.zig` exposes `open_socket_tcp` + `listen` as separate
    /// verbs (their server.zig composes them); our wrapper fuses the
    /// pair into one synchronous helper because we only need the
    /// composed shape (socket → bind → listen). Callers that ever
    /// need them decomposed can use `posix.socket` + `posix.bind`
    /// + `posix.listen` directly.
    pub fn open_listener(_: *IO, address: std.net.Address) !fd_t {
        const fd = try posix.socket(
            address.any.family,
            posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
            0,
        );
        errdefer posix.close(fd);

        posix.setsockopt(
            fd,
            posix.SOL.SOCKET,
            posix.SO.REUSEADDR,
            &std.mem.toBytes(@as(c_int, 1)),
        ) catch {};
        posix.setsockopt(
            fd,
            posix.IPPROTO.TCP,
            posix.TCP.NODELAY,
            &std.mem.toBytes(@as(c_int, 1)),
        ) catch {};

        try posix.bind(fd, &address.any, address.getOsSockLen());
        try posix.listen(fd, 128);

        log.info("listener bound fd={d}", .{fd});
        return fd;
    }

    /// Create a unix socket listener. **Principled addition to TB's
    /// IO surface:** TB has no unix-socket listener analog because
    /// their VSR cluster is TCP-only; our sidecar uses a unix socket
    /// (`framework/message_bus.zig`) so this verb exists here to
    /// keep the server-setup shape symmetric with `open_listener`.
    ///
    /// `backlog`: how many connections the kernel holds for it until
    /// they are accepted (it holds one more than asked). One past them,
    /// a client's non-blocking connect fails at once (EAGAIN), so the
    /// caller asks for as many as may connect before it next accepts.
    pub fn open_unix_listener(_: *IO, path: []const u8, backlog: u31) !fd_t {
        assert(path.len > 0);
        assert(path.len < 108);
        assert(backlog > 0);

        var unlink_path: [108]u8 = undefined;
        stdx.copy_disjoint(.exact, u8, unlink_path[0..path.len], path);
        unlink_path[path.len] = 0;
        posix.unlinkZ(@ptrCast(unlink_path[0 .. path.len + 1])) catch {};

        const fd = try posix.socket(
            posix.AF.UNIX,
            posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
            0,
        );
        errdefer posix.close(fd);

        var addr: posix.sockaddr.un = .{ .path = undefined };
        stdx.copy_disjoint(.exact, u8, addr.path[0..path.len], path);
        addr.path[path.len] = 0;

        try posix.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
        try posix.listen(fd, backlog);

        log.info("unix listener bound on {s} fd={d} backlog={d}", .{ path, fd, backlog });
        return fd;
    }

    const is_linux = builtin.target.os.tag == .linux;

    /// Apply TCP socket options on accepted connections.
    /// Matches TigerBeetle's io/common.zig: Linux-specific options
    /// (KEEPIDLE, KEEPINTVL, KEEPCNT, USER_TIMEOUT, NODELAY) are
    /// guarded — macOS doesn't expose the same TCP constants.
    ///
    /// These are the only timeouts an HTTP connection has; what each
    /// bounds was measured (`docs/internal/send-stall-findings.md`):
    /// - USER_TIMEOUT, 90 s: how long sent data may stay unacknowledged,
    ///   or wait untransmitted behind a zero receive window. A client
    ///   that stops reading, or vanishes, is aborted after it (92.5 to
    ///   94 s measured); the pending send fails and the connection
    ///   closes, giving back a borrowed large buffer. Progress, a byte
    ///   taken, starts it again: a client that trickles is not closed.
    ///   90 s is TigerBeetle's formula over our keepalive values
    ///   (`tcp_user_timeout_ms = (keepidle + keepintvl * keepcnt)` in
    ///   TB's `constants.zig`): 60 + 10 × 3. TB's own, 5 + 4 × 3 = 17 s,
    ///   are for replicas on one network; a browser's link stalls
    ///   longer. It is also how long a stalled client holds a large
    ///   response buffer (`constants.response_large_buffers_max`).
    /// - KEEPALIVE after 60 s idle, every 10 s, 3 probes: finds a peer
    ///   that vanished while nothing was being sent (USER_TIMEOUT
    ///   decides when it is given up). A live peer answers them, so an
    ///   idle connection, or one that sent half a request, stays open.
    /// A failure to set one is ignored: the connection works without.
    pub fn set_tcp_options(fd: fd_t) void {
        posix.setsockopt(
            fd,
            posix.SOL.SOCKET,
            posix.SO.KEEPALIVE,
            &std.mem.toBytes(@as(c_int, 1)),
        ) catch {};
        if (is_linux) {
            posix.setsockopt(
                fd,
                posix.IPPROTO.TCP,
                posix.TCP.NODELAY,
                &std.mem.toBytes(@as(c_int, 1)),
            ) catch {};
            posix.setsockopt(
                fd,
                posix.IPPROTO.TCP,
                posix.TCP.KEEPIDLE,
                &std.mem.toBytes(@as(c_int, 60)),
            ) catch {};
            posix.setsockopt(
                fd,
                posix.IPPROTO.TCP,
                posix.TCP.KEEPINTVL,
                &std.mem.toBytes(@as(c_int, 10)),
            ) catch {};
            posix.setsockopt(
                fd,
                posix.IPPROTO.TCP,
                posix.TCP.KEEPCNT,
                &std.mem.toBytes(@as(c_int, 3)),
            ) catch {};
            posix.setsockopt(
                fd,
                posix.IPPROTO.TCP,
                posix.TCP.USER_TIMEOUT,
                &std.mem.toBytes(@as(c_int, 90_000)),
            ) catch {};
        }
    }

    /// Synchronous non-blocking accept. Direct syscall, not through
    /// the ring. **Principled divergence from TB:** TB uses
    /// `io.accept` as an async ring op matching their per-connection
    /// VSR lifecycle. For our shape (SQLite is the bottleneck, not
    /// syscall overhead) the async accept adds complexity with no
    /// latency gain; the synchronous variant matches our server
    /// tick model cleanly.
    pub fn try_accept(_: *IO, listen_fd: fd_t) ?fd_t {
        const fd = posix.accept(
            listen_fd,
            null,
            null,
            posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
        ) catch return null;
        return fd;
    }

    /// The process group of the process on the other end of a connected
    /// Unix socket: the pid the kernel recorded when that process
    /// connected (`SO_PEERCRED` on Linux, `LOCAL_PEERPID` on macOS),
    /// and that pid's group now (getpgid(2)). Null when the kernel gives
    /// none (a peer in another pid namespace reads as 0), or when no
    /// process has that pid any more.
    ///
    /// **Principled addition to TB's IO surface:** TB's peers are
    /// replicas and clients it never signals. The server reads this
    /// once, at accept, and checks it against the group of the process
    /// a READY says it is, which its supervisor started: a process is
    /// paired only if it runs in that group, so that a kill of that
    /// group reaches it (`Server.Processes.sidecar_ready_attested`,
    /// `docs/internal/decision-sidecar-fault-model.md`). A pid is never
    /// kept, nor signalled: by the time it is read it may be another
    /// process's. A pid reused between the connect and this call names
    /// the group of whoever took it, which matches a supervised group
    /// only if that process runs in it. The syscall is called directly:
    /// `posix.getsockopt` leaves its length argument unset on the way in.
    pub fn peer_group(io: *IO, fd: fd_t) ?posix.pid_t {
        assert(fd >= 0);
        const pid = io.peer_pid(fd) orelse return null;
        const group = getpgid(pid);
        if (group <= 0) return null;
        return group;
    }

    /// The pid of the process that connected the Unix socket `fd`, as
    /// the kernel recorded it then; null when it gives none. Read once,
    /// at accept, beside its group: the server compares it with the pid
    /// of its own child, the process the READY names, which no other
    /// process can have while that child is not reaped (contract clause
    /// P9, `Server.Processes.sidecar_ready_child`). Never signalled.
    pub fn peer_pid(_: *IO, fd: fd_t) ?posix.pid_t {
        assert(fd >= 0);
        const pid: posix.pid_t = switch (builtin.target.os.tag) {
            .linux => pid: {
                var credentials: PeerCredentials = undefined;
                var size: posix.socklen_t = @sizeOf(PeerCredentials);
                const result = posix.system.getsockopt(
                    fd,
                    posix.SOL.SOCKET,
                    posix.SO.PEERCRED,
                    @ptrCast(&credentials),
                    &size,
                );
                if (posix.errno(result) != .SUCCESS) return null;
                if (size != @sizeOf(PeerCredentials)) return null;
                break :pid credentials.pid;
            },
            .macos, .ios, .tvos, .watchos => pid: {
                var pid: posix.pid_t = 0;
                var size: posix.socklen_t = @sizeOf(posix.pid_t);
                const result = posix.system.getsockopt(
                    fd,
                    darwin_sol_local,
                    darwin_local_peerpid,
                    @ptrCast(&pid),
                    &size,
                );
                if (posix.errno(result) != .SUCCESS) return null;
                if (size != @sizeOf(posix.pid_t)) return null;
                break :pid pid;
            },
            else => comptime unreachable,
        };
        if (pid <= 0) return null;
        return pid;
    }

    /// Linux's `struct ucred` (socket(7)), which the standard library
    /// does not declare.
    const PeerCredentials = extern struct {
        pid: posix.pid_t,
        uid: posix.uid_t,
        gid: posix.gid_t,
    };

    /// macOS `<sys/un.h>`: `SOL_LOCAL` and `LOCAL_PEERPID`, which the
    /// standard library does not declare.
    const darwin_sol_local: i32 = 0;
    const darwin_local_peerpid: u32 = 0x002;

    /// getpgid(2), which the standard library does not declare.
    extern "c" fn getpgid(pid: posix.pid_t) posix.pid_t;

    /// Submit an async recv through io_uring.
    pub fn recv(
        self: *IO,
        fd: fd_t,
        buffer: []u8,
        completion: *Completion,
        context: *anyopaque,
        callback: CallbackFn,
    ) void {
        assert(buffer.len > 0);
        assert(completion.operation == .none);
        completion.context = context;
        completion.callback = callback;
        completion.operation = .recv;
        self.inner.recv(
            *Completion,
            completion,
            recv_bridge,
            &completion.inner,
            @intCast(fd),
            buffer,
        );
    }

    fn recv_bridge(
        completion: *Completion,
        _: *InnerIO.Completion,
        result: InnerIO.RecvError!usize,
    ) void {
        completion.operation = .none;
        const bytes: i32 = if (result) |n| @intCast(n) else |_| -1;
        completion.callback(completion.context, bytes);
    }

    /// Submit an async send through io_uring.
    pub fn send(
        self: *IO,
        fd: fd_t,
        buffer: []const u8,
        completion: *Completion,
        context: *anyopaque,
        callback: CallbackFn,
    ) void {
        assert(buffer.len > 0);
        assert(completion.operation == .none);
        completion.context = context;
        completion.callback = callback;
        completion.operation = .send;
        self.inner.send(
            *Completion,
            completion,
            send_bridge,
            &completion.inner,
            @intCast(fd),
            buffer,
        );
    }

    fn send_bridge(
        completion: *Completion,
        _: *InnerIO.Completion,
        result: InnerIO.SendError!usize,
    ) void {
        completion.operation = .none;
        const bytes: i32 = if (result) |n| @intCast(n) else |_| -1;
        completion.callback(completion.context, bytes);
    }

    /// Open a non-blocking TCP client socket. Companion to
    /// `open_listener` — same shape, just no bind/listen. Caller
    /// submits `connect()` to bring the socket up through the ring.
    ///
    /// **Principled addition (H.4):** TB has no client-socket helper
    /// on their IO wrapper because their VSR clients talk to replicas
    /// over a pre-established pool via `MessageBus`. Our benchmark
    /// load generator (and any future client-shape tool) needs
    /// `socket(2)` with the same NONBLOCK/CLOEXEC/NODELAY defaults
    /// `open_listener` applies. Exposing the helper here rather than
    /// open-coding it per-caller keeps the client-socket setup
    /// shape consistent across the project.
    pub fn open_client_socket(_: *IO, family: u16) !fd_t {
        const fd = try posix.socket(
            family,
            posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
            0,
        );
        errdefer posix.close(fd);
        posix.setsockopt(
            fd,
            posix.IPPROTO.TCP,
            posix.TCP.NODELAY,
            &std.mem.toBytes(@as(c_int, 1)),
        ) catch {};
        return fd;
    }

    /// Submit an async connect through io_uring / kqueue.
    /// Callback fires once with result = 0 on success, -1 on error —
    /// same raw-i32 convention as recv/send.
    ///
    /// **Principled addition (H.4):** TB's `io/linux.zig` and
    /// `io/darwin.zig` already expose `connect` with typed callbacks
    /// (TB:965). We bridge that to our raw-i32 callback shape here,
    /// matching the `recv_bridge`/`send_bridge` pattern. Connect is
    /// a prerequisite for client-side code paths (benchmark load
    /// generator in benchmark_load.zig, plus any future admin-probe
    /// or health-check tool); recv/send already work for any fd, so
    /// exposing connect completes the client-shape verb set.
    pub fn connect(
        self: *IO,
        fd: fd_t,
        address: std.net.Address,
        completion: *Completion,
        context: *anyopaque,
        callback: CallbackFn,
    ) void {
        assert(completion.operation == .none);
        completion.context = context;
        completion.callback = callback;
        completion.operation = .connect;
        self.inner.connect(
            *Completion,
            completion,
            connect_bridge,
            &completion.inner,
            @intCast(fd),
            address,
        );
    }

    fn connect_bridge(
        completion: *Completion,
        _: *InnerIO.Completion,
        result: InnerIO.ConnectError!void,
    ) void {
        completion.operation = .none;
        const code: i32 = if (result) |_| 0 else |_| -1;
        completion.callback(completion.context, code);
    }

    /// Non-blocking send — try to send immediately without the ring.
    /// **Principled fast-path addition:** TB's `io/linux.zig` exposes
    /// `send_now` as an internal synchronous syscall to avoid ring
    /// overhead on small payloads; we forward it through the wrapper
    /// because `connection.zig`'s response-send path uses it for the
    /// common "fits in one write" case before falling back to
    /// async `send()`. TB's equivalent pattern lives in their
    /// `io.SendBuffer` fast-path logic.
    pub fn send_now(self: *IO, fd: fd_t, buffer: []const u8) ?usize {
        return self.inner.send_now(@intCast(fd), buffer);
    }

    /// Initiate graceful shutdown of a socket. **Principled
    /// addition:** thin forward to TB's `io.shutdown`; our callers
    /// (`connection.zig` on peer-close, `server.zig` on teardown)
    /// need the verb exposed at the wrapper level because they
    /// otherwise deal only in our `CallbackFn` shape. Error is
    /// swallowed — shutdown is best-effort; the fd is closed
    /// regardless.
    pub fn shutdown(self: *IO, fd: fd_t, how: posix.ShutdownHow) void {
        self.inner.shutdown(@intCast(fd), how) catch {};
    }

    pub fn close(_: *IO, fd: fd_t) void {
        posix.close(fd);
    }

    /// Run the event loop for the given duration. io_uring unified wait —
    /// one io_uring_enter() waits for recv/send completions and timeouts
    /// simultaneously. No epoll, no busy-polling.
    pub fn run_for_ns(self: *IO, ns: u64) void {
        self.inner.run_for_ns(@intCast(@min(ns, std.math.maxInt(u63)))) catch |err| {
            log.err("io_uring run_for_ns error: {}", .{err});
        };
    }

    /// Submit what is queued and run the completions that are ready,
    /// without waiting.
    pub fn run(self: *IO) void {
        self.inner.run() catch |err| {
            log.err("io_uring run error: {}", .{err});
        };
    }

    /// Wait until completions have run, or for `ns`, whichever is first.
    pub fn run_once_for_ns(self: *IO, ns: u64) void {
        assert(ns > 0);
        self.inner.run_once_for_ns(@intCast(@min(ns, std.math.maxInt(u63)))) catch |err| {
            log.err("io_uring run_once_for_ns error: {}", .{err});
        };
    }
};

test "peer_group, peer_pid: the process that connected a socket, and its group" {
    var fds: [2]posix.fd_t = undefined;
    const result = std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    try std.testing.expectEqual(@as(c_int, 0), result);
    defer for (fds) |fd| posix.close(fd);

    // `peer_group` reads no state of the IO: no ring is needed.
    var io: IO = undefined;
    const self_group = IO.getpgid(0);
    try std.testing.expect(self_group > 0);
    try std.testing.expectEqual(@as(?posix.pid_t, self_group), io.peer_group(fds[0]));
    try std.testing.expectEqual(@as(?posix.pid_t, self_group), io.peer_group(fds[1]));
    const self_pid: posix.pid_t = @intCast(std.c.getpid());
    try std.testing.expectEqual(@as(?posix.pid_t, self_pid), io.peer_pid(fds[0]));
}

/// What the kernel does with a socket's operations in flight when it is
/// shut down or closed: the behaviour `connection.zig` ends a stream by
/// (`terminate`) and `SimIO` models (`shutdown`, `close`). Checked on
/// the kernel the tests run on: io_uring.
const InFlightTest = struct {
    const Result = struct {
        completion: IO.Completion = .{},
        result: ?i32 = null,

        fn callback(context: *anyopaque, result: i32) void {
            const self: *Result = @ptrCast(@alignCast(context));
            assert(self.result == null);
            self.result = result;
        }
    };

    io: IO,
    server: fd_t,
    client: fd_t,

    const fd_t = posix.fd_t;

    /// A TCP connection over loopback, the server's end accepted, both
    /// ends' buffers small so that a send soon waits.
    fn init(test_case: *InFlightTest) !void {
        test_case.io = try IO.init();
        errdefer test_case.io.deinit();
        const any = try std.net.Address.parseIp4("127.0.0.1", 0);
        const listener = try test_case.io.open_listener(any);
        defer posix.close(listener);

        var address: std.net.Address = undefined;
        var address_size: posix.socklen_t = @sizeOf(std.net.Address);
        try posix.getsockname(listener, &address.any, &address_size);

        test_case.client = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
        const small = std.mem.toBytes(@as(c_int, 4096));
        try posix.setsockopt(test_case.client, posix.SOL.SOCKET, posix.SO.RCVBUF, &small);
        try posix.connect(test_case.client, &address.any, address.getOsSockLen());
        test_case.server = test_case.io.try_accept(listener).?;
        try posix.setsockopt(test_case.server, posix.SOL.SOCKET, posix.SO.SNDBUF, &small);
    }

    /// Send until the kernel takes no more: the client reads nothing.
    fn fill(test_case: *InFlightTest) void {
        var bytes: [4096]u8 = undefined;
        @memset(&bytes, 'x');
        // Until no byte is taken over a few rounds: the acknowledgments
        // in flight free room for a while after the first refusal.
        var rounds_quiet: u32 = 0;
        for (0..1_000) |_| {
            if (rounds_quiet == 3) return;
            if (test_case.io.send_now(test_case.server, &bytes)) |_| {
                rounds_quiet = 0;
            } else {
                rounds_quiet += 1;
                std.time.sleep(10 * std.time.ns_per_ms);
            }
        }
        @panic("fill: the kernel kept taking bytes");
    }

    fn run_until_done(test_case: *InFlightTest, results: []const *const Result) !void {
        for (0..200) |_| {
            for (results) |result| {
                if (result.result == null) break;
            } else return;
            test_case.io.run_for_ns(10 * std.time.ns_per_ms);
        }
        return error.TestUnexpectedResult;
    }
};

test "io: a shutdown completes a receive and a send in flight" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var test_case: InFlightTest = undefined;
    try test_case.init();
    defer test_case.io.deinit();
    defer posix.close(test_case.client);
    defer posix.close(test_case.server);

    test_case.fill();
    var receive: InFlightTest.Result = .{};
    var send: InFlightTest.Result = .{};
    var byte: [1]u8 = undefined;
    var bytes: [4096]u8 = undefined;
    @memset(&bytes, 'y');
    const callback = InFlightTest.Result.callback;
    test_case.io.recv(test_case.server, &byte, &receive.completion, &receive, callback);
    test_case.io.send(test_case.server, &bytes, &send.completion, &send, callback);
    for (0..5) |_| test_case.io.run_for_ns(10 * std.time.ns_per_ms);
    // Both wait: the client sends nothing and reads nothing.
    try std.testing.expectEqual(@as(?i32, null), receive.result);
    try std.testing.expectEqual(@as(?i32, null), send.result);

    test_case.io.shutdown(test_case.server, .both);
    try test_case.run_until_done(&.{ &receive, &send });
    // End of file, and the send refused (EPIPE): neither waits on.
    try std.testing.expectEqual(@as(?i32, 0), receive.result);
    try std.testing.expectEqual(@as(?i32, -1), send.result);
}

test "io: a close leaves a receive in flight, and the socket open, until the peer ends it" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var test_case: InFlightTest = undefined;
    try test_case.init();
    defer test_case.io.deinit();

    var receive: InFlightTest.Result = .{};
    var byte: [1]u8 = undefined;
    const callback = InFlightTest.Result.callback;
    test_case.io.recv(test_case.server, &byte, &receive.completion, &receive, callback);
    test_case.io.run_for_ns(10 * std.time.ns_per_ms);
    test_case.io.close(test_case.server);
    for (0..5) |_| test_case.io.run_for_ns(10 * std.time.ns_per_ms);
    // Not cancelled, not completed.
    try std.testing.expectEqual(@as(?i32, null), receive.result);
    // And the client saw no close: the receive holds the socket open.
    var client_byte: [1]u8 = undefined;
    const client_read = posix.recv(test_case.client, &client_byte, posix.MSG.DONTWAIT);
    try std.testing.expectError(error.WouldBlock, client_read);

    // The receive completes when the peer ends the connection, long
    // after its fd was closed: into a completion its owner may have
    // reused by then.
    posix.close(test_case.client);
    try test_case.run_until_done(&.{&receive});
    try std.testing.expectEqual(@as(?i32, 0), receive.result);
}

// The per-OS implementations are TigerBeetle's, and so are their tests.
// They are reached from here because a test binary cannot be rooted in
// `io/`: its files import their siblings of this file.
test {
    _ = @import("io/test.zig");
}
