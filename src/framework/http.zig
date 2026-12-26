const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const auth = @import("auth.zig");

/// Maximum HTTP header size: the request line, the header lines and
/// the blank line that ends them. Requests with longer headers are
/// rejected, however their bytes arrive (`parse_request`).
pub const max_header_size = 8192;

/// The default of a project's request body limit: the most bytes of an
/// HTTP request's body the server reads. A project's own limit is the
/// binding's `request_body_max` (`src/app.zig`), which every use in the
/// framework takes as a parameter; this is only its default.
pub const body_max = 4096;

/// The range of a project's request body limit. The binding asserts its
/// limit is in it and the CLI refuses a `body_max` in `.tigerweb`
/// outside it; the reasoning is beside the binding's assertions.
pub const body_max_floor = 1024;
pub const body_max_ceiling = std.math.maxInt(u16);

/// The order of dispatch a call from the browser's engine states, in
/// its `Kissly-Request` header (protocol 20): the page that called (a
/// random id the engine gives each page it loads, never zero) and the
/// call's place among that page's calls, counted from 1. Both zero
/// when there is none: a navigation, a form, a request of any other
/// client, and a request whose header states order 0 (the engine's own
/// stream of a page and each reopening of it: not calls,
/// `docs/plans/client-travel.md` section 5); and for what no browser
/// asked, a worker's submitted operation, a cron's run and a live page
/// rendered again (`Server.operation_context`).
///
/// The server only carries it: every CALL of the operation gives it to
/// the handlers as `ctx.dispatch` (`protocol.OperationContext`), and it
/// is not logged. What the engine does with it is
/// `docs/plans/client-travel.md`'s.
pub const Dispatch = struct {
    page: u128,
    order: u32,

    pub const none: Dispatch = .{ .page = 0, .order = 0 };

    /// Zero both or neither.
    pub fn valid(dispatch: Dispatch) bool {
        return (dispatch.page == 0) == (dispatch.order == 0);
    }
};

/// The header that carries a call's `Dispatch`: `<page> <order>`, the
/// page as 32 lowercase hexadecimal digits, never all zeros, the order
/// in decimal from 1 to `maxInt(u32)` with no leading zero, one space
/// between. The order `0`, that one digit alone, is the engine's
/// request that is not a call (its page's stream, a reopening of it):
/// accepted, and `Dispatch.none`. Anything else, and the header sent
/// twice, makes the request invalid HTTP: the engine writes it one way,
/// so another is no request of the engine's.
pub const dispatch_header_name = "Kissly-Request";

/// The build a page of the engine was made with, which a call states
/// beside `Kissly-Request`: 32 lowercase hexadecimal digits, the digest
/// of the engine's file (`docs/plans/client-travel.md`, section 6). The
/// server answers a call whose build is not its own, or absent or of
/// another shape, with the notice that the page is out of date, before
/// any route runs. Sent twice, the request is invalid HTTP.
pub const build_header_name = "Kissly-Build";

/// The engine asks for a live operation's stream by name: this header
/// with the value `1` (section 5). Any other value is no stream; sent
/// twice, the request is invalid HTTP.
pub const stream_header_name = "Kissly-Stream";

comptime {
    // Read beside Content-Length and Sec-Fetch-Site (`parse_request`).
    assert(dispatch_header_name.len == 14);
    assert(build_header_name.len == 12);
    assert(stream_header_name.len == 13);
}

/// A request of the browser's engine: it carried `Kissly-Request`
/// (`docs/plans/client-travel.md`, sections 5 and 6). Its answer is the
/// engine's (one `kissly` event, or a stream of them), never a document.
pub const EngineRequest = struct {
    /// The page that asked, never zero: a stream's key is (visitor,
    /// page, operation).
    page: u128,
    /// Its place among the page's calls; zero for the page's own stream
    /// and each reopening of it, which are not calls.
    order: u32,
    /// The build it states (`build_header_name`), or null when it states
    /// none or one of another shape.
    build: ?u128,
    /// It asks for a live operation's stream (`stream_header_name`).
    stream: bool,

    /// The order of dispatch it gives the CALLs of its operation.
    pub fn dispatch(request: EngineRequest) Dispatch {
        assert(request.page != 0);
        if (request.order == 0) return Dispatch.none;
        return .{ .page = request.page, .order = request.order };
    }
};

/// A connection's receive buffer: a request's headers and its body, held
/// whole at once.
pub fn recv_buf_size(comptime request_body_max: u32) u32 {
    comptime assert(request_body_max >= body_max_floor);
    comptime assert(request_body_max <= body_max_ceiling);
    return max_header_size + request_body_max;
}

/// The shortest request the parser reads whole: the shortest method, the
/// shortest path, and no header. What bounds how many requests one
/// receive buffer can hold (`requests_per_buffer_max`).
pub const request_size_min = "GET / HTTP/1.1\r\n\r\n".len;

/// The most whole requests a connection's receive buffer holds at once:
/// a client that writes many short ones together. The server's drain
/// after a dispatch is bounded by it (`Server.drain_passes_max`).
pub fn requests_per_buffer_max(comptime request_body_max: u32) u32 {
    return recv_buf_size(request_body_max) / request_size_min;
}

/// Maximum send buffer: HTTP response headers + body.
/// Sized for paginated list responses (the shop's list_max=15 worst-case
/// product cards; 18 before escaping's growth was counted as 6, not 5).
/// Benchmarked: 256KB→64KB = +38% throughput, -60% memory at 128 connections.
/// 32KB was 9% faster but halves list_max to 9 — not worth the tradeoff.
/// See docs/internal/decision-send-buffer-size.md.
pub const send_buf_max = 64 * 1024;

/// A large response buffer: what a response whose page is over a
/// connection's own send buffer (`send_buf_max`) borrows from the pool
/// the server allocates at startup (`response_pool.zig`, how many in
/// `constants.response_large_buffers_max`).
///
/// What it bounds: the bytes of one HTTP response, headers and page,
/// of a sidecar's handler. The most page each kind of response carries
/// is `http_response.page_max`: 130,560 for a full page (its header
/// reserve holds the engine's policy); the engine's event carries less
/// with line breaks (`http_response.engine_event_size`).
/// A sidecar's page is held to the smallest of every form's,
/// `http_response.answer_page_max` (130,320).
///
/// Why 128 KiB: twice a connection's own. A sidecar's handle answer is
/// 256 KiB at most (`Server.handle_answer_max`, 262,134 bytes),
/// shared by its status, writes, dispatches and page; a page of half
/// of it leaves the other half to the writes. Larger pages fill a
/// response the client waits on whole: paginate (`list_max`).
///
/// Why a connection keeps 64 KiB and does not grow to this: 64 KiB was
/// measured against 256 and 32 at 128 connections (66,212 req/s and
/// 17 MB, against 47,904 req/s and 42 MB at 256 KiB): a connection's
/// buffers stay in L2. Only a response that needs more borrows more.
///
/// What a page over it gets: its handle answer is refused whole when
/// the server reads it (`server.zig`, `page_fits_response`), and the
/// sidecar refuses it at the render (`answer.ts`). A native handler
/// never borrows: its page is rendered straight into the connection's
/// own buffer and bounded by the project at compile time.
pub const response_large_max = 128 * 1024;

comptime {
    assert(response_large_max == 2 * send_buf_max);
}

pub const ParseResult = union(enum) {
    /// Not enough bytes to parse a complete request.
    incomplete,
    /// Malformed HTTP — connection should be closed.
    invalid,
    /// A request, well formed as far as it was read, over a limit of the
    /// server's: it is answered that it is too large, and nothing after
    /// it on its connection is a request (`connection_refusal.zig`).
    too_large: TooLarge,
    /// A complete HTTP request was parsed.
    complete: struct {
        method: Method,
        /// The request line's method was HEAD (`method` is `.get`): its
        /// answer is a GET's headers and no body. Only a file's request
        /// is answered so; any other HEAD is told its address is
        /// unmapped, with no body (`server_files.zig`).
        head: bool,
        /// Raw path from the request line (points into buf). Includes leading /.
        path: []const u8,
        /// Body bytes (points into buf). Empty for GET/DELETE.
        body: []const u8,
        /// Total bytes consumed from the buffer.
        total_len: u32,
        /// Whether the client wants to keep the connection alive.
        /// HTTP/1.1 defaults to true, HTTP/1.0 defaults to false.
        keep_alive: bool,
        /// The request line says HTTP/1.0: no chunked response, so no
        /// stream (`Server.try_dispatch`).
        http_1_0: bool,
        /// The identity cookie's value (`auth.cookie_name`, its name
        /// compared whole), or null: absent, empty, or sent more than
        /// once (`cookie_pairs_scan`). Points into buf — valid only
        /// while buf is live.
        identity_cookie: ?[]const u8,
        /// The order of dispatch its `Kissly-Request` header states, or
        /// `Dispatch.none` without one (`dispatch_parse`).
        dispatch: Dispatch,
        /// The engine's request, when it carried `Kissly-Request`; null
        /// otherwise.
        engine: ?EngineRequest,
        /// The headers that say where a request comes from, for the
        /// cross-site refusal (`cross_site.zig`).
        cross_site: CrossSiteHeaders,
    },
};

/// A request over a limit of the server's, as its refusal needs it.
pub const TooLarge = struct {
    limit: Limit,
    /// The bytes its body is stated to be, `maxInt(u32)` for that or
    /// more; zero for the other limits, whose request was not read to
    /// its end.
    body_len: u32,
    /// Its method is HEAD: its answer has no body.
    head: bool,
    /// Whether it carried `Kissly-Request`; null when its headers were
    /// not read to their end and had not shown it.
    engine: ?bool,

    pub const Limit = enum {
        /// `max_header_size`, most of it the request line's.
        address,
        /// `max_header_size`, most of it the headers'.
        headers,
        /// The project's request body limit.
        body,
    };
};

/// What `parse_request` read of a complete request.
pub const Parsed = @FieldType(ParseResult, "complete");

/// Which client sent a request, by what it asks to be answered with:
/// exactly one. Decided once, where the request is parsed
/// (`Client.of`), from its headers and from whether the project's
/// pages use the browser's engine.
pub const Client = union(enum) {
    /// A browser's navigation, or anything that names no client: a
    /// whole document.
    navigation,
    /// The engine's call (`Kissly-Request`, no `Kissly-Stream`): one
    /// `kissly` event.
    engine_call: EngineRequest,
    /// The engine asks for a live operation's stream (`Kissly-Stream`):
    /// a stream of `kissly` events where one can be given, else a
    /// call's answer.
    engine_stream: EngineRequest,

    /// With an engine, a request that carries `Kissly-Request` is the
    /// engine's; without one, `Kissly-Request` gives only the order of
    /// dispatch (`Request.dispatch`), and every request is a navigation.
    pub fn of(parsed: *const Parsed, comptime engine_built: bool) Client {
        if (engine_built) {
            if (parsed.engine) |request| {
                return if (request.stream)
                    .{ .engine_stream = request }
                else
                    .{ .engine_call = request };
            }
        }
        return .navigation;
    }

    /// The engine's request, or null for a client that is not the
    /// engine.
    pub fn engine(client: Client) ?EngineRequest {
        return switch (client) {
            .navigation => null,
            .engine_call, .engine_stream => |request| request,
        };
    }
};

/// A complete request as its connection holds it, from the moment it is
/// read until its answer is sent (a stream's: for the stream's life).
/// Parsed once (`Request.of`); nothing reads the receive buffer for it
/// again. Its slices point into the connection's receive buffer, which
/// does not move while the request is held.
pub const Request = struct {
    method: Method,
    /// A HEAD (`Parsed.head`): a GET whose answer is its headers.
    head: bool,
    path: []const u8,
    body: []const u8,
    /// HTTP/1.0: no chunked response, so no stream.
    http_1_0: bool,
    /// What the request asks of its connection after the answer: closed
    /// (`Connection: close`, or HTTP/1.0 without `Connection:
    /// keep-alive`) or kept. The connection decides, with the
    /// response's own wish (`ConnectionType.set_response`).
    close: bool,
    identity_cookie: ?[]const u8,
    cross_site: CrossSiteHeaders,
    /// The order of dispatch its `Kissly-Request` states, with or
    /// without an engine; `Dispatch.none` without the header.
    dispatch: Dispatch,
    client: Client,

    pub fn of(parsed: *const Parsed, comptime engine_built: bool) Request {
        assert(parsed.total_len > 0);
        // The parser's: a path, never another form of target.
        assert(parsed.path.len > 0);
        assert(parsed.path[0] == '/');
        return .{
            .method = parsed.method,
            .head = parsed.head,
            .path = parsed.path,
            .body = parsed.body,
            .http_1_0 = parsed.http_1_0,
            .close = !parsed.keep_alive,
            .identity_cookie = parsed.identity_cookie,
            .cross_site = parsed.cross_site,
            .dispatch = parsed.dispatch,
            .client = Client.of(parsed, engine_built),
        };
    }

    /// Whether the request asks for a stream that cannot be one: the
    /// engine's, over HTTP/1.0, which has no chunked response. It is
    /// answered once, as a call is, and its answer tells the engine
    /// when to ask again (`sse.encode_headers`): the engine opens a
    /// stream that ended again, so without the wait it would ask in a
    /// loop.
    pub fn polls(request: *const Request) bool {
        return request.http_1_0 and request.client == .engine_stream;
    }
};

/// A header the server reads for one decision and that a request may
/// not send twice: absent, sent once (its value, spaces and tabs around
/// it trimmed, pointing into the buffer), or sent more than once (no
/// value: which one counts would be a guess).
pub const HeaderValue = union(enum) {
    absent,
    one: []const u8,
    repeated,

    fn add(header: *HeaderValue, value: []const u8) void {
        header.* = switch (header.*) {
            .absent => .{ .one = value },
            .one, .repeated => .repeated,
        };
    }
};

/// The three headers `cross_site.decide` is given. Each is kept as it
/// was sent, at most `max_header_size` bytes as every header is; the
/// bounds a decision holds them to are `cross_site.zig`'s.
pub const CrossSiteHeaders = struct {
    sec_fetch_site: HeaderValue,
    origin: HeaderValue,
    host: HeaderValue,
};

/// No byte of a request target is a control or a space.
fn target_bytes_valid(target: []const u8) bool {
    for (target) |byte| {
        if (byte < 0x21) return false;
        if (byte == 0x7f) return false;
    }
    return true;
}

/// A header line (without its CR LF) is a name, a colon and a value
/// (RFC 9110, 5.1 and 5.5): the name a token, not empty; the value no
/// control byte but a tab (no lone CR, LF or NUL among them), and any
/// byte of 0x80 or over (obs-text, opaque to every reader).
fn header_line_valid(line: []const u8) bool {
    assert(line.len > 0);
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return false;
    if (colon == 0) return false;
    for (line[0..colon]) |byte| {
        if (!token_bytes[byte]) return false;
    }
    for (line[colon + 1 ..]) |byte| {
        if (byte == 0x7f) return false;
        if (byte < 0x20 and byte != '\t') return false;
    }
    return true;
}

/// The bytes of a token, a header's name (RFC 9110, 5.6.2): `tchar`,
/// made here from the RFC's list, not typed as a table.
const token_bytes: [256]bool = table: {
    var table = [_]bool{false} ** 256;
    for ("!#$%&'*+-.^_`|~") |byte| table[byte] = true;
    for ('0'..'9' + 1) |byte| table[byte] = true;
    for ('a'..'z' + 1) |byte| table[byte] = true;
    for ('A'..'Z' + 1) |byte| table[byte] = true;
    break :table table;
};

comptime {
    var count: u32 = 0;
    for (token_bytes) |token| count += @intFromBool(token);
    // 15 symbols, 10 digits, 26 letters of each case.
    assert(count == 15 + 10 + 26 + 26);
    for (" \t:\"(),/;<=>?@[\\]{}\x7f\x80\xff") |byte| assert(!token_bytes[byte]);
}

/// What the `Connection` lines of a request say of its connection: each
/// line a list of tokens, a comma between two, whitespace around each,
/// empty ones allowed (RFC 9110, 7.6.1 and 5.6.1); case does not count,
/// and every line is read. `close` anywhere closes it, whatever else is
/// said; a whole value compared once kept `close ` (a space after it),
/// `TE, close` and a second line's `keep-alive` alive.
const ConnectionOptions = struct {
    close: bool,
    keep_alive: bool,

    /// One line's value. Bounded by its bytes: one token per comma.
    fn add(options: *ConnectionOptions, value: []const u8) void {
        assert(value.len < max_header_size);
        var tokens = std.mem.splitScalar(u8, value, ',');
        while (tokens.next()) |token_untrimmed| {
            const token = std.mem.trim(u8, token_untrimmed, " \t");
            if (ascii_eql_ignore_case(token, "close")) options.close = true;
            if (ascii_eql_ignore_case(token, "keep-alive")) options.keep_alive = true;
        }
    }
};

/// A `Content-Length` value: one to ten decimal digits that are a u32.
/// Null for anything else.
fn content_length_parse(value: []const u8) ?u32 {
    if (value.len == 0) return null;
    if (value.len > 10) return null;
    var length: u64 = 0;
    for (value) |byte| {
        if (byte < '0') return null;
        if (byte > '9') return null;
        length = length * 10 + (byte - '0');
    }
    if (length > std.math.maxInt(u32)) return null;
    return @intCast(length);
}

/// For a value `content_length_parse` gave null: `maxInt(u32)` when it
/// is digits only and a number past a u32, however long, which is a body
/// too large and not a malformed request. Null for anything else, a
/// small number written with more than ten digits included.
fn content_length_huge(value: []const u8) ?u32 {
    assert(content_length_parse(value) == null);
    for (value) |byte| {
        if (byte < '0') return null;
        if (byte > '9') return null;
    }
    const digits = std.mem.trimLeft(u8, value, "0");
    if (digits.len < 10) return null;
    if (digits.len == 10 and content_length_parse(digits) != null) return null;
    return std.math.maxInt(u32);
}

/// Whether a request whose headers did not end in the first
/// `max_header_size` bytes, `window`, is one that is too large: every
/// line in the window is what a request's is, by the rules
/// `parse_request` holds it to, the last as far as it goes. Anything
/// else is malformed, whatever its size.
fn headers_too_large(window: []const u8) ParseResult {
    assert(window.len == max_header_size);
    assert(find_header_end(window) == null);
    const line_end = std.mem.indexOf(u8, window, "\r\n");
    const line = window[0 .. line_end orelse window.len];

    const method_end = std.mem.indexOfScalar(u8, line, ' ') orelse return .invalid;
    const head = std.mem.eql(u8, line[0..method_end], "HEAD");
    if (!head and parse_method(line[0..method_end]) == null) return .invalid;
    const after_method = line[method_end + 1 ..];
    const path_end = std.mem.indexOfScalar(u8, after_method, ' ');
    const path = after_method[0 .. path_end orelse after_method.len];
    if (path.len == 0) return .invalid;
    if (path[0] != '/') return .invalid;
    if (!target_bytes_valid(path)) return .invalid;

    var too_large: TooLarge = .{
        .limit = if (line.len > max_header_size / 2) .address else .headers,
        .body_len = 0,
        .head = head,
        .engine = null,
    };
    if (line_end == null) {
        assert(too_large.limit == .address);
        // Cut by the limit in its version, its CR included, at most.
        const version_start = if (path_end) |end| after_method[end + 1 ..] else "";
        if (!std.mem.startsWith(u8, "HTTP/1.1\r", version_start) and
            !std.mem.startsWith(u8, "HTTP/1.0\r", version_start)) return .invalid;
        return .{ .too_large = too_large };
    }
    const version = after_method[(path_end orelse return .invalid) + 1 ..];
    if (!std.mem.eql(u8, version, "HTTP/1.0") and !std.mem.eql(u8, version, "HTTP/1.1")) {
        return .invalid;
    }
    // Bounded by the window: each pass takes a line of it.
    var rest = window[line_end.? + 2 ..];
    while (std.mem.indexOf(u8, rest, "\r\n")) |header_end| {
        const header = rest[0..header_end];
        assert(header.len > 0); // Else the headers ended in the window.
        rest = rest[header_end + 2 ..];
        if (!header_line_valid(header)) return .invalid;
        const name = header[0..std.mem.indexOfScalar(u8, header, ':').?];
        if (ascii_eql_ignore_case(name, "Transfer-Encoding")) return .invalid;
        if (ascii_eql_ignore_case(name, dispatch_header_name)) too_large.engine = true;
    }
    return .{ .too_large = too_large };
}

pub const Method = enum {
    get,
    put,
    post,
    delete,
};

/// Parse an HTTP/1.1 request from a buffer. The buffer may contain a partial
/// request (returns .incomplete), a malformed one (returns .invalid) or one
/// over a limit (returns .too_large).
///
/// `request_body_max` is the project's request body limit: a request
/// whose Content-Length is over it is too large, told as soon as its
/// headers are whole.
///
/// Only extracts what we need: method, path, Content-Length, and body.
/// All other headers are ignored.
pub fn parse_request(buf: []const u8, request_body_max: u32) ParseResult {
    assert(request_body_max >= body_max_floor);
    assert(request_body_max <= body_max_ceiling);
    // Find end of headers. Only the first `max_header_size` bytes can
    // hold it: headers that end past them are too long, whether their
    // end arrived in the same read as the bytes before it or later.
    const header_window = buf[0..@min(buf.len, max_header_size)];
    const header_end = find_header_end(header_window) orelse {
        // No \r\n\r\n within the limit.
        if (buf.len >= max_header_size) return headers_too_large(header_window);
        return .incomplete;
    };
    assert(header_end + 4 <= max_header_size);

    // Include the trailing \r\n before the blank line so header lines
    // are properly terminated for parsing.
    const headers = buf[0 .. header_end + 2];

    // Parse request line: "METHOD /path HTTP/1.1\r\n"
    const request_line_end = std.mem.indexOf(u8, headers, "\r\n") orelse return .invalid;
    const request_line = headers[0..request_line_end];

    // Extract method.
    const method_end = std.mem.indexOf(u8, request_line, " ") orelse return .invalid;
    // A HEAD is read as a GET that wants no body (`head`): the server
    // answers one only for a file it serves (`server_files.zig`).
    const head = std.mem.eql(u8, request_line[0..method_end], "HEAD");
    const method: Method = if (head)
        .get
    else
        parse_method(request_line[0..method_end]) orelse return .invalid;

    // Extract path (between first and second space).
    const after_method = request_line[method_end + 1 ..];
    const path_end = std.mem.indexOf(u8, after_method, " ") orelse return .invalid;
    const raw_path = after_method[0..path_end];
    if (raw_path.len == 0) return .invalid;
    // Origin-form only: the target is a path, and begins with `/`. The
    // other forms a request line may carry are refused as any malformed
    // request is (nothing answered, the connection closed): `*` (of
    // OPTIONS, a method this server has not), absolute-form
    // (`http://host/path`, sent to proxies) and authority-form
    // (`host:port`, of CONNECT). This is the one place the property is
    // established: everything past the parser (the route matcher, the
    // CALLs' arguments) asserts it, and one request without it stopped
    // the server.
    if (raw_path[0] != '/') return .invalid;
    // And it holds no control: no byte under 0x21 (NUL, a tab, a
    // lone CR or LF; a space ends it) and no DEL. A proxy and this
    // server could read a line with one as two different requests;
    // neither is given the chance. A byte of 0x80 or over is let
    // through, though RFC 9112 has none in a target: it is opaque to
    // every reader of the line, clients that do not percent-encode
    // send it, and the query reader already has its rule for it
    // (`query_string.zig`: such a query is the sidecar's to read).
    if (!target_bytes_valid(raw_path)) return .invalid;

    // The version, exactly: the rest of the line is `HTTP/1.0` or
    // `HTTP/1.1`. Anything else was once read as HTTP/1.1, so a line
    // with a second space (`GET /a b HTTP/1.1`) gave the path `/a`, and
    // a line with no version was a request shorter than
    // `request_size_min`, which bounds the server's drain.
    const version_str = after_method[path_end + 1 ..];
    const is_http10 = std.mem.eql(u8, version_str, "HTTP/1.0");
    if (!is_http10 and !std.mem.eql(u8, version_str, "HTTP/1.1")) return .invalid;

    // Single-pass header walk. Earlier shape ran a full
    // `find_header_value` scan per header read, each restarting from
    // the top of the headers and per-line indexOf("\r\n") +
    // indexOf(":") + ascii compare. Profile attributed ~26% of native
    // tick time to parse_request, ~17% specifically to
    // find_header_value. Walk once, dispatch per line by
    // length-then-name, capture every value read in the same pass.
    var connection: ConnectionOptions = .{ .close = false, .keep_alive = false };
    var content_length_value: ?[]const u8 = null;
    var identity_cookie_found: HeaderValue = .absent;
    var dispatch_value: HeaderValue = .absent;
    var build_value: HeaderValue = .absent;
    var stream_value: HeaderValue = .absent;
    var cross_site: CrossSiteHeaders = .{
        .sec_fetch_site = .absent,
        .origin = .absent,
        .host = .absent,
    };
    {
        var pos: usize = request_line_end + 2;
        while (pos < headers.len) {
            const rest = headers[pos..];
            const line_end = std.mem.indexOf(u8, rest, "\r\n") orelse break;
            if (line_end == 0) break; // empty line — defensive; trailing \r\n
            const line = rest[0..line_end];
            pos += line_end + 2;

            // A header line is `name: value`, on one line: a token for a
            // name, then the colon. A line with no colon, a name that is
            // not a token (a space in or after it, `Content-Length : 5`,
            // a folded line), and a control byte but a tab in its value
            // (a lone CR, LF or NUL) are refused (RFC 9112, 5.1 and 2.2;
            // RFC 9110, 5.5): each is a line another reader of the same
            // bytes may take another way, and a body's length must not
            // be one of those.
            if (!header_line_valid(line)) return .invalid;
            const colon = std.mem.indexOfScalar(u8, line, ':').?;
            const hdr_name = line[0..colon];
            var val = line[colon + 1 ..];
            while (val.len > 0 and val[0] == ' ') val = val[1..];

            // Length-first dispatch: ascii compare runs only when the
            // length matches a header we care about. Skips the vast
            // majority of header lines (Host, User-Agent, Accept, etc.)
            // after a single integer comparison.
            switch (hdr_name.len) {
                4 => {
                    if (ascii_eql_ignore_case(hdr_name, "Host")) {
                        cross_site.host.add(std.mem.trim(u8, val, " \t"));
                    }
                },
                10 => {
                    if (ascii_eql_ignore_case(hdr_name, "Connection")) connection.add(val);
                },
                6 => {
                    // Every Cookie line is read: our name in two of
                    // them is our name twice.
                    if (ascii_eql_ignore_case(hdr_name, "Cookie")) {
                        cookie_pairs_scan(val, &identity_cookie_found);
                    } else if (ascii_eql_ignore_case(hdr_name, "Origin")) {
                        cross_site.origin.add(std.mem.trim(u8, val, " \t"));
                    }
                },
                14 => {
                    if (ascii_eql_ignore_case(hdr_name, "Content-Length")) {
                        // Sent twice it must say the same both times,
                        // or which one is the body's length is a guess.
                        const stated = std.mem.trim(u8, val, " \t");
                        if (content_length_value) |first| {
                            if (!std.mem.eql(u8, first, stated)) return .invalid;
                        }
                        content_length_value = stated;
                    } else if (ascii_eql_ignore_case(hdr_name, "Sec-Fetch-Site")) {
                        cross_site.sec_fetch_site.add(std.mem.trim(u8, val, " \t"));
                    } else if (ascii_eql_ignore_case(hdr_name, dispatch_header_name)) {
                        dispatch_value.add(std.mem.trim(u8, val, " \t"));
                    }
                },
                12 => {
                    if (ascii_eql_ignore_case(hdr_name, build_header_name)) {
                        build_value.add(std.mem.trim(u8, val, " \t"));
                    }
                },
                13 => {
                    if (ascii_eql_ignore_case(hdr_name, stream_header_name)) {
                        stream_value.add(std.mem.trim(u8, val, " \t"));
                    }
                },
                17 => {
                    // No chunked body is read here: a body's length is
                    // its `Content-Length` and nothing else. A request
                    // that names a transfer coding is refused, whatever
                    // it names, so that a proxy that honours the header
                    // and this server never disagree on where it ends.
                    if (ascii_eql_ignore_case(hdr_name, "Transfer-Encoding")) return .invalid;
                },
                else => {},
            }
        }
    }

    const engine: ?EngineRequest = switch (dispatch_value) {
        .absent => null,
        .one => |value| engine: {
            const stated = request_parse(value) orelse return .invalid;
            break :engine .{
                .page = stated.page,
                .order = stated.order,
                .build = switch (build_value) {
                    .absent => null,
                    .one => |build| build_parse(build),
                    .repeated => return .invalid,
                },
                .stream = switch (stream_value) {
                    .absent => false,
                    .one => |stream| std.mem.eql(u8, stream, "1"),
                    .repeated => return .invalid,
                },
            };
        },
        .repeated => return .invalid,
    };
    const dispatch: Dispatch = if (engine) |request| request.dispatch() else Dispatch.none;
    assert(dispatch.valid());

    // Determine keep_alive based on HTTP version and Connection header.
    const keep_alive = blk: {
        if (connection.close) break :blk false;
        if (connection.keep_alive) break :blk true;
        // Default: HTTP/1.1 keeps alive, HTTP/1.0 does not.
        break :blk !is_http10;
    };

    // Parse Content-Length from headers (already extracted above).
    // Digits only, and a number that fits: a value that is not one
    // (a sign, `1_0`, an overflow, nothing) was once read as 0, and the
    // body it described as the next request.
    const content_length: u32 = if (content_length_value) |v|
        content_length_parse(v) orelse content_length_huge(v) orelse return .invalid
    else
        0;

    // Validate method/body constraints.
    switch (method) {
        .get, .delete => {
            if (content_length != 0) return .invalid;
        },
        .put => {
            if (content_length == 0) return .invalid;
            if (content_length > request_body_max) return body_too_large(content_length, engine);
        },
        .post => {
            // POST may have no body (e.g., action endpoints with IDs in URL).
            if (content_length > request_body_max) return body_too_large(content_length, engine);
        },
    }

    // Check if full body has arrived.
    const body_start = header_end + 4; // past \r\n\r\n
    const total_len = body_start + content_length;
    if (buf.len < total_len) return .incomplete;

    const body = if (content_length > 0) buf[body_start..total_len] else &[_]u8{};

    // Our cookie sent once, with a value: anything else names nobody.
    const identity_cookie: ?[]const u8 = switch (identity_cookie_found) {
        .absent, .repeated => null,
        .one => |value| if (value.len > 0) value else null,
    };

    return .{ .complete = .{
        .method = method,
        .head = head,
        .path = raw_path,
        .body = body,
        .total_len = @intCast(total_len),
        .keep_alive = keep_alive,
        .http_1_0 = is_http10,
        .identity_cookie = identity_cookie,
        .dispatch = dispatch,
        .engine = engine,
        .cross_site = cross_site,
    } };
}

fn body_too_large(content_length: u32, engine: ?EngineRequest) ParseResult {
    assert(content_length > body_max_floor);
    return .{ .too_large = .{
        .limit = .body,
        .body_len = content_length,
        .head = false,
        .engine = engine != null,
    } };
}

/// The `Kissly-Request` header's value, its spaces and tabs around it
/// trimmed, as a `Dispatch`; null when it is not exactly
/// `<32 lowercase hex digits> <order>` (`dispatch_header_name`), the
/// page zero, or the order past `maxInt(u32)` or written with a
/// leading zero. The order `0` alone is a request that is not a call:
/// `Dispatch.none`, whatever its page. Bounded by the value's length,
/// at most a header's.
pub fn dispatch_parse(value: []const u8) ?Dispatch {
    const stated = request_parse(value) orelse return null;
    const request: EngineRequest = .{
        .page = stated.page,
        .order = stated.order,
        .build = null,
        .stream = false,
    };
    return request.dispatch();
}

/// The page and order `Kissly-Request` states, the order zero for a
/// request that is not a call; null under the rules `dispatch_parse`
/// says.
fn request_parse(value: []const u8) ?struct { page: u128, order: u32 } {
    const page_digits = 32;
    // The page, a space, and an order of 1 to 10 digits.
    if (value.len < page_digits + 2) return null;
    if (value.len > page_digits + 1 + 10) return null;
    if (value[page_digits] != ' ') return null;
    var page: u128 = 0;
    for (value[0..page_digits]) |digit| {
        const nibble: u128 = switch (digit) {
            '0'...'9' => digit - '0',
            'a'...'f' => digit - 'a' + 10,
            else => return null,
        };
        page = (page << 4) | nibble;
    }
    if (page == 0) return null;
    const order_digits = value[page_digits + 1 ..];
    assert(order_digits.len >= 1);
    assert(order_digits.len <= 10);
    // The engine's stream and its reopenings: not calls.
    if (std.mem.eql(u8, order_digits, "0")) return .{ .page = page, .order = 0 };
    if (order_digits[0] == '0') return null;
    var order: u64 = 0;
    for (order_digits) |digit| {
        if (digit < '0' or digit > '9') return null;
        order = order * 10 + (digit - '0');
    }
    if (order > std.math.maxInt(u32)) return null;
    assert(order > 0);
    return .{ .page = page, .order = @intCast(order) };
}

/// `Kissly-Build`'s value as the build it names: exactly 32 lowercase
/// hexadecimal digits; null for anything else, which no build of ours is.
pub fn build_parse(value: []const u8) ?u128 {
    if (value.len != 32) return null;
    var build: u128 = 0;
    for (value) |digit| {
        const nibble: u128 = switch (digit) {
            '0'...'9' => digit - '0',
            'a'...'f' => digit - 'a' + 10,
            else => return null,
        };
        build = (build << 4) | nibble;
    }
    return build;
}

/// Read one Cookie header's pairs (`name=value; name=value`) into
/// `found`: each pair trimmed, its name compared whole and with case
/// (RFC 6265, 5.4) to `auth.cookie_name`. Never a search for the name in
/// the header: `x__Host-tiger_id`, which a sibling subdomain can set,
/// would be read as ours, and the `__Host-` prefix would protect
/// nothing. A pair with no `=` is no cookie of ours. Bounded by the
/// header's bytes: one pair per `;`.
fn cookie_pairs_scan(header_value: []const u8, found: *HeaderValue) void {
    assert(header_value.len < max_header_size);
    var pairs = std.mem.splitScalar(u8, header_value, ';');
    while (pairs.next()) |pair| {
        const pair_trimmed = std.mem.trim(u8, pair, " \t");
        const equals = std.mem.indexOfScalar(u8, pair_trimmed, '=') orelse continue;
        const name = std.mem.trim(u8, pair_trimmed[0..equals], " \t");
        if (!std.mem.eql(u8, name, auth.cookie_name)) continue;
        found.add(std.mem.trim(u8, pair_trimmed[equals + 1 ..], " \t"));
    }
}

// --- Internal helpers ---

fn find_header_end(buf: []const u8) ?usize {
    if (buf.len < 4) return null;
    for (0..buf.len - 3) |i| {
        if (buf[i] == '\r' and buf[i + 1] == '\n' and buf[i + 2] == '\r' and buf[i + 3] == '\n') {
            return i;
        }
    }
    return null;
}

fn parse_method(s: []const u8) ?Method {
    if (std.mem.eql(u8, s, "GET")) return .get;
    if (std.mem.eql(u8, s, "PUT")) return .put;
    if (std.mem.eql(u8, s, "POST")) return .post;
    if (std.mem.eql(u8, s, "DELETE")) return .delete;
    return null;
}

fn ascii_eql_ignore_case(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Format a u32 as a decimal string into buf. Returns the written slice.
fn format_u32(buf: *[10]u8, val: u32) []const u8 {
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

// =====================================================================
// Tests
// =====================================================================

test "parse complete GET request" {
    const req = "GET /hello HTTP/1.1\r\n\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    const r = result.complete;
    try std.testing.expectEqual(r.method, .get);
    try std.testing.expectEqualSlices(u8, r.path, "/hello");
    try std.testing.expectEqual(r.body.len, 0);
    try std.testing.expectEqual(r.total_len, @as(u32, @intCast(req.len)));
}

test "parse complete PUT request with body" {
    const req = "PUT /key HTTP/1.1\r\nContent-Length: 5\r\n\r\nworld";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    const r = result.complete;
    try std.testing.expectEqual(r.method, .put);
    try std.testing.expectEqualSlices(u8, r.path, "/key");
    try std.testing.expectEqualSlices(u8, r.body, "world");
}

test "parse complete POST request" {
    const req = "POST /items HTTP/1.1\r\nContent-Length: 3\r\n\r\nabc";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expectEqual(result.complete.method, .post);
    try std.testing.expectEqualSlices(u8, result.complete.body, "abc");
}

test "parse DELETE request" {
    const req = "DELETE /key HTTP/1.1\r\n\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expectEqual(result.complete.method, .delete);
}

test "incomplete — no header end" {
    const result = parse_request("GET /hello HTTP/1.1\r\n", body_max);
    try std.testing.expect(result == .incomplete);
}

test "incomplete — body not fully received" {
    const result = parse_request("PUT /key HTTP/1.1\r\nContent-Length: 10\r\n\r\nhell", body_max);
    try std.testing.expect(result == .incomplete);
}

test "invalid — unknown method" {
    const result = parse_request("PATCH /key HTTP/1.1\r\n\r\n", body_max);
    try std.testing.expect(result == .invalid);
}

test "invalid — GET with Content-Length" {
    const result = parse_request("GET /key HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello", body_max);
    try std.testing.expect(result == .invalid);
}

test "invalid — PUT without Content-Length" {
    const result = parse_request("PUT /key HTTP/1.1\r\n\r\n", body_max);
    try std.testing.expect(result == .invalid);
}

test "headers past the limit that are no request's are invalid, not too large" {
    // Build a request with headers > max_header_size.
    var big_header: [max_header_size + 100]u8 = undefined;
    @memset(&big_header, 'X');
    big_header[0] = 'G';
    big_header[1] = 'E';
    big_header[2] = 'T';
    big_header[3] = ' ';
    big_header[4] = '/';
    big_header[5] = ' ';
    const result = parse_request(&big_header, body_max);
    try std.testing.expect(result == .invalid);
}

test "headers: the limit holds when their end arrives with them" {
    // Headers of exactly `max_header_size` bytes, blank line included,
    // are parsed; one byte more is too large, though the end is in the
    // buffer. Path of the request: "/" then 'a's.
    const prefix = "GET /";
    const suffix = " HTTP/1.1\r\n\r\n";
    var request: [max_header_size + 1]u8 = undefined;
    for ([_]usize{ max_header_size, max_header_size + 1 }) |size| {
        const path_rest = size - prefix.len - suffix.len;
        stdx.copy_disjoint(.exact, u8, request[0..prefix.len], prefix);
        @memset(request[prefix.len..][0..path_rest], 'a');
        stdx.copy_disjoint(.exact, u8, request[prefix.len + path_rest ..][0..suffix.len], suffix);
        const result = parse_request(request[0..size], body_max);
        if (size == max_header_size) {
            try std.testing.expect(result == .complete);
            const path_len = size - prefix.len - suffix.len + 1;
            try std.testing.expectEqual(path_len, result.complete.path.len);
        } else {
            try std.testing.expectEqual(TooLarge{
                .limit = .address,
                .body_len = 0,
                .head = false,
                .engine = null,
            }, result.too_large);
        }
    }
}

test "headers: too large names what is long, who asked, and no malformed request" {
    const fill = "a" ** max_header_size;
    const asked = dispatch_header_name ++ ": 0123456789abcdef0123456789abcdef 3\r\n";
    const Case = struct { request: []const u8, too_large: ?TooLarge };
    const address: TooLarge =
        .{ .limit = .address, .body_len = 0, .head = false, .engine = null };
    const headers: TooLarge =
        .{ .limit = .headers, .body_len = 0, .head = false, .engine = null };
    const line = "GET / HTTP/1.1\r\n";
    const cases = [_]Case{
        .{ .request = "GET /" ++ fill, .too_large = address },
        .{ .request = "POST /" ++ fill, .too_large = address },
        .{
            .request = "HEAD /" ++ fill,
            .too_large = .{ .limit = .address, .body_len = 0, .head = true, .engine = null },
        },
        .{ .request = line ++ "Cookie: " ++ fill, .too_large = headers },
        .{
            .request = line ++ asked ++ "Cookie: " ++ fill,
            .too_large = .{ .limit = .headers, .body_len = 0, .head = false, .engine = true },
        },
        // Past the limit no line is read: who asked is not known.
        .{ .request = line ++ "Cookie: " ++ fill ++ "\r\n" ++ asked, .too_large = headers },
        .{ .request = "PATCH /" ++ fill, .too_large = null },
        .{ .request = "GET x" ++ fill, .too_large = null },
        .{ .request = "GET  " ++ fill, .too_large = null },
        .{ .request = fill, .too_large = null },
        .{ .request = "GET /\x01" ++ fill, .too_large = null },
        .{ .request = "GET / HTTP/2.0\r\nCookie: " ++ fill, .too_large = null },
        .{ .request = "GET /\r\nCookie: " ++ fill, .too_large = null },
        .{ .request = line ++ "no colon\r\nCookie: " ++ fill, .too_large = null },
        .{
            .request = line ++ "Transfer-Encoding: chunked\r\nCookie: " ++ fill,
            .too_large = null,
        },
    };
    for (cases) |case| {
        const result = parse_request(case.request, body_max);
        if (case.too_large) |too_large| {
            try std.testing.expectEqual(too_large, result.too_large);
        } else {
            try std.testing.expect(result == .invalid);
        }
    }
}

test "body: the limit is the one the parser is given" {
    // The default, and a project's limit that is not a multiple of 16.
    for ([_]u32{ body_max, 5_000 }) |limit| {
        var request: [128 + body_max_ceiling]u8 = undefined;
        for ([_]u32{ limit, limit + 1 }) |size| {
            const head = try std.fmt.bufPrint(
                &request,
                "POST /x HTTP/1.1\r\nContent-Length: {d}\r\n\r\n",
                .{size},
            );
            @memset(request[head.len..][0..size], 'b');
            const result = parse_request(request[0 .. head.len + size], limit);
            if (size == limit) {
                try std.testing.expect(result == .complete);
                try std.testing.expectEqual(size, result.complete.body.len);
            } else {
                const too_large: TooLarge =
                    .{ .limit = .body, .body_len = size, .head = false, .engine = false };
                try std.testing.expectEqual(too_large, result.too_large);
                // Told from the headers alone: no body is waited for.
                const early = parse_request(request[0..head.len], limit);
                try std.testing.expectEqual(too_large, early.too_large);
            }
        }
    }
}

test "body: a length no u32 holds is too large, however long it is written" {
    const u32_max = std.math.maxInt(u32);
    const cases = [_]struct { length: []const u8, body_len: u32 }{
        .{ .length = "4294967294", .body_len = u32_max - 1 },
        .{ .length = "4294967295", .body_len = u32_max },
        .{ .length = "4294967296", .body_len = u32_max },
        .{ .length = "99999999999", .body_len = u32_max },
        .{ .length = "18446744073709551616", .body_len = u32_max },
        .{ .length = "0004294967296", .body_len = u32_max },
        .{ .length = "9" ** 100, .body_len = u32_max },
    };
    var request: [256]u8 = undefined;
    for (cases) |case| {
        const text = "{s} /x HTTP/1.1\r\nContent-Length: {s}\r\n\r\nGET /y HTTP/1.1\r\n\r\n";
        const post = try std.fmt.bufPrint(&request, text, .{ "POST", case.length });
        const result = parse_request(post, body_max);
        try std.testing.expectEqual(TooLarge.Limit.body, result.too_large.limit);
        try std.testing.expectEqual(case.body_len, result.too_large.body_len);
        // A method that takes no body is malformed with one of any size.
        const get = try std.fmt.bufPrint(&request, text, .{ "GET", case.length });
        try std.testing.expect(parse_request(get, body_max) == .invalid);
    }
}

test "case-insensitive Content-Length" {
    const req = "PUT /key HTTP/1.1\r\ncontent-length: 3\r\n\r\nabc";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expectEqualSlices(u8, result.complete.body, "abc");
}

test "format_u32" {
    var buf: [10]u8 = undefined;
    try std.testing.expectEqualSlices(u8, format_u32(&buf, 0), "0");
    try std.testing.expectEqualSlices(u8, format_u32(&buf, 5), "5");
    try std.testing.expectEqualSlices(u8, format_u32(&buf, 42), "42");
    try std.testing.expectEqualSlices(u8, format_u32(&buf, 65536), "65536");
}

test "parse request with extra headers ignored" {
    const req = "GET /key HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\nUser-Agent: curl\r\n\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expectEqual(result.complete.method, .get);
    try std.testing.expectEqualSlices(u8, result.complete.path, "/key");
}

test "a request target that is not a path beginning with / is invalid" {
    // Origin-form only. A target of any other form reached the route
    // matcher, which asserts a leading `/`: one packet stopped the
    // server.
    const targets = [_][]const u8{
        "x",
        "*",
        "http://shop.example/",
        "https://shop.example/products",
        "shop.example:443",
        "?q=1",
        "%2F",
        "\\",
    };
    for (targets) |target| {
        var buf: [128]u8 = undefined;
        for ([_][]const u8{ "GET", "POST", "PUT", "DELETE" }) |method| {
            const request = try std.fmt.bufPrint(
                &buf,
                "{s} {s} HTTP/1.1\r\nContent-Length: 0\r\n\r\n",
                .{ method, target },
            );
            try std.testing.expect(parse_request(request, body_max) == .invalid);
        }
    }
    // The path every accepted request holds begins with `/`.
    const accepted = parse_request("GET /?q=1 HTTP/1.1\r\n\r\n", body_max);
    try std.testing.expectEqualSlices(u8, "/?q=1", accepted.complete.path);
}

test "parse request with path containing multiple segments" {
    const req = "GET /api/v1/products/123 HTTP/1.1\r\n\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expectEqualSlices(u8, result.complete.path, "/api/v1/products/123");
}

test "HTTP/1.1 defaults to keep-alive" {
    const req = "GET /hello HTTP/1.1\r\n\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expect(result.complete.keep_alive == true);
    try std.testing.expect(!result.complete.http_1_0);
}

test "Connection: a list of tokens on every line, and close anywhere wins" {
    const cases = [_]struct { headers: []const u8, version: []const u8, keep_alive: bool }{
        .{ .headers = "Connection: close\r\n", .version = "HTTP/1.1", .keep_alive = false },
        .{ .headers = "Connection: close \r\n", .version = "HTTP/1.1", .keep_alive = false },
        .{ .headers = "Connection:close\t\r\n", .version = "HTTP/1.1", .keep_alive = false },
        .{ .headers = "Connection: close, te\r\n", .version = "HTTP/1.1", .keep_alive = false },
        .{ .headers = "Connection: TE, Close\r\n", .version = "HTTP/1.1", .keep_alive = false },
        .{ .headers = "Connection: ,,close,\r\n", .version = "HTTP/1.1", .keep_alive = false },
        .{
            .headers = "Connection: close\r\nConnection: keep-alive\r\n",
            .version = "HTTP/1.1",
            .keep_alive = false,
        },
        .{
            .headers = "Connection: keep-alive\r\nConnection: te, close\r\n",
            .version = "HTTP/1.0",
            .keep_alive = false,
        },
        .{
            .headers = "Connection: keep-alive, close\r\n",
            .version = "HTTP/1.0",
            .keep_alive = false,
        },
        .{
            .headers = "Connection: te, Keep-Alive \r\n",
            .version = "HTTP/1.0",
            .keep_alive = true,
        },
        .{ .headers = "Connection: te\r\n", .version = "HTTP/1.0", .keep_alive = false },
        .{ .headers = "Connection: te\r\n", .version = "HTTP/1.1", .keep_alive = true },
        // Not the token: a part of a longer one.
        .{ .headers = "Connection: closed\r\n", .version = "HTTP/1.1", .keep_alive = true },
        .{ .headers = "Connection: close-ish\r\n", .version = "HTTP/1.1", .keep_alive = true },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        const request = std.fmt.bufPrint(&buffer, "GET / {s}\r\n{s}\r\n", .{
            case.version,
            case.headers,
        }) catch unreachable;
        const result = parse_request(request, body_max_floor);
        try std.testing.expectEqual(case.keep_alive, result.complete.keep_alive);
    }
}

test "header names are tokens, and values hold no control byte but a tab" {
    const refused = [_][]const u8{
        "Hos\x84: x\r\n",
        "X(a): x\r\n",
        "X/a: x\r\n",
        "X\"a: x\r\n",
        "X@a: x\r\n",
        "X{a}: x\r\n",
        "X-A: a\x01b\r\n",
        "X-A: a\x1fb\r\n",
        "X-A: a\x7fb\r\n",
        "X-A: a\x00b\r\n",
        "X-A: a\x0bb\r\n",
    };
    for (refused) |header| {
        var buffer: [256]u8 = undefined;
        const request = std.fmt.bufPrint(&buffer, "GET / HTTP/1.1\r\n{s}\r\n", .{header}) catch
            unreachable;
        try std.testing.expect(parse_request(request, body_max_floor) == .invalid);
    }
    const accepted = [_][]const u8{
        "X-A!#$%&'*+-.^_`|~09az: x\r\n",
        "X-A: a\tb\r\n",
        "X-A: caf\xc3\xa9 \x80\xff\r\n",
        "X-A:\r\n",
    };
    for (accepted) |header| {
        var buffer: [256]u8 = undefined;
        const request = std.fmt.bufPrint(&buffer, "GET / HTTP/1.1\r\n{s}\r\n", .{header}) catch
            unreachable;
        try std.testing.expect(parse_request(request, body_max_floor) == .complete);
    }
}

test "HTTP/1.0 defaults to close" {
    const req = "GET /hello HTTP/1.0\r\n\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expect(result.complete.keep_alive == false);
}

test "HTTP/1.0 with Connection: keep-alive" {
    const req = "GET /hello HTTP/1.0\r\nConnection: keep-alive\r\n\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expect(result.complete.keep_alive == true);
    try std.testing.expect(result.complete.http_1_0);
}

test "HTTP/1.1 with Connection: close" {
    const req = "GET /hello HTTP/1.1\r\nConnection: close\r\n\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expect(result.complete.keep_alive == false);
}

test "Connection header case-insensitive" {
    const req = "GET /hello HTTP/1.1\r\nconnection: Close\r\n\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expect(result.complete.keep_alive == false);
}

test "Kissly-Request: the order of dispatch, or the request is invalid" {
    const page_hex = "0123456789abcdef0123456789abcdef";
    const page: u128 = 0x0123456789abcdef0123456789abcdef;
    const accepted = [_]struct { value: []const u8, order: u32 }{
        .{ .value = page_hex ++ " 1", .order = 1 },
        .{ .value = page_hex ++ " 4294967295", .order = std.math.maxInt(u32) },
        .{ .value = page_hex ++ " 1234567890", .order = 1_234_567_890 },
    };
    inline for (accepted) |case| {
        const request = "POST /a HTTP/1.1\r\nKissly-Request: " ++ case.value ++ " \t\r\n\r\n";
        const parsed = parse_request(request, body_max).complete;
        try std.testing.expectEqual(page, parsed.dispatch.page);
        try std.testing.expectEqual(case.order, parsed.dispatch.order);
    }
    const lowest = "00000000000000000000000000000001 7";
    try std.testing.expectEqual(@as(u128, 1), dispatch_parse(lowest).?.page);
    // Order 0, the one digit: the engine's stream, not a call. None.
    try std.testing.expectEqual(Dispatch.none, dispatch_parse(page_hex ++ " 0").?);
    const stream = "GET /a HTTP/1.1\r\nKissly-Request: " ++ page_hex ++ " 0\r\n\r\n";
    try std.testing.expectEqual(Dispatch.none, parse_request(stream, body_max).complete.dispatch);

    const refused = [_][]const u8{
        "",
        page_hex,
        page_hex ++ " ",
        page_hex ++ " 00",
        page_hex ++ " 01",
        page_hex ++ " 4294967296",
        page_hex ++ " 99999999999",
        page_hex ++ " +1",
        page_hex ++ " -1",
        page_hex ++ " 1 2",
        page_hex ++ "  1",
        page_hex ++ "\t1",
        page_hex ++ " 1a",
        "00000000000000000000000000000000 1",
        "00000000000000000000000000000000 0",
        "0123456789ABCDEF0123456789abcdef 1",
        "0123456789abcdef0123456789abcde 1",
        "0123456789abcdef0123456789abcdef0 1",
        "0x23456789abcdef0123456789abcdef 1",
        "0123456789abcdef-0123456789abcde 1",
    };
    for (refused) |value| {
        try std.testing.expectEqual(@as(?Dispatch, null), dispatch_parse(value));
    }
    // In a request: invalid, as is the header sent twice.
    const malformed = "GET / HTTP/1.1\r\nkissly-request: " ++ page_hex ++ " 00\r\n\r\n";
    try std.testing.expect(parse_request(malformed, body_max) == .invalid);
    const twice = "GET / HTTP/1.1\r\nKissly-Request: " ++ page_hex ++ " 1\r\n" ++
        "Kissly-Request: " ++ page_hex ++ " 1\r\n\r\n";
    try std.testing.expect(parse_request(twice, body_max) == .invalid);
    // Absent: none.
    const absent = parse_request("GET / HTTP/1.1\r\n\r\n", body_max).complete;
    try std.testing.expectEqual(Dispatch.none, absent.dispatch);
}

test "an engine's request: its page, order, build and stream" {
    const page_hex = "0123456789abcdef0123456789abcdef";
    const build_hex = "00112233445566778899aabbccddeeff";
    const call = "POST /a HTTP/1.1\r\nKissly-Request: " ++ page_hex ++ " 3\r\n" ++
        "kissly-build: " ++ build_hex ++ " \r\n\r\n";
    const parsed = parse_request(call, body_max).complete;
    const engine = parsed.engine.?;
    try std.testing.expectEqual(@as(u128, 0x0123456789abcdef0123456789abcdef), engine.page);
    try std.testing.expectEqual(@as(u32, 3), engine.order);
    try std.testing.expectEqual(@as(?u128, 0x00112233445566778899aabbccddeeff), engine.build);
    try std.testing.expect(!engine.stream);
    try std.testing.expectEqual(engine.dispatch(), parsed.dispatch);

    // Its page's stream: order 0 keeps the page (the stream's key) and
    // gives no order of dispatch.
    const stream = "GET /a HTTP/1.1\r\nKissly-Request: " ++ page_hex ++ " 0\r\n" ++
        "Kissly-Stream: 1\r\n\r\n";
    const streamed = parse_request(stream, body_max).complete;
    try std.testing.expect(streamed.engine.?.stream);
    try std.testing.expectEqual(engine.page, streamed.engine.?.page);
    try std.testing.expectEqual(@as(?u128, null), streamed.engine.?.build);
    try std.testing.expectEqual(Dispatch.none, streamed.dispatch);

    // A build of another shape is none; a stream header of another value
    // asks for none.
    const odd = "GET /a HTTP/1.1\r\nKissly-Request: " ++ page_hex ++ " 1\r\n" ++
        "Kissly-Build: " ++ build_hex[0..31] ++ "\r\nKissly-Stream: true\r\n\r\n";
    const odd_parsed = parse_request(odd, body_max).complete;
    try std.testing.expectEqual(@as(?u128, null), odd_parsed.engine.?.build);
    try std.testing.expect(!odd_parsed.engine.?.stream);
    try std.testing.expectEqual(@as(?u128, null), build_parse("00112233445566778899AABBCCDDEEFF"));

    // Either sent twice: invalid.
    const builds = "GET /a HTTP/1.1\r\nKissly-Request: " ++ page_hex ++ " 1\r\n" ++
        "Kissly-Build: " ++ build_hex ++ "\r\nKissly-Build: " ++ build_hex ++ "\r\n\r\n";
    try std.testing.expect(parse_request(builds, body_max) == .invalid);
    const streams = "GET /a HTTP/1.1\r\nKissly-Request: " ++ page_hex ++ " 0\r\n" ++
        "Kissly-Stream: 1\r\nKissly-Stream: 1\r\n\r\n";
    try std.testing.expect(parse_request(streams, body_max) == .invalid);

    // Without Kissly-Request, no engine's request, whatever else it sends.
    const plain = "GET /a HTTP/1.1\r\nKissly-Build: " ++ build_hex ++
        "\r\nKissly-Stream: 1\r\n\r\n";
    const plain_parsed = parse_request(plain, body_max);
    try std.testing.expectEqual(@as(?EngineRequest, null), plain_parsed.complete.engine);
}

test "identity_cookie parsed from Cookie header" {
    const req = "GET / HTTP/1.1\r\nCookie: __Host-tiger_id=abc123\r\n\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expectEqualSlices(u8, result.complete.identity_cookie.?, "abc123");
}

test "identity_cookie null when no Cookie header" {
    const req = "GET / HTTP/1.1\r\n\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    try std.testing.expect(result.complete.identity_cookie == null);
}

test "identity_cookie: the cookie's name is compared whole" {
    // Each request with what the parser must read as our cookie's
    // value, null for none. A name that only contains ours (a sibling
    // subdomain can set `x__Host-tiger_id`), the name before the rename,
    // ours twice (in one header or two), and an empty value name nobody.
    const cases = [_]struct { request: []const u8, value: ?[]const u8 }{
        .{ .request = "Cookie: s=xyz; __Host-tiger_id=deadbeef; other=123", .value = "deadbeef" },
        .{ .request = "Cookie: __Host-tiger_id=deadbeef;", .value = "deadbeef" },
        .{ .request = "Cookie:   __Host-tiger_id = abc123 \t", .value = "abc123" },
        .{ .request = "Cookie: a=1;__Host-tiger_id=abc;b=2", .value = "abc" },
        .{ .request = "cookie: \t__Host-tiger_id=abc", .value = "abc" },
        .{ .request = "Cookie: x__Host-tiger_id=evil", .value = null },
        .{ .request = "Cookie: x__Host-tiger_id=evil; __Host-tiger_id=ok", .value = "ok" },
        .{ .request = "Cookie: __Host-tiger_idx=evil", .value = null },
        .{ .request = "Cookie: __host-tiger_id=evil", .value = null },
        .{ .request = "Cookie: tiger_id=old", .value = null },
        .{ .request = "Cookie: a=__Host-tiger_id=evil", .value = null },
        .{ .request = "Cookie: __Host-tiger_id", .value = null },
        .{ .request = "Cookie: __Host-tiger_id=", .value = null },
        .{ .request = "Cookie: session=xyz; other=123", .value = null },
        .{ .request = "Cookie: __Host-tiger_id=a; __Host-tiger_id=b", .value = null },
        .{ .request = "Cookie: __Host-tiger_id=a; __Host-tiger_id=a", .value = null },
        .{ .request = "Cookie: __Host-tiger_id=a\r\nCookie: __Host-tiger_id=b", .value = null },
        .{ .request = "Cookie: __Host-tiger_id=\r\nCookie: __Host-tiger_id=b", .value = null },
        .{ .request = "Cookie: __Host-tiger_id=a\r\nCookie: other=b", .value = "a" },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        const request = try std.fmt.bufPrint(
            &buffer,
            "GET / HTTP/1.1\r\n{s}\r\n\r\n",
            .{case.request},
        );
        const result = parse_request(request, body_max);
        try std.testing.expect(result == .complete);
        if (case.value) |value| {
            try std.testing.expectEqualStrings(value, result.complete.identity_cookie.?);
        } else {
            try std.testing.expect(result.complete.identity_cookie == null);
        }
    }
}

test "cross-site headers: kept trimmed, a repeat kept as repeated, others ignored" {
    const req = "POST /x HTTP/1.1\r\n" ++
        "host:  Shop.Example:8080 \t\r\n" ++
        "ORIGIN: https://shop.example:8080\r\n" ++
        "Sec-Fetch-Site: same-origin\r\n" ++
        "Sec-Fetch-Site: cross-site\r\n" ++
        "X-Forwarded-Host: other.example\r\n" ++
        "Sec-Fetch-Mode: navigate\r\n" ++
        "\r\n";
    const result = parse_request(req, body_max);
    try std.testing.expect(result == .complete);
    const headers = result.complete.cross_site;
    try std.testing.expectEqualStrings("Shop.Example:8080", headers.host.one);
    try std.testing.expectEqualStrings("https://shop.example:8080", headers.origin.one);
    try std.testing.expect(headers.sec_fetch_site == .repeated);

    const bare = parse_request("POST /x HTTP/1.0\r\nOrigin: a\r\nOrigin: a\r\n\r\n", body_max);
    try std.testing.expect(bare == .complete);
    try std.testing.expect(bare.complete.cross_site.host == .absent);
    try std.testing.expect(bare.complete.cross_site.sec_fetch_site == .absent);
    try std.testing.expect(bare.complete.cross_site.origin == .repeated);

    const empty = parse_request("GET / HTTP/1.1\r\nHost:\r\nOrigin: \r\n\r\n", body_max);
    try std.testing.expect(empty == .complete);
    try std.testing.expectEqualStrings("", empty.complete.cross_site.host.one);
    try std.testing.expectEqualStrings("", empty.complete.cross_site.origin.one);
}

// =====================================================================
// Fuzz tests
// =====================================================================

/// SplitMix64 PRNG — matches sim.zig.
fn splitmix64(state: *u64) u64 {
    state.* +%= 0x9e3779b97f4a7c15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

test "fuzz — parse_request never crashes on random bytes" {
    const iterations = 10_000;

    var prng: u64 = 0xdeadbeef;

    for (0..iterations) |_| {
        var buf: [recv_buf_size(body_max)]u8 = undefined;
        const len: usize = @intCast(splitmix64(&prng) % buf.len);
        for (0..len) |i| {
            buf[i] = @intCast(splitmix64(&prng) & 0xff);
        }

        const result = parse_request(buf[0..len], body_max);
        switch (result) {
            .incomplete, .invalid, .too_large => {},
            .complete => |c| {
                try std.testing.expect(c.total_len <= len);
            },
        }
    }
}

test "fuzz — parse_request with structured mutations" {
    const methods = [_][]const u8{ "GET", "PUT", "POST", "DELETE" };
    const versions = [_][]const u8{ "HTTP/1.0", "HTTP/1.1" };
    const iterations = 5_000;

    var prng: u64 = 0xcafebabe;

    for (0..iterations) |_| {
        var buf: [1024]u8 = undefined;
        var pos: usize = 0;

        // Method.
        const method = methods[@intCast(splitmix64(&prng) % methods.len)];
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..method.len], method);
        pos += method.len;
        buf[pos] = ' ';
        pos += 1;

        // Path.
        buf[pos] = '/';
        pos += 1;
        const path_len: usize = @intCast(splitmix64(&prng) % 32);
        for (0..path_len) |_| {
            buf[pos] = @intCast(0x20 + splitmix64(&prng) % 0x5f);
            pos += 1;
        }
        buf[pos] = ' ';
        pos += 1;

        // Version.
        const version = versions[@intCast(splitmix64(&prng) % versions.len)];
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..version.len], version);
        pos += version.len;

        // CRLF.
        buf[pos] = '\r';
        buf[pos + 1] = '\n';
        pos += 2;

        // Maybe add a body for PUT/POST.
        const has_body_method = std.mem.eql(u8, method, "PUT") or
            std.mem.eql(u8, method, "POST");
        const body_len: usize = if (has_body_method)
            @intCast(1 + splitmix64(&prng) % 64)
        else
            0;

        if (body_len > 0) {
            const cl = "Content-Length: ";
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..cl.len], cl);
            pos += cl.len;
            var cl_buf: [10]u8 = undefined;
            const cl_str = format_u32(&cl_buf, @intCast(body_len));
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..cl_str.len], cl_str);
            pos += cl_str.len;
            buf[pos] = '\r';
            buf[pos + 1] = '\n';
            pos += 2;
        }

        // Maybe add a Cookie header (~30% of requests).
        if (splitmix64(&prng) % 10 < 3) {
            const cookie_prefix = "Cookie: " ++ auth.cookie_name ++ "=";
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..cookie_prefix.len], cookie_prefix);
            pos += cookie_prefix.len;
            const cookie_val_len: usize = @intCast(splitmix64(&prng) % 128);
            for (0..cookie_val_len) |_| {
                buf[pos] = @intCast(0x20 + splitmix64(&prng) % 0x5f);
                pos += 1;
            }
            buf[pos] = '\r';
            buf[pos + 1] = '\n';
            pos += 2;
        }

        // End of headers.
        buf[pos] = '\r';
        buf[pos + 1] = '\n';
        pos += 2;

        // Body bytes.
        for (0..body_len) |_| {
            buf[pos] = @intCast(splitmix64(&prng) & 0xff);
            pos += 1;
        }

        // Mutate 0-3 random positions.
        const mutations: usize = @intCast(splitmix64(&prng) % 4);
        for (0..mutations) |_| {
            const idx: usize = @intCast(splitmix64(&prng) % pos);
            buf[idx] = @intCast(splitmix64(&prng) & 0xff);
        }

        const result = parse_request(buf[0..pos], body_max);
        switch (result) {
            .incomplete, .invalid, .too_large => {},
            .complete => |c| {
                try std.testing.expect(c.total_len <= pos);
            },
        }
    }
}

test "fuzz — parse_request at every truncation point" {
    const requests = [_][]const u8{
        "GET /hello HTTP/1.1\r\n\r\n",
        "PUT /key HTTP/1.1\r\nContent-Length: 5\r\n\r\nworld",
        "DELETE /x HTTP/1.0\r\n\r\n",
        "GET /path HTTP/1.1\r\nConnection: close\r\n\r\n",
        "POST /data HTTP/1.0\r\nConnection: keep-alive\r\nContent-Length: 3\r\n\r\nabc",
        "GET / HTTP/1.1\r\nCookie: __Host-tiger_id=aabbccdd11223344\r\n\r\n",
        "GET / HTTP/1.1\r\nCookie: session=xyz; __Host-tiger_id=aabbccdd\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: a\r\nOrigin: http://a\r\nSec-Fetch-Site: none\r\n\r\n",
    };

    for (requests) |req| {
        for (0..req.len - 1) |len| {
            const result = parse_request(req[0..len], body_max);
            try std.testing.expect(result != .complete);
        }
        const result = parse_request(req, body_max);
        try std.testing.expect(result == .complete);
        try std.testing.expectEqual(result.complete.total_len, @as(u32, @intCast(req.len)));
    }
}

test "HEAD is read as a GET that wants no body; no other method is" {
    const head = parse_request("HEAD /kissly-0.js HTTP/1.1\r\n\r\n", body_max_floor);
    try std.testing.expectEqual(Method.get, head.complete.method);
    try std.testing.expect(head.complete.head);
    try std.testing.expectEqualStrings("/kissly-0.js", head.complete.path);
    try std.testing.expect(head.complete.keep_alive);
    const get = parse_request("GET / HTTP/1.1\r\n\r\n", body_max_floor);
    try std.testing.expect(!get.complete.head);
    const post = parse_request("POST / HTTP/1.1\r\nContent-Length: 0\r\n\r\n", body_max_floor);
    try std.testing.expect(!post.complete.head);
    // The method's name is compared whole, as every method's.
    try std.testing.expect(parse_request("head / HTTP/1.1\r\n\r\n", body_max_floor) == .invalid);
    try std.testing.expect(parse_request("HEADS / HTTP/1.1\r\n\r\n", body_max_floor) == .invalid);
}

test "the shortest request is read whole, and nothing shorter is" {
    const shortest = "GET / HTTP/1.1\r\n\r\n";
    comptime assert(shortest.len == request_size_min);
    try std.testing.expect(parse_request(shortest, body_max) == .complete);
    // No method is shorter than GET, no path than "/", no version than
    // HTTP/1.x: one byte less is not a request.
    for (0..shortest.len) |cut| {
        try std.testing.expect(parse_request(shortest[0..cut], body_max) != .complete);
    }
    try std.testing.expect(parse_request("GE / HTTP/1.1\r\n\r\n", body_max) != .complete);
    try std.testing.expect(parse_request("GET  HTTP/1.1\r\n\r\n", body_max) != .complete);
    // Nor is a whole request with less of a version: each of these was
    // once read as HTTP/1.1, and the first is 10 bytes.
    const versions = [_][]const u8{
        "",         "H",        "HTTP/1",    "HTTP/1.",   "HTTP/2",    "HTTP/1.2",
        "HTTP/0.9", "http/1.1", "HTTP/1.1 ", " HTTP/1.1", "HTTP/1.10",
    };
    for (versions) |version| {
        var buf: [64]u8 = undefined;
        const request = try std.fmt.bufPrint(&buf, "GET / {s}\r\n\r\n", .{version});
        try std.testing.expect(parse_request(request, body_max) == .invalid);
    }
    try std.testing.expect(parse_request("GET / HTTP/1.0\r\n\r\n", body_max) == .complete);
}

test "a request two readers could take two ways is invalid" {
    // Each of these was accepted, and read here as something a proxy
    // in front may read otherwise: where its body ends, or what its
    // target is.
    const refused = [_][]const u8{
        // A length that is not digits was read as 0, and the body as
        // the next request. (One too long for a u32 is too large.)
        "POST /x HTTP/1.1\r\nContent-Length: 00000000005\r\n\r\nhello",
        "POST /x HTTP/1.1\r\nContent-Length: 42949672960x\r\n\r\n",
        "POST /x HTTP/1.1\r\nContent-Length: +5\r\n\r\nhello",
        "POST /x HTTP/1.1\r\nContent-Length: 1_0\r\n\r\n0123456789",
        "POST /x HTTP/1.1\r\nContent-Length: 5 5\r\n\r\nhello",
        "POST /x HTTP/1.1\r\nContent-Length: 0x5\r\n\r\nhello",
        "POST /x HTTP/1.1\r\nContent-Length: -0\r\n\r\n",
        "POST /x HTTP/1.1\r\nContent-Length:\r\n\r\n",
        "POST /x HTTP/1.1\r\nContent-Length: \r\n\r\n",
        // A name with whitespace before its colon was no header at all.
        "POST /x HTTP/1.1\r\nContent-Length : 5\r\n\r\nhello",
        "POST /x HTTP/1.1\r\nContent-Length\t: 5\r\n\r\nhello",
        // Two lengths that differ: the last one was taken.
        "POST /x HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 9\r\n\r\nhello",
        "POST /x HTTP/1.1\r\nContent-Length: 5\r\ncontent-length: 05\r\n\r\nhello",
        // A transfer coding: not read here, so not accepted.
        "POST /x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        "POST /x HTTP/1.1\r\nContent-Length: 5\r\ntransfer-encoding: chunked\r\n\r\nhello",
        "GET /x HTTP/1.1\r\nTransfer-Encoding: identity\r\n\r\n",
        // Lines that are not `name: value` on one line.
        "GET /x HTTP/1.1\r\nno colon\r\n\r\n",
        "GET /x HTTP/1.1\r\nX: 1\r\n folded: 2\r\n\r\n",
        "GET /x HTTP/1.1\r\n: empty name\r\n\r\n",
        "POST /x HTTP/1.1\r\nX: a\nContent-Length: 5\r\n\r\nhello",
        "POST /x HTTP/1.1\r\nX: a\rContent-Length: 5\r\n\r\nhello",
        "GET /x HTTP/1.1\r\nX: a\x00b\r\n\r\n",
        // A target with a second space gave the path before it; a
        // control or DEL in it was kept.
        "GET /a b HTTP/1.1\r\n\r\n",
        "GET /a\tb HTTP/1.1\r\n\r\n",
        "GET /a\x00b HTTP/1.1\r\n\r\n",
        "GET /a\rb HTTP/1.1\r\n\r\n",
        "GET /a\nb HTTP/1.1\r\n\r\n",
        "GET /a\x7f HTTP/1.1\r\n\r\n",
    };
    for (refused) |request| {
        errdefer std.debug.print("accepted: {}\n", .{std.zig.fmtEscapes(request)});
        try std.testing.expect(parse_request(request, body_max) == .invalid);
    }

    // What is still a request: a length with optional whitespace round
    // it, the same length twice, and in a target every visible byte
    // and those of 0x80 and over.
    const spaced = parse_request(
        "POST /x HTTP/1.1\r\nContent-Length: \t5 \t\r\n\r\nhello",
        body_max,
    );
    try std.testing.expectEqualSlices(u8, "hello", spaced.complete.body);
    const twice = parse_request(
        "POST /x HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello",
        body_max,
    );
    try std.testing.expectEqualSlices(u8, "hello", twice.complete.body);
    const visible = parse_request(
        "GET /a%20b?q=~!$&'()*+,;=:@[]{}|^`<>\"#\xc3\xa9 HTTP/1.1\r\n\r\n",
        body_max,
    );
    try std.testing.expect(visible == .complete);
}

test "Request.of: which client a request is, with an engine and without" {
    const page = "0123456789abcdef0123456789abcdef";
    const head = "GET /x HTTP/1.1\r\n";
    const Case = struct { request: []const u8, built: Client, plain: Client, order: u32 };
    const cases = [_]Case{
        .{ .request = head ++ "\r\n", .built = .navigation, .plain = .navigation, .order = 0 },
        .{
            .request = head ++ dispatch_header_name ++ ": " ++ page ++ " 3\r\n\r\n",
            .built = .{ .engine_call = undefined },
            .plain = .navigation,
            .order = 3,
        },
        .{
            .request = head ++ dispatch_header_name ++ ": " ++ page ++ " 0\r\n" ++
                stream_header_name ++ ": 1\r\n\r\n",
            .built = .{ .engine_stream = undefined },
            .plain = .navigation,
            .order = 0,
        },
    };
    for (cases) |case| {
        const parsed = parse_request(case.request, body_max).complete;
        const built = Request.of(&parsed, true);
        const plain = Request.of(&parsed, false);
        const Tag = std.meta.Tag(Client);
        try std.testing.expectEqual(@as(Tag, case.built), @as(Tag, built.client));
        try std.testing.expectEqual(@as(Tag, case.plain), @as(Tag, plain.client));
        // The order of dispatch is the header's, with or without an engine.
        try std.testing.expectEqual(case.order, built.dispatch.order);
        try std.testing.expectEqual(case.order, plain.dispatch.order);
        try std.testing.expect(plain.client.engine() == null);
        if (built.client.engine()) |engine| {
            try std.testing.expectEqual(case.order, engine.order);
            try std.testing.expectEqual(built.client == .engine_stream, engine.stream);
        }
        try std.testing.expect(!built.close);
    }
    // What a request asks of its connection: the parser's reading.
    const closes = [_]struct { request: []const u8, close: bool }{
        .{ .request = "GET / HTTP/1.1\r\nConnection: close\r\n\r\n", .close = true },
        .{ .request = "GET / HTTP/1.0\r\n\r\n", .close = true },
        .{ .request = "GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n", .close = false },
        .{ .request = "GET / HTTP/1.1\r\n\r\n", .close = false },
    };
    for (closes) |case| {
        const parsed = parse_request(case.request, body_max).complete;
        try std.testing.expectEqual(case.close, Request.of(&parsed, false).close);
    }
}
