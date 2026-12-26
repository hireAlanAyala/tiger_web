//! Simulated IO — deterministic replacement for the real epoll-based IO.
//!
//! All operations complete synchronously during `run_for_ns`. A seeded
//! PRNG controls ordering, partial delivery, and fault injection.
//! Same seed → same faults → fully reproducible.
//!
//! Extracted from sim.zig so both sim.zig (native handler tests) and
//! sim_sidecar_harness.zig (sidecar handler tests) can import it without
//! pulling in each other's test code.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const http = @import("framework/http.zig");
const failure_page = @import("framework/failure_page.zig");
const kissly = @import("framework/kissly.zig");
const App = @import("app.zig");
const auth = @import("framework/auth.zig");
const PRNG = @import("stdx").PRNG;

pub const SimIO = struct {
    pub const fd_t = i32;

    pub const Completion = struct {
        fd: fd_t = 0,
        operation: Op = .none,
        context: *anyopaque = undefined,
        callback: *const fn (*anyopaque, i32) void = undefined,
        buffer: ?[]u8 = null,
        buffer_const: ?[]const u8 = null,

        const Op = enum {
            none,
            recv,
            send,
        };
    };

    /// Clients that hold any request and any response.
    pub const clients_large = 8;
    /// Clients of small buffers, after the large: many connections at
    /// once that each send a short request and read little, for the
    /// streams' places (`sim_sidecar_streams.zig`, 64 of them and more),
    /// and every one of the server's connections held at once by
    /// refusals, with one more that waits to be accepted (130 after the
    /// first 8 cover the 128 connections and one).
    /// Small so that a harness, which holds its `SimIO` on the stack,
    /// stays small: a large client is about 400 KiB.
    const clients_small = 130;
    pub const max_clients = clients_large + clients_small;
    pub const client_small_first = clients_large;
    const client_small_send_size = 4 * 1024;
    const client_small_recv_size = 16 * 1024;
    /// A completion per client for each direction, and some: every
    /// client may hold a connection with a receive and a send in flight
    /// at once (a stream, a refusal held), as `streams_fuzz.zig`'s do.
    const max_pending = 2 * max_clients + 16;
    /// The most bytes of a request a test injects at once: a server's
    /// receive buffer, for the project compiled into this binary.
    const request_size_max = http.recv_buf_size(App.request_body_max);
    const client_buf_size = (request_size_max + http.send_buf_max) * 2;
    /// What a client holds of the server's responses: a response from a
    /// large buffer (`http.response_large_max`) and what follows it.
    pub const client_recv_size = (request_size_max + http.response_large_max) * 2;

    /// Pending completion queue.
    pending: [max_pending]PendingOp,
    pending_count: u32,

    /// Simulated client connections. Their buffers are slices of the
    /// two arrays below, set when a client connects: `SimIO` is at its
    /// final address by then.
    clients: [max_clients]SimClient,
    client_buffers_large: [clients_large]struct {
        send: [client_buf_size]u8,
        recv: [client_recv_size]u8,
    },
    client_buffers_small: [clients_small]struct {
        send: [client_small_send_size]u8,
        recv: [client_small_recv_size]u8,
    },
    next_fd: fd_t,

    /// PRNG for deterministic behavior.
    prng: PRNG,

    /// Fault injection probabilities. Each operation rolls the PRNG and
    /// fails with -1 if the roll hits. Ratio.zero() means no faults.
    /// Same seed → same faults → fully reproducible.
    accept_fault_probability: PRNG.Ratio,
    recv_fault_probability: PRNG.Ratio,
    send_fault_probability: PRNG.Ratio,
    /// Probability that send_now returns null (WouldBlock simulation).
    /// Controls how often the fast path succeeds vs falls back to async.
    /// Swarm testing should randomize this per seed.
    send_now_fault_probability: PRNG.Ratio,
    /// When true, a recv takes every byte the client has sent that fits
    /// the buffer, in one read, rather than a random part of them: for
    /// a test of what the server does with bytes that arrive together
    /// (a request whose headers end inside the read that passes a limit).
    recv_whole: bool,
    /// The `__Host-tiger_id` cookie every injected request sends: one this
    /// key signed for these ids (by default a visitor and a user, both
    /// 1), these bytes as they are (a forged or old cookie), or none.
    cookie: RequestCookie,
    /// Whether every request asks its connection closed after its answer
    /// (`close_header`).
    close_asked: bool,
    /// When false, the kernel gives no process group for a peer
    /// (`peer_group` is null), as for a peer in another pid namespace.
    peer_group_known: bool,
    /// Where the group of a client's peer is read, at accept, when a
    /// test runs processes of its own (`sim_os.zig`, through the
    /// harness): the group, now, of the process that connected the
    /// client, or null when no process has its pid. Without it, each
    /// connection's peer has a group of its own (`client_peer_group`).
    peer_groups: ?PeerGroups,

    /// Logical tick counter for completion scheduling.
    current_tick: u64,

    const PendingOp = struct {
        completion: *Completion,
        active: bool,
        /// TB pattern: completions have a ready_at tick. Only processed
        /// when current_tick >= ready_at. New submissions from callbacks
        /// get ready_at = current_tick + 1, preventing infinite cascade.
        ready_at: u64 = 0,
    };

    /// What `peer_groups` holds: a context and the function that reads
    /// the group of the process on a client.
    pub const PeerGroups = struct {
        context: *anyopaque,
        group_of_client: *const fn (context: *anyopaque, client_index: usize) ?std.posix.pid_t,
        /// The pid that connected the client, as the kernel recorded it.
        pid_of_client: *const fn (context: *anyopaque, client_index: usize) ?std.posix.pid_t,
    };

    pub const SimClient = struct {
        connected: bool,
        accepted: bool,
        /// The server shut its socket down or closed it: the client
        /// has seen the end of what it is sent.
        server_closed: bool,
        /// The server shut down only its sending side: the client has
        /// read to the end, and what it sends still arrives.
        server_sent_end: bool,
        /// The client ended its side (`end_client`): the server receives
        /// what it had sent, then end of file. It still reads.
        send_ended: bool,
        /// The server closed the socket with bytes of the client's
        /// unread, so the kernel reset it: a real client may lose what
        /// it was sent and had not read (`close`).
        reset: bool,
        fd: fd_t,
        /// Which listener this client connects to. Models the OS:
        /// accept(listen_fd) only returns connections for that socket.
        target_listen_fd: fd_t,
        // Data injected by the test, to be "received" by the server.
        send_buf: []u8,
        send_len: u32,
        send_pos: u32,
        // Data sent by the server, readable by the test.
        recv_buf: []u8,
        recv_len: u32,
        /// The client does not read: a send to it would block, and one
        /// in flight does not complete until it reads again or goes
        /// away (a slow client). Set by `stall_client`.
        stalled: bool,

        fn init() SimClient {
            return .{
                .connected = false,
                .accepted = false,
                .server_closed = false,
                .server_sent_end = false,
                .send_ended = false,
                .reset = false,
                .fd = 0,
                .target_listen_fd = 1,
                .send_buf = &.{},
                .send_len = 0,
                .send_pos = 0,
                .recv_buf = &.{},
                .recv_len = 0,
                .stalled = false,
            };
        }
    };

    pub fn init(seed: u64) SimIO {
        var sim: SimIO = undefined;
        sim.init_in_place(seed);
        return sim;
    }

    /// `init` where the SimIO already is. Ours: a SimIO is megabytes
    /// (its clients' buffers), and built by value it takes twice that
    /// of the stack, past the default 8 MiB of a fuzzer run directly
    /// (`tiger-fuzz-sidecar mutation_turn <seed>`), where `zig build`
    /// raises the limit. A fuzzer whose SimIO is on the heap uses this.
    pub fn init_in_place(sim: *SimIO, seed: u64) void {
        // Field by field: a struct literal is built on the stack first.
        // The pending completions, the clients and their buffers are
        // set below or by each client's use.
        sim.pending_count = 0;
        sim.next_fd = 100;
        sim.prng = PRNG.from_seed(seed);
        sim.accept_fault_probability = PRNG.Ratio.zero();
        sim.recv_fault_probability = PRNG.Ratio.zero();
        sim.send_fault_probability = PRNG.Ratio.zero();
        sim.send_now_fault_probability = PRNG.Ratio.zero();
        sim.recv_whole = false;
        sim.close_asked = false;
        sim.cookie = .{ .signed = .{ .visitor = 1, .user = 1, .issued_ms = cookie_issued_ms } };
        sim.peer_group_known = true;
        sim.peer_groups = null;
        sim.current_tick = 0;
        for (&sim.pending) |*p| {
            p.* = .{ .completion = undefined, .active = false };
        }
        for (&sim.clients) |*c| {
            c.* = SimClient.init();
        }
    }

    pub fn deinit(_: *SimIO) void {}

    /// SimIO equivalent of IO.open_unix_listener. No real socket —
    /// returns a synthetic fd from the same allocator as client fds.
    /// The accept completion matches clients by this fd via
    /// target_listen_fd.
    pub fn open_unix_listener(self: *SimIO, _: []const u8, backlog: u31) !fd_t {
        assert(backlog > 0);
        const fd = self.next_fd;
        self.next_fd += 1;
        return fd;
    }

    // --- Test control API ---

    /// Simulate a client connecting to a specific listener.
    /// Models the OS: a client connects to a socket address, which
    /// maps to a listen_fd. accept(listen_fd) only returns connections
    /// for that socket. No "match any" — that doesn't exist in the kernel.
    pub fn connect_client(self: *SimIO, client_index: usize, target_listen_fd: fd_t) void {
        assert(client_index < max_clients);
        if (client_index < clients_large) {
            const buffers = &self.client_buffers_large[client_index];
            self.clients[client_index].send_buf = &buffers.send;
            self.clients[client_index].recv_buf = &buffers.recv;
        } else {
            const buffers = &self.client_buffers_small[client_index - clients_large];
            self.clients[client_index].send_buf = &buffers.send;
            self.clients[client_index].recv_buf = &buffers.recv;
        }
        self.clients[client_index].connected = true;
        self.clients[client_index].accepted = false;
        self.clients[client_index].server_closed = false;
        self.clients[client_index].server_sent_end = false;
        self.clients[client_index].send_ended = false;
        self.clients[client_index].reset = false;
        self.clients[client_index].fd = self.next_fd;
        self.next_fd += 1;
        self.clients[client_index].target_listen_fd = target_listen_fd;
        self.clients[client_index].send_len = 0;
        self.clients[client_index].send_pos = 0;
        self.clients[client_index].recv_len = 0;
        self.clients[client_index].stalled = false;
    }

    /// The client stops reading (`stalled`), or reads again.
    pub fn stall_client(self: *SimIO, client_index: usize, stalled: bool) void {
        assert(client_index < max_clients);
        assert(self.clients[client_index].connected);
        self.clients[client_index].stalled = stalled;
    }

    /// Simulate a client disconnecting. The next recv/send on this
    /// fd will return -1, triggering connection close on the server.
    pub fn disconnect_client(self: *SimIO, client_index: usize) void {
        assert(client_index < max_clients);
        assert(self.clients[client_index].connected);
        self.clients[client_index].connected = false;
    }

    /// The client ends its side, all it injected sent, and reads on:
    /// `shutdown(SHUT_WR)`, or a close once it has read its answer.
    pub fn end_client(self: *SimIO, client_index: usize) void {
        assert(client_index < max_clients);
        assert(self.clients[client_index].connected);
        self.clients[client_index].send_ended = true;
    }

    /// Whether the client has read to the end of what it is sent.
    pub fn sent_end(client: *const SimClient) bool {
        return client.server_closed or client.server_sent_end;
    }

    /// Inject raw bytes from a simulated client.
    pub fn inject_bytes(self: *SimIO, client_index: usize, data: []const u8) void {
        assert(client_index < max_clients);
        const client = &self.clients[client_index];
        assert(client.connected);
        assert(!client.send_ended);
        // Received whole: the buffer is used again from its start, so a
        // client may send more in its life than it holds at once.
        if (client.send_pos == client.send_len) {
            client.send_pos = 0;
            client.send_len = 0;
        }
        assert(client.send_len + data.len <= client.send_buf.len);
        stdx.copy_disjoint(.exact, u8, client.send_buf[client.send_len..][0..data.len], data);
        client.send_len += @intCast(data.len);
    }

    /// Inject an HTTP POST request with a body.
    pub fn inject_post(self: *SimIO, client_index: usize, path: []const u8, body: []const u8) void {
        self.inject_with_body(client_index, "POST ", path, body, "");
    }

    /// A POST by the browser engine, a call: `Kissly-Request` with an
    /// order, and `build`, the build of the server under test.
    pub fn inject_post_call(
        self: *SimIO,
        client_index: usize,
        path: []const u8,
        body: []const u8,
        build: u128,
    ) void {
        var headers_buf: [engine_headers_max]u8 = undefined;
        const headers = engine_headers(&headers_buf, client_index, build, .call);
        self.inject_with_body(client_index, "POST ", path, body, headers);
    }

    const EngineRequest = enum { call, stream };

    /// The page of the engine's requests is `client_index`'s own: two
    /// clients' streams of one address are two pages', which share no
    /// place (`live.zig`, `Key`).
    fn engine_headers(
        buf: *[engine_headers_max]u8,
        client_index: usize,
        build: u128,
        engine_request: EngineRequest,
    ) []const u8 {
        const page: u128 = client_index + 1;
        return switch (engine_request) {
            .call => std.fmt.bufPrint(buf, engine_headers_format, .{ page, 1, build, "" }),
            .stream => std.fmt.bufPrint(buf, engine_headers_format, .{
                page,
                0,
                build,
                "Kissly-Stream: 1\r\n",
            }),
        } catch unreachable;
    }

    const engine_headers_format = "Kissly-Request: {x:0>32} {d}\r\nKissly-Build: {x:0>32}\r\n{s}";
    const engine_headers_max = 128;

    /// Inject an HTTP POST with `extra_headers` (each line ending in
    /// CRLF), as a browser sends `Origin` and `Sec-Fetch-Site`.
    pub fn inject_post_with_headers(
        self: *SimIO,
        client_index: usize,
        path: []const u8,
        body: []const u8,
        extra_headers: []const u8,
    ) void {
        self.inject_with_body(client_index, "POST ", path, body, extra_headers);
    }

    /// Inject an HTTP PUT request to a path with a body.
    pub fn inject_put(self: *SimIO, client_index: usize, path: []const u8, body: []const u8) void {
        self.inject_with_body(client_index, "PUT ", path, body, "");
    }

    pub const close_header = "Connection: close\r\n";

    fn write_close_header(self: *const SimIO, buf: []u8) usize {
        if (!self.close_asked) return 0;
        stdx.copy_disjoint(.exact, u8, buf[0..close_header.len], close_header);
        return close_header.len;
    }

    fn inject_with_body(
        self: *SimIO,
        client_index: usize,
        method: []const u8,
        path: []const u8,
        body: []const u8,
        extra_headers: []const u8,
    ) void {
        var buf: [request_size_max]u8 = undefined;
        var pos: usize = 0;

        stdx.copy_disjoint(.exact, u8, buf[pos..][0..method.len], method);
        pos += method.len;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..path.len], path);
        pos += path.len;
        const line2 = " HTTP/1.1\r\n";
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..line2.len], line2);
        pos += line2.len;
        pos += write_cookie_header(self.cookie, buf[pos..]);
        pos += self.write_close_header(buf[pos..]);
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..extra_headers.len], extra_headers);
        pos += extra_headers.len;
        const cl_hdr = "Content-Length: ";
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..cl_hdr.len], cl_hdr);
        pos += cl_hdr.len;

        var cl_buf: [10]u8 = undefined;
        const cl_str = format_u32(&cl_buf, @intCast(body.len));
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..cl_str.len], cl_str);
        pos += cl_str.len;

        const end = "\r\n\r\n";
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..end.len], end);
        pos += end.len;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..body.len], body);
        pos += body.len;

        self.inject_bytes(client_index, buf[0..pos]);
    }

    /// Inject an HTTP GET to a path.
    pub fn inject_get(self: *SimIO, client_index: usize, path: []const u8) void {
        self.inject_get_with_headers(client_index, path, "");
    }

    /// A GET by the browser engine, a call (`inject_post_call`).
    pub fn inject_get_call(
        self: *SimIO,
        client_index: usize,
        path: []const u8,
        build: u128,
    ) void {
        var headers_buf: [engine_headers_max]u8 = undefined;
        const headers = engine_headers(&headers_buf, client_index, build, .call);
        self.inject_get_with_headers(client_index, path, headers);
    }

    /// A page's own stream, as the browser engine asks for it: order 0
    /// and `Kissly-Stream`, on the page's address.
    pub fn inject_get_stream(
        self: *SimIO,
        client_index: usize,
        path: []const u8,
        build: u128,
    ) void {
        var headers_buf: [engine_headers_max]u8 = undefined;
        const headers = engine_headers(&headers_buf, client_index, build, .stream);
        self.inject_get_with_headers(client_index, path, headers);
    }

    pub fn inject_get_with_headers(
        self: *SimIO,
        client_index: usize,
        path: []const u8,
        extra_headers: []const u8,
    ) void {
        var buf: [request_size_max]u8 = undefined;
        var pos: usize = 0;

        const line1 = "GET ";
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..line1.len], line1);
        pos += line1.len;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..path.len], path);
        pos += path.len;
        const line2 = " HTTP/1.1\r\n";
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..line2.len], line2);
        pos += line2.len;
        pos += write_cookie_header(self.cookie, buf[pos..]);
        pos += self.write_close_header(buf[pos..]);
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..extra_headers.len], extra_headers);
        pos += extra_headers.len;
        const end = "\r\n";
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..end.len], end);
        pos += end.len;

        self.inject_bytes(client_index, buf[0..pos]);
    }

    /// Inject an HTTP DELETE to a path.
    pub fn inject_delete(self: *SimIO, client_index: usize, path: []const u8) void {
        self.inject_delete_with_headers(client_index, path, "");
    }

    fn inject_delete_with_headers(
        self: *SimIO,
        client_index: usize,
        path: []const u8,
        extra_headers: []const u8,
    ) void {
        var buf: [request_size_max]u8 = undefined;
        var pos: usize = 0;

        const line1 = "DELETE ";
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..line1.len], line1);
        pos += line1.len;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..path.len], path);
        pos += path.len;
        const line2 = " HTTP/1.1\r\n";
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..line2.len], line2);
        pos += line2.len;
        pos += write_cookie_header(self.cookie, buf[pos..]);
        pos += self.write_close_header(buf[pos..]);
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..extra_headers.len], extra_headers);
        pos += extra_headers.len;
        const end = "\r\n";
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..end.len], end);
        pos += end.len;

        self.inject_bytes(client_index, buf[0..pos]);
    }

    /// Parsed HTTP response for test verification.
    /// The cookie a request sends (`SimIO.cookie`).
    pub const RequestCookie = union(enum) {
        signed: auth.CookieIdentity,
        raw: []const u8,
        none,
    };

    pub const HttpResponse = struct {
        status_code: u16,
        body: []const u8,
        /// The value of the `__Host-tiger_id` cookie the response sets,
        /// or null when it sets none.
        set_cookie: ?[]const u8,

        /// The identity the response's cookie names, verified with the
        /// key requests are signed with; null when it sets none. A
        /// cookie that does not verify fails the test.
        pub fn cookie(self: HttpResponse) !?auth.CookieIdentity {
            const value = self.set_cookie orelse return null;
            return auth.verify_cookie(value, test_key) orelse error.TestUnexpectedResult;
        }

        /// Whether the page is a shop's handler's error: every answer is
        /// HTTP 200, and the error is in the body.
        pub fn page_has_error(self: HttpResponse) bool {
            return std.mem.indexOf(u8, self.body, "<div class=\"error\">") != null;
        }

        /// The outcome when this is the framework's failure page
        /// (`failure_page.zig`), null for any other page.
        pub fn failure(self: HttpResponse) ?failure_page.Outcome {
            return failure_page.outcome_of(self.body);
        }

        /// The reference a failure page gives (`failure_page.reference_of`),
        /// null for any other page and for a failure answered without a slot.
        pub fn reference(self: HttpResponse) ?u128 {
            return failure_page.reference_of(self.body);
        }

        /// Whether the operation succeeded.
        /// Status 200 is every answer: a handler's page, not the
        /// framework's failure page, and no error of the handler's.
        pub fn is_ok(self: HttpResponse) bool {
            return self.status_code == 200 and self.failure() == null and
                !self.page_has_error();
        }

        /// A handler's page, not the framework's failure page.
        pub fn expect_ok(self: HttpResponse) !void {
            try std.testing.expectEqual(@as(u16, 200), self.status_code);
            try std.testing.expectEqual(@as(?failure_page.Outcome, null), self.failure());
        }

        /// The framework's failure page for `outcome`, answered 200, as
        /// a navigation gets it: a whole document.
        pub fn expect_failure(self: HttpResponse, outcome: failure_page.Outcome) !void {
            try std.testing.expectEqual(@as(u16, 200), self.status_code);
            try std.testing.expectEqual(@as(?failure_page.Outcome, outcome), self.failure());
            try std.testing.expect(std.mem.startsWith(u8, self.body, "<!DOCTYPE html>"));
        }

        /// The framework's failure notice for `outcome`, answered 200, as
        /// the browser engine's call gets it: one event, no document.
        pub fn expect_failure_notice(
            self: HttpResponse,
            outcome: failure_page.Outcome,
        ) !void {
            try std.testing.expectEqual(@as(u16, 200), self.status_code);
            try std.testing.expectEqual(@as(?failure_page.Outcome, outcome), self.failure());
            try std.testing.expect(std.mem.startsWith(u8, self.body, "event: kissly\ndata: at "));
        }
    };

    /// Read an HTTP response with Content-Length (keep-alive).
    /// For Connection: close responses without a length (an
    /// event stream's answer), use read_close_response instead — it waits for
    /// server_closed. Sidecar sim tests use both.
    pub fn read_response(self: *SimIO, client_index: usize) ?HttpResponse {
        assert(client_index < max_clients);
        const client = &self.clients[client_index];
        if (client.recv_len == 0) return null;
        const data = client.recv_buf[0..client.recv_len];

        // Find end of headers.
        const header_end = std.mem.indexOf(u8, data, "\r\n\r\n") orelse return null;

        // Parse status code from "HTTP/1.1 NNN ...".
        if (data.len < 12) return null;
        if (!std.mem.startsWith(u8, data, "HTTP/1.1 ")) return null;
        const status_code = std.fmt.parseInt(u16, data[9..12], 10) catch return null;

        // Find Content-Length in response headers.
        const headers = data[0 .. header_end + 2];
        const cl_marker = "Content-Length: ";
        const cl_pos = std.mem.indexOf(u8, headers, cl_marker) orelse return null;
        const cl_start = cl_pos + cl_marker.len;
        const cl_end = std.mem.indexOf(u8, headers[cl_start..], "\r\n") orelse return null;
        const content_length = std.fmt.parseInt(
            u32,
            headers[cl_start..][0..cl_end],
            10,
        ) catch return null;

        const body_start = header_end + 4;
        if (data.len < body_start + content_length) return null;

        const body = data[body_start..][0..content_length];

        return .{
            .status_code = status_code,
            .body = body,
            .set_cookie = set_cookie_value(headers),
        };
    }

    /// Read a Connection: close response. Waits until the server
    /// has closed the fd (server_closed = true), then returns the
    /// full body. Used for SSE responses, the failure page's included.
    pub fn read_close_response(self: *SimIO, client_index: usize) ?HttpResponse {
        assert(client_index < max_clients);
        const client = &self.clients[client_index];
        if (!sent_end(client)) return null;
        if (client.recv_len == 0) return null;
        const data = client.recv_buf[0..client.recv_len];

        const header_end = std.mem.indexOf(u8, data, "\r\n\r\n") orelse return null;
        if (data.len < 12) return null;
        if (!std.mem.startsWith(u8, data, "HTTP/1.1 ")) return null;
        const status_code = std.fmt.parseInt(u16, data[9..12], 10) catch return null;

        const body = data[header_end + 4 ..];

        return .{
            .status_code = status_code,
            .body = body,
            .set_cookie = set_cookie_value(data[0 .. header_end + 2]),
        };
    }

    /// Consume the first HTTP response from the client's recv buffer,
    /// shifting any remaining bytes (from pipelined responses) forward.
    pub fn clear_response(self: *SimIO, client_index: usize) void {
        assert(client_index < max_clients);
        const client = &self.clients[client_index];
        if (client.recv_len == 0) return;

        const data = client.recv_buf[0..client.recv_len];
        // Find the end of the first response (headers + body).
        const header_end = std.mem.indexOf(u8, data, "\r\n\r\n") orelse {
            client.recv_len = 0;
            return;
        };
        const headers = data[0 .. header_end + 2];
        const cl_marker = "Content-Length: ";
        const cl_pos = std.mem.indexOf(u8, headers, cl_marker) orelse {
            // No Content-Length — Connection: close response.
            // The entire recv buffer is the response.
            client.recv_len = 0;
            return;
        };
        const cl_start = cl_pos + cl_marker.len;
        const cl_end = std.mem.indexOf(u8, headers[cl_start..], "\r\n") orelse {
            client.recv_len = 0;
            return;
        };
        const content_length = std.fmt.parseInt(u32, headers[cl_start..][0..cl_end], 10) catch {
            client.recv_len = 0;
            return;
        };
        const response_end: u32 = @intCast(header_end + 4 + content_length);
        if (response_end >= client.recv_len) {
            client.recv_len = 0;
            return;
        }
        // Shift remaining bytes forward.
        const remaining: u32 = client.recv_len - response_end;
        stdx.copy_left(
            .exact,
            u8,
            client.recv_buf[0..remaining],
            client.recv_buf[response_end..client.recv_len],
        );
        client.recv_len = remaining;
    }

    // --- IO interface (called by server/connection code) ---

    /// Synchronous non-blocking accept — matches IO.try_accept.
    /// Returns the fd of the first connected-but-not-accepted client
    /// targeting this listen_fd, or null if none pending.
    pub fn set_tcp_options(_: fd_t) void {} // no-op in sim

    pub fn try_accept(self: *SimIO, listen_fd: fd_t) ?fd_t {
        if (self.prng.chance(self.accept_fault_probability)) return null;
        for (&self.clients) |*client| {
            if (client.connected and !client.accepted and
                client.target_listen_fd == listen_fd)
            {
                client.accepted = true;
                return client.fd;
            }
        }
        return null;
    }

    /// The process group of the process on the other end of an
    /// accepted client, as the kernel would give it (`IO.peer_group`):
    /// read from `peer_groups` when a test runs processes of its own;
    /// otherwise a group of its own for each connection the test makes,
    /// the same for a given seed and order of connections; null when
    /// `peer_group_known` is false.
    pub fn peer_group(self: *SimIO, fd: fd_t) ?std.posix.pid_t {
        assert(fd > 0);
        if (!self.peer_group_known) return null;
        for (&self.clients, 0..) |*client, index| {
            if (client.fd != fd) continue;
            assert(client.accepted);
            if (self.peer_groups) |groups| {
                return groups.group_of_client(groups.context, index);
            }
            return self.client_peer_group(index);
        }
        unreachable; // Only an fd `try_accept` returned is asked about.
    }

    /// The pid of the process on the other end of an accepted client,
    /// as the kernel recorded it when it connected (`IO.peer_pid`): read
    /// from `peer_groups` when a test runs processes of its own;
    /// otherwise the number of its group (`client_peer_group`), whose
    /// leader it is, as the process a supervisor started is; null when
    /// `peer_group_known` is false.
    pub fn peer_pid(self: *SimIO, fd: fd_t) ?std.posix.pid_t {
        assert(fd > 0);
        if (!self.peer_group_known) return null;
        for (&self.clients, 0..) |*client, index| {
            if (client.fd != fd) continue;
            assert(client.accepted);
            if (self.peer_groups) |groups| {
                return groups.pid_of_client(groups.context, index);
            }
            return self.client_peer_group(index);
        }
        unreachable; // Only an fd `try_accept` returned is asked about.
    }

    /// What `peer_group` gives for the client's present connection, when
    /// no test's processes say (`peer_groups`).
    pub fn client_peer_group(self: *const SimIO, client_index: usize) std.posix.pid_t {
        assert(client_index < max_clients);
        assert(self.clients[client_index].fd > 0);
        return peer_group_base + self.clients[client_index].fd;
    }

    /// Far from every fd: a group is not mistaken for an fd in a test.
    const peer_group_base: std.posix.pid_t = 40_000;

    pub fn recv(
        self: *SimIO,
        fd: fd_t,
        buffer: []u8,
        completion: *Completion,
        context: *anyopaque,
        callback: *const fn (*anyopaque, i32) void,
    ) void {
        assert(completion.operation == .none);
        assert(buffer.len > 0);
        completion.* = .{
            .fd = fd,
            .operation = .recv,
            .context = context,
            .callback = callback,
            .buffer = buffer,
        };
        self.enqueue(completion);
    }

    pub fn send(
        self: *SimIO,
        fd: fd_t,
        buffer: []const u8,
        completion: *Completion,
        context: *anyopaque,
        callback: *const fn (*anyopaque, i32) void,
    ) void {
        assert(completion.operation == .none);
        assert(buffer.len > 0);
        completion.* = .{
            .fd = fd,
            .operation = .send,
            .context = context,
            .callback = callback,
            .buffer_const = buffer,
        };
        self.enqueue(completion);
    }

    /// Non-blocking send — SimIO equivalent. Returns null on fault
    /// (both send_now_fault and send_fault), forcing fallback to async
    /// where send_fault is properly reported via callback.
    /// Non-blocking send — send ALL available bytes (not partial).
    /// TB's send_now sends as much as the kernel buffer allows.
    /// Partial sends are only simulated in the async path to test
    /// send_callback handling. The fast-path sends everything.
    pub fn send_now(self: *SimIO, fd: fd_t, buffer: []const u8) ?usize {
        assert(buffer.len > 0);
        if (self.prng.chance(self.send_now_fault_probability)) return null;
        if (self.prng.chance(self.send_fault_probability)) return null;
        for (&self.clients) |*client| {
            if (client.fd == fd and client.connected) {
                // Shut down: the kernel refuses (EPIPE), as for the
                // send in `complete`.
                if (sent_end(client)) return null;
                if (client.stalled) return null;
                const max = @min(buffer.len, client.recv_buf.len - client.recv_len);
                if (max == 0) return null;
                stdx.copy_disjoint(
                    .exact,
                    u8,
                    client.recv_buf[client.recv_len..][0..max],
                    buffer[0..max],
                );
                client.recv_len += @intCast(max);
                return max;
            }
        }
        return null;
    }

    /// Shut a socket down, both ways, as the kernel does: what is
    /// pending on it completes, and nothing waits on it any more. A
    /// receive in flight completes with the bytes the peer had sent
    /// before, or with end of file (0); a send in flight, or one
    /// started after, fails (-1, EPIPE), a stalled one included. Both
    /// at their next turn in `run_for_ns`: io_uring wakes an operation
    /// waiting on a socket when it is shut down, and kqueue reports its
    /// event (end of file). The fd stays open until `close`.
    ///
    /// Shut down on the sending side only (a refusal's,
    /// `connection_refusal.zig`), the client reads to the end and nothing
    /// else changes: what it sends is received on.
    pub fn shutdown(self: *SimIO, fd: fd_t, how: std.posix.ShutdownHow) void {
        assert(fd > 0);
        for (&self.clients) |*client| {
            if (client.fd != fd) continue;
            switch (how) {
                // `connection.zig` and `message_bus.zig` end a
                // connection both ways.
                .both => client.server_closed = true,
                .send => client.server_sent_end = true,
                .recv => unreachable,
            }
        }
    }

    /// Close an fd, as io_uring's kernel does. With no operation on it
    /// in flight, the socket is closed and the peer sees it. With one,
    /// the operation holds the socket open past the close of its fd: it
    /// is not cancelled and not completed, the peer sees no close, and
    /// it completes later as on an open socket (when the peer sends or
    /// goes away), into a completion its owner may have reused. (On
    /// kqueue the close drops its event instead, and it never
    /// completes.) So the server never closes an fd with an operation
    /// on it: it shuts the socket down and waits for every completion
    /// first (`connection.zig`, `terminate`), and a completion that came
    /// back after a close would fail the callbacks' assertions. Only a
    /// server's teardown (`Server.deinit`) closes with operations in
    /// flight, and nothing runs after it.
    pub fn close(self: *SimIO, fd: fd_t) void {
        assert(fd > 0);
        if (self.pending_on(fd) > 0) return;
        for (&self.clients) |*client| {
            if (client.fd == fd) {
                if (client.send_pos < client.send_len) client.reset = true;
                client.server_closed = true;
            }
        }
    }

    /// The operations in flight on `fd`: for tests that check that a
    /// connection's every completion came back.
    pub fn pending_on(self: *const SimIO, fd: fd_t) u32 {
        var count: u32 = 0;
        for (&self.pending) |*p| {
            if (p.active and p.completion.fd == fd) count += 1;
        }
        return count;
    }

    /// TB pattern: advance tick, then process all completions where
    /// ready_at <= current_tick. Callbacks may submit new IO with
    /// ready_at = current_tick + 1 — those are NOT ready this tick.
    /// Loop terminates naturally because nothing new is ready.
    /// Same mechanism as TB's packet_simulator: packets have ready_at
    /// timestamps, step() only delivers packets where ready_at <= now.
    pub fn run_for_ns(self: *SimIO, _: u64) void {
        self.current_tick += 1;

        while (true) {
            var to_process: [max_pending]*Completion = undefined;
            var count: u32 = 0;
            for (&self.pending) |*p| {
                if (!p.active) continue;
                if (p.ready_at > self.current_tick) continue; // not ready yet
                to_process[count] = p.completion;
                p.active = false;
                count += 1;
            }
            self.pending_count -= count;

            if (count == 0) break;

            for (to_process[0..count]) |completion| {
                self.complete(completion);
            }
        }
    }

    fn enqueue(self: *SimIO, completion: *Completion) void {
        for (&self.pending) |*p| {
            if (p.active and p.completion == completion) return;
        }
        for (&self.pending) |*p| {
            if (!p.active) {
                p.* = .{
                    .completion = completion,
                    .active = true,
                    .ready_at = self.current_tick + 1,
                };
                self.pending_count += 1;
                return;
            }
        }
        unreachable;
    }

    fn complete(self: *SimIO, completion: *Completion) void {
        const op = completion.operation;
        assert(op != .none);
        completion.operation = .none;

        switch (op) {
            .recv => {
                if (self.fault(.recv)) {
                    completion.callback(completion.context, -1);
                    return;
                }
                for (&self.clients) |*client| {
                    if (client.connected and client.fd == completion.fd) {
                        const remaining = client.send_len - client.send_pos;
                        // After shutdown: the bytes the peer had sent,
                        // then end of file (0), never a wait (`shutdown`).
                        // This unblocks `terminate_join` and `close_join`.
                        // Or the client ended its side.
                        if ((client.server_closed or client.send_ended) and remaining == 0) {
                            completion.callback(completion.context, 0);
                            return;
                        }
                        if (remaining == 0) {
                            completion.operation = .recv;
                            self.enqueue(completion);
                            return;
                        }
                        const buf = completion.buffer.?;
                        const max_n = @min(remaining, @as(u32, @intCast(buf.len)));
                        const n = if (self.recv_whole)
                            max_n
                        else
                            self.prng.range_inclusive(u32, 1, max_n);
                        stdx.copy_disjoint(
                            .exact,
                            u8,
                            buf[0..n],
                            client.send_buf[client.send_pos..][0..n],
                        );
                        client.send_pos += n;
                        completion.callback(completion.context, @intCast(n));
                        return;
                    }
                }
                completion.callback(completion.context, -1);
            },
            .send => {
                if (self.fault(.send)) {
                    completion.callback(completion.context, -1);
                    return;
                }
                for (&self.clients) |*client| {
                    if (client.connected and client.fd == completion.fd) {
                        // Shut down: the send fails (EPIPE), whether it
                        // waited or not (`shutdown`).
                        if (sent_end(client)) {
                            completion.callback(completion.context, -1);
                            return;
                        }
                        // Not read: the send waits, as a socket's
                        // whose peer's window is shut.
                        if (client.stalled) {
                            completion.operation = .send;
                            self.enqueue(completion);
                            return;
                        }
                        const buf = completion.buffer_const.?;
                        // What the client has not read yet fills its
                        // side: the send takes what room there is, and
                        // waits when there is none, as a socket's whose
                        // peer's window is full (a file larger than the
                        // client's buffer, `sim_sidecar_files.zig`).
                        const room: u32 = @intCast(client.recv_buf.len - client.recv_len);
                        if (room == 0) {
                            completion.operation = .send;
                            self.enqueue(completion);
                            return;
                        }
                        const total: u32 = @min(@as(u32, @intCast(buf.len)), room);
                        const n = self.prng.range_inclusive(u32, 1, total);
                        assert(client.recv_len + n <= client.recv_buf.len);
                        stdx.copy_disjoint(
                            .exact,
                            u8,
                            client.recv_buf[client.recv_len..][0..n],
                            buf[0..n],
                        );
                        client.recv_len += n;
                        completion.callback(completion.context, @intCast(n));
                        return;
                    }
                }
                completion.callback(completion.context, -1);
            },
            .none => unreachable,
        }
    }

    fn fault(self: *SimIO, op: Completion.Op) bool {
        const probability = switch (op) {
            .recv => self.recv_fault_probability,
            .send => self.send_fault_probability,
            .none => unreachable,
        };
        return self.prng.chance(probability);
    }
};

// --- Helpers used by SimIO methods ---

pub const test_key: *const [auth.key_length]u8 = "tiger-web-test-key-0123456789ab!";

/// The time the cookies of the tests are stamped with: the simulated
/// clock's start (`TimeSim`'s epoch), in milliseconds. A cookie of a
/// signed-in user stamped then is valid for 30 days of simulated time.
pub const cookie_issued_ms: i64 = 1_700_000_000 * std.time.ms_per_s;

/// The event of an answer of one html item, `page`, by the server of
/// `build`: written into `buf`, for what an engine's client is sent.
pub fn page_event(buf: []u8, build: u128, page: []const u8) []const u8 {
    const items = [_]kissly.Item{.{ .kind = .html, .bytes = page }};
    const stamp: kissly.Stamp = .{ .build = build, .sum = kissly.sum(&items) };
    return buf[0..kissly.event_write(buf, stamp, &items)];
}

/// Write "Cookie: <name>=<signed_value>\r\n" into buf. Returns bytes written.
pub fn write_cookie_header(cookie: SimIO.RequestCookie, buf: []u8) usize {
    var cookie_buf: [auth.cookie_value_max]u8 = undefined;
    const value: []const u8 = switch (cookie) {
        .none => return 0,
        .raw => |raw| raw,
        .signed => |identity| auth.sign_cookie(&cookie_buf, identity, test_key),
    };
    const prefix = "Cookie: " ++ auth.cookie_name ++ "=";
    stdx.copy_disjoint(.exact, u8, buf[0..prefix.len], prefix);
    stdx.copy_disjoint(.exact, u8, buf[prefix.len..][0..value.len], value);
    const crlf = "\r\n";
    stdx.copy_disjoint(.exact, u8, buf[prefix.len + value.len ..][0..crlf.len], crlf);
    return prefix.len + value.len + crlf.len;
}

/// The `__Host-tiger_id` value a response's headers set, or null.
fn set_cookie_value(headers: []const u8) ?[]const u8 {
    const marker = "\r\nSet-Cookie: " ++ auth.cookie_name ++ "=";
    assert(std.mem.indexOf(u8, headers, marker) ==
        std.mem.lastIndexOf(u8, headers, marker)); // At most one.
    const start = (std.mem.indexOf(u8, headers, marker) orelse return null) + marker.len;
    const end = std.mem.indexOfScalarPos(u8, headers, start, ';') orelse return null;
    return headers[start..end];
}

/// Format a u32 as a decimal string into buf. Returns the written slice.
pub fn format_u32(buf: *[10]u8, val: u32) []const u8 {
    if (val == 0) {
        buf[0] = '0';
        return buf[0..1];
    }
    var v = val;
    var pos: usize = 10;
    while (v > 0) {
        pos -= 1;
        buf[pos] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
    }
    return buf[pos..10];
}

/// A frame as a sidecar sends it over its control socket (READY):
/// `[len: u32 BE][crc: u32 LE][payload]`, the CRC over the length in
/// little endian and the payload (`shm_layout.crc_frame`, the TS
/// sidecar's `shm_layout.crcFrame`). The wire length stays big endian:
/// only the CRC pre-image is little endian. Returns the bytes written.
/// Shared by the simulations that play a sidecar.
pub fn build_wire_frame_into(buf: []u8, payload: []const u8) usize {
    const len: u32 = @intCast(payload.len);
    const total = 8 + payload.len;
    assert(total <= buf.len);

    std.mem.writeInt(u32, buf[0..4], len, .big);
    stdx.copy_disjoint(.exact, u8, buf[8..][0..payload.len], payload);

    var len_le_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_le_bytes, len, .little);
    var crc = std.hash.crc.Crc32.init();
    crc.update(&len_le_bytes);
    crc.update(buf[8..][0..payload.len]);
    std.mem.writeInt(u32, buf[4..8], crc.final(), .little);

    return total;
}

pub fn build_wire_frame(buf: []u8, payload: []const u8) []const u8 {
    const total = build_wire_frame_into(buf, payload);
    return buf[0..total];
}
