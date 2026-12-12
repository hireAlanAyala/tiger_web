//! Render fuzzer — exercises `app.encode_response` over the full
//! cross-product of (Status, SessionAction, identity (new visitor or not, signed in or not),
//! is_datastar_request, html size). Sim tests cover the realistic
//! combinations; this hits the cross-product including the boundary
//! shapes a real handler would never produce.
//!
//! Why: render is the encode side of the network boundary. Today the
//! HTML payload has little user-controlled content, so the value is
//! lower than `codec_fuzz` — but as soon as user-controlled strings
//! flow into HTML (seller-edited product names, search-result
//! rendering of user queries), this fuzzer is the test that catches
//! framing/escape regressions before they ship.
//!
//! Invariants asserted:
//!   - Output `Response.offset + len <= send_buf.len` and `len > 0`.
//!   - The status echoed back matches what the caller passed.
//!   - For non-Datastar responses: the `\r\n\r\n` header terminator
//!     appears, and the content-length header value matches the
//!     bytes that actually follow it. (Offset can be non-zero — the
//!     full-page path right-aligns headers into the reserved prefix
//!     so they abut the body, see http_response.backfill_headers.)
//!   - For Datastar responses: offset is zero (SSE writes from the
//!     start of the buffer), `keep_alive == false`, and the wire
//!     begins with the HTTP status line. The event, read back as the
//!     browser reads it (`sse.read_event_value`), is the page with each
//!     line break (CR LF, CR or LF) as LF, and its size is the one this
//!     file works out on its own (`patch_event_size_model`).
//!
//! HTML shapes are bounded to the body budget — generating html
//! larger than the budget is a separate, panicking contract that
//! `sim` already covers (handlers must not over-render). A Datastar
//! page's budget depends on its line breaks: a page rolled that does
//! not fit once encoded is checked to be refused (`page_fits` false,
//! and the model agrees), then cut shorter until it fits, and encoded.

const std = @import("std");
const assert = std.debug.assert;
const message = @import("project").message;
const app = @import("app.zig");
const http = @import("framework/http.zig");
const auth = @import("framework/auth.zig");
const sse = @import("framework/sse.zig");
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const PRNG = @import("stdx").PRNG;

const log = std.log.scoped(.fuzz);

const Counters = struct {
    iterations: u64 = 0,
    datastar_count: u64 = 0,
    fullpage_count: u64 = 0,
    large_count: u64 = 0,
    with_cookie: u64 = 0,
    /// Datastar pages that did not fit once encoded (`page_fits` false).
    datastar_refused: u64 = 0,
    /// Datastar pages encoded with more than one line.
    datastar_multi_line: u64 = 0,
};

pub fn main(_: std.mem.Allocator, args: FuzzArgs) !void {
    const seed = args.seed;
    const events_max = args.events_max orelse 50_000;
    var prng = PRNG.from_seed(seed);

    // A buffer of either size: a connection's own, or a large one a
    // sidecar's page borrows. Encoded into a slice of the size rolled.
    var send_buf: [http.response_large_max]u8 = undefined;
    var html_buf: [http.response_large_max]u8 = undefined;
    var key: [auth.key_length]u8 = undefined;
    var counters: Counters = .{};

    for (0..events_max) |_| {
        iteration(&prng, &send_buf, &html_buf, &key, &counters);
    }

    log.info("Render fuzz done: iterations={d} datastar={d} fullpage={d} cookie={d} " ++
        "datastar_refused={d} datastar_multi_line={d}", .{
        counters.iterations,       counters.datastar_count,
        counters.fullpage_count,   counters.with_cookie,
        counters.datastar_refused, counters.datastar_multi_line,
    });
    assert(counters.iterations == events_max);
    // Generator-coverage gate — see codec_fuzz for rationale. At
    // tiny sample sizes a legit run can land entirely on one branch.
    if (events_max >= 100) {
        assert(counters.datastar_count > 0);
        assert(counters.fullpage_count > 0);
        assert(counters.large_count > 0);
        assert(counters.datastar_refused > 0);
        assert(counters.datastar_multi_line > 0);
    }
}

const Input = struct {
    status: message.Status,
    session: message.SessionAction,
    is_datastar: bool,
    identity: message.Identity,
    html_len: usize,
};

/// Roll random inputs and fill `key` + `html_buf[0..html_len]` with
/// random bytes. Centralises the constraints (a visitor never zero, a
/// new visitor signed out, a sign-in's user non-zero,
/// html_len within the budget for the chosen response type).
fn generate_input(
    prng: *PRNG,
    key: *[auth.key_length]u8,
    html_buf: []u8,
    send_buf_len: usize,
) Input {
    const is_datastar = prng.range_inclusive(u32, 0, 1) == 1;
    const buffer: app.ResponseBuffer =
        if (send_buf_len == http.response_large_max) .large else .connection;
    assert(send_buf_len == buffer.size());
    const max_html_len = app.response_body_max(buffer, is_datastar);
    // The largest page is where the framing and the cookie leave no
    // room: rolled often, not left to a uniform draw's luck.
    const html_len = if (prng.chance(.{ .numerator = 1, .denominator = 8 }))
        max_html_len
    else
        prng.range_inclusive(usize, 0, max_html_len);
    // Line breaks matter to a Datastar page (each line is a data line
    // of its own): one page in four is made mostly of them and of the
    // bytes beside them in an event (`d`, `:`, space), the rest random.
    // Such a page is at most 16 KiB: a Datastar page of only line
    // breaks fits up to 4,071 and 8,167 bytes (`page_fits`), so this
    // rolls both sides of either, and keeps smoke fast.
    var page_len = html_len;
    if (prng.chance(.{ .numerator = 1, .denominator = 4 })) {
        page_len = @min(html_len, 16 * 1024);
        const alphabet = "\r\n\r\n\r\nda: <>";
        for (html_buf[0..page_len]) |*b| b.* = alphabet[prng.index(alphabet)];
    } else {
        prng.fill(html_buf[0..page_len]);
    }
    for (key) |*b| b.* = prng.int(u8);
    return .{
        .status = random_status(prng),
        .session = random_session(prng),
        .is_datastar = is_datastar,
        .identity = random_identity(prng),
        .html_len = page_len,
    };
}

/// One fuzz iteration: generate random inputs within the budget,
/// dispatch encode_response, run all wire-shape assertions.
fn iteration(
    prng: *PRNG,
    send_buf_large: *[http.response_large_max]u8,
    html_buf: *[http.response_large_max]u8,
    key: *[auth.key_length]u8,
    counters: *Counters,
) void {
    // A large buffer one time in four: what a sidecar's page over a
    // connection's own borrows (`response_pool.zig`).
    const large = prng.chance(.{ .numerator = 1, .denominator = 4 });
    const send_buf = if (large) send_buf_large[0..] else send_buf_large[0..http.send_buf_max];
    if (large) counters.large_count += 1;
    var input = generate_input(prng, key, html_buf, send_buf.len);
    const buffer: app.ResponseBuffer = if (large) .large else .connection;
    if (input.is_datastar) {
        input.html_len = datastar_page_fitted(buffer, html_buf[0..input.html_len], counters);
    }

    const result = app.encode_response(
        input.status,
        html_buf[0..input.html_len],
        send_buf,
        input.is_datastar,
        &input.identity,
        input.session,
        key,
    );

    // Status round-trips unchanged.
    assert(result.status == input.status);
    // Response fits within the buffer.
    assert(result.response.len > 0);
    assert(@as(usize, result.response.offset) + result.response.len <= send_buf.len);

    const wire_start: usize = result.response.offset;
    const wire_end: usize = wire_start + result.response.len;
    const wire = send_buf[wire_start..wire_end];

    if (input.is_datastar) {
        assert_datastar_response(wire, html_buf[0..input.html_len], result);
        counters.datastar_count += 1;
        const page = html_buf[0..input.html_len];
        if (std.mem.indexOfAny(u8, page, "\r\n") != null) counters.datastar_multi_line += 1;
    } else {
        assert_full_page_response(wire, html_buf[0..input.html_len], result);
        counters.fullpage_count += 1;
    }

    // Cookie pair-assertion: appears iff caller asked for one, and
    // names the visitor and the user the session change leaves.
    const cookie_prefix = "\r\nSet-Cookie: " ++ auth.cookie_name ++ "=";
    const cookie_at = std.mem.indexOf(u8, wire, cookie_prefix);
    // A plain revoke changes no cookie of this browser.
    const wanted_cookie = input.identity.cookie_stale() or input.session.changes_browser();
    if (wanted_cookie) {
        const value_start = cookie_at.? + cookie_prefix.len;
        const value = wire[value_start..][0..auth.cookie_value_max];
        const cookie = auth.verify_cookie(value, key).?;
        assert(cookie.visitor == input.identity.visitor);
        assert(cookie.issued_ms == input.identity.issued_ms);
        assert(cookie.user == switch (input.session) {
            .none, .revoke => input.identity.user,
            .sign_in, .revoke_sign_in => |user| user,
            .sign_out => 0,
        });
        counters.with_cookie += 1;
    } else {
        assert(cookie_at == null);
    }

    // Header injection — runs on both SSE and full-page paths.
    assert_no_header_injection(wire);

    counters.iterations += 1;
}

/// The length of a Datastar page that fits its response once encoded.
/// A page rolled that does not fit is refused (`page_fits` false, and
/// this file's own model of the event's size agrees it is over), then
/// cut to half until it fits.
fn datastar_page_fitted(
    buffer: app.ResponseBuffer,
    page: []const u8,
    counters: *Counters,
) usize {
    const event_max = buffer.size() - sse.headers_max;
    var page_len = page.len;
    if (!app.response_page_fits(buffer, true, page)) {
        counters.datastar_refused += 1;
        assert(page.len > app.response_body_max(buffer, true) or
            patch_event_size_model(page) > event_max);
        while (!app.response_page_fits(buffer, true, page[0..page_len])) page_len /= 2;
    }
    assert(patch_event_size_model(page[0..page_len]) <= event_max);
    return page_len;
}

/// The size of a page's patch event, worked out byte by byte apart
/// from `sse.zig`: the head (31), then for each line the prefix (15),
/// its bytes and an LF, then the blank line. A line ends at CR LF, CR
/// or LF.
fn patch_event_size_model(page: []const u8) usize {
    const head = "event: datastar-patch-elements\n".len;
    const prefix = "data: elements ".len;
    var size: usize = head + prefix;
    var index: usize = 0;
    while (index < page.len) : (index += 1) {
        switch (page[index]) {
            '\r' => {
                if (index + 1 < page.len and page[index + 1] == '\n') index += 1;
                size += 1 + prefix;
            },
            '\n' => size += 1 + prefix,
            else => size += 1,
        }
    }
    return size + "\n\n".len;
}

/// Datastar/SSE response wire-shape assertions, and the page read back.
fn assert_datastar_response(
    wire: []const u8,
    page: []const u8,
    result: app.CommitResult,
) void {
    // SSE writes from offset 0 (Connection: close, no header reserve).
    assert(result.response.offset == 0);
    assert(!result.response.keep_alive);
    assert(starts_with(wire, "HTTP/1.1 200 OK"));
    // Header terminator must exist — otherwise the client never sees
    // a header block end and assert_no_header_injection silently
    // no-ops (returns early when `\r\n\r\n` isn't found).
    const term = std.mem.indexOf(u8, wire, "\r\n\r\n").?;
    const stream = wire[term + 4 ..];
    // An empty page sends no event.
    if (page.len == 0) {
        assert(stream.len == 0);
        return;
    }
    assert(stream.len == patch_event_size_model(page));

    // Read back as the browser reads it: the page, each line break LF.
    var read_buf: [http.response_large_max]u8 = undefined;
    const read = sse.read_event_value(
        stream,
        "datastar-patch-elements",
        "elements",
        &read_buf,
    ).?;
    var read_index: usize = 0;
    var page_index: usize = 0;
    while (page_index < page.len) : (page_index += 1) {
        const byte = page[page_index];
        if (byte == '\r' and page_index + 1 < page.len and page[page_index + 1] == '\n') continue;
        assert(read[read_index] == if (byte == '\r') '\n' else byte);
        read_index += 1;
    }
    assert(read_index == read.len);
}

/// Full-page response wire-shape assertions.
fn assert_full_page_response(
    wire: []const u8,
    expected_body: []const u8,
    result: app.CommitResult,
) void {
    _ = result;
    assert(starts_with(wire, "HTTP/1.1 200 OK"));
    const term = std.mem.indexOf(u8, wire, "\r\n\r\n") orelse {
        @panic("render_fuzz: full-page response missing \\r\\n\\r\\n header terminator");
    };
    const body = wire[term + 4 ..];
    assert(body.len == expected_body.len);
    // Byte-equality: catches an encoder that writes a same-length-
    // but-wrong sequence (e.g., reads from the wrong html_buf offset).
    assert(std.mem.eql(u8, body, expected_body));
    const cl_value = find_header(wire[0..term], "Content-Length") orelse {
        @panic("render_fuzz: full-page response missing Content-Length");
    };
    const advertised = std.fmt.parseInt(usize, cl_value, 10) catch {
        @panic("render_fuzz: Content-Length value not a valid integer");
    };
    assert(advertised == expected_body.len);
}

fn random_status(prng: *PRNG) message.Status {
    const fields = @typeInfo(message.Status).@"enum".fields;
    const idx = prng.range_inclusive(usize, 0, fields.len - 1);
    inline for (fields, 0..) |f, i| {
        if (i == idx) return @enumFromInt(f.value);
    }
    unreachable;
}

fn random_session(prng: *PRNG) message.SessionAction {
    return switch (prng.enum_uniform(std.meta.Tag(message.SessionAction))) {
        .none => .none,
        // A user id of zero is never signed in (`format_cookie_header`
        // asserts it): the low bit forced.
        .sign_in => .{ .sign_in = prng.int(u128) | 1 },
        .sign_out => .sign_out,
        .revoke => .{ .revoke = prng.int(u128) | 1 },
        .revoke_sign_in => .{ .revoke_sign_in = prng.int(u128) | 1 },
    };
}

/// A visitor is never zero; a new visitor, or one whose session was
/// over, has nobody signed in. Stamped at any time a cookie can carry.
fn random_identity(prng: *PRNG) message.Identity {
    const is_new_visitor = prng.boolean();
    const user_ended = !is_new_visitor and prng.boolean();
    const anonymous = is_new_visitor or user_ended or prng.boolean();
    return .{
        .visitor = prng.int(u128) | 1,
        .user = if (anonymous) 0 else prng.int(u128) | 1,
        .is_new_visitor = is_new_visitor,
        .user_ended = user_ended,
        .issued_ms = @intCast(prng.range_inclusive(u64, 1, std.math.maxInt(i64))),
    };
}

fn starts_with(buf: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, buf, prefix);
}

/// Assert the response headers can't be injected into.
///
/// Two checks. Both are required; either alone is insufficient.
///
/// 1. **No bare `\r` or `\n` inside a line.** A lone CR or LF (not
///    paired) is invalid per RFC and indicates a value with control
///    bytes that escaped escaping.
///
/// 2. **Every line after the status line has a colon.** This is the
///    one that catches `\r\n` injection: a value containing `\r\n`
///    gets split by the iterator into two pieces, the first ending
///    where the injection started, the second being the trailing
///    suffix of the original value. The suffix has no colon. Status
///    line ("HTTP/1.1 200 OK") has no colon either, which is why this
///    rule starts from line 2.
///
/// Uses `splitSequence` rather than a hand-rolled walker (rounds 1-4
/// shipped a hand-rolled walker that dropped the last fragment because
/// the loop exited on "no more separators" instead of "no more
/// elements"). The library iterator yields all fragments including the
/// trailing one by contract.
fn assert_no_header_injection(wire: []const u8) void {
    const term = std.mem.indexOf(u8, wire, "\r\n\r\n") orelse return;
    const headers = wire[0..term];

    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    var line_index: u32 = 0;
    while (lines.next()) |line| : (line_index += 1) {
        for (line) |b| {
            assert(b != '\r');
            assert(b != '\n');
        }
        if (line_index > 0) {
            assert(std.mem.indexOf(u8, line, ":") != null);
        }
    }
}

/// Find a header value inside the headers blob (everything before the
/// `\r\n\r\n` terminator). Case-sensitive — render emits canonical
/// casing, so a fuzzer that requires the exact spelling is fine.
fn find_header(headers: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOf(u8, line, ":") orelse continue;
        if (!std.mem.eql(u8, line[0..colon], name)) continue;
        var val = line[colon + 1 ..];
        while (val.len > 0 and val[0] == ' ') val = val[1..];
        return val;
    }
    return null;
}
