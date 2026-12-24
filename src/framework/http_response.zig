const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const auth = @import("auth.zig");
const http = @import("http.zig");
const sse = @import("sse.zig");
const message = @import("message.zig");
const kissly = @import("kissly.zig");
const Identity = message.Identity;
const SessionChange = message.SessionChange;

/// HTTP response location in the send buffer.
pub const Response = struct {
    /// Byte offset into send_buf where the response starts.
    offset: u32,
    /// Total response length (headers + body).
    len: u32,
    /// What the response asks of its connection once sent: its own
    /// wish, whatever the request's (`After`).
    after: After,
};

/// What a response asks of its connection once it is sent. A response
/// with no Content-Length (an event) and a failure page ask it closed;
/// a page with its length lets it be kept. The request has a wish too
/// (`http.Request.close`): the connection combines the two, in one
/// place (`ConnectionType.set_response`), and a response written to be
/// kept that will be closed is made to say so (`close_instead`).
pub const After = enum { keep, close };

const header_connection = "\r\nConnection: ";
const header_keep_alive = "keep-alive";
const header_close = "close";

/// The response `backfill_headers` wrote into `send_buf`, saying
/// `Connection: close` in place of `Connection: keep-alive`: for a
/// request that asked its connection closed, so that the header says
/// what the server does. The headers before the value move five bytes
/// towards the body; nothing after it moves. Where the value is, is
/// `backfill_headers`' layout: the status line, the content type and
/// the Content-Length's digits, none of them searched for.
pub fn close_instead(send_buf: []u8, response: Response) Response {
    assert(response.after == .keep);
    comptime assert(header_keep_alive.len > header_close.len);
    const shift = header_keep_alive.len - header_close.len;
    const digits_at = response.offset + backfill_status_line.len +
        backfill_content_type.len + backfill_length_prefix.len;
    var value_at: usize = digits_at;
    while (send_buf[value_at] >= '0' and send_buf[value_at] <= '9') value_at += 1;
    assert(value_at > digits_at);
    assert(value_at <= digits_at + 10);
    // Pair: `backfill_headers` wrote the header here.
    assert(stdx.equal_bytes(
        [header_connection.len]u8,
        send_buf[value_at..][0..header_connection.len],
        header_connection[0..header_connection.len],
    ));
    value_at += header_connection.len;
    assert(stdx.equal_bytes(
        [header_keep_alive.len]u8,
        send_buf[value_at..][0..header_keep_alive.len],
        header_keep_alive[0..header_keep_alive.len],
    ));
    stdx.copy_right(
        .exact,
        u8,
        send_buf[response.offset + shift .. value_at + shift],
        send_buf[response.offset..value_at],
    );
    stdx.copy_disjoint(
        .exact,
        u8,
        send_buf[value_at + shift ..][0..header_close.len],
        header_close,
    );
    return .{
        .offset = @intCast(response.offset + shift),
        .len = @intCast(response.len - shift),
        .after = .close,
    };
}

/// Reserve space for HTTP headers so we can backfill Content-Length.
/// "HTTP/1.1 200 OK\r\n" (17) +
/// "Content-Type: text/html; charset=utf-8\r\n" (40) +
/// "Content-Length: NNNNNN\r\n" (24 for the 6 digits of a large
/// buffer's page; 28 for the 10 of any u32) +
/// "Cache-Control: no-cache\r\n" (25) +
/// "Connection: keep-alive\r\n" (24) +
/// "Set-Cookie: __Host-tiger_id=...;...\r\n" (`auth.set_cookie_header_max`,
/// 235) + "\r\n" (2) = 371 at most (a Content-Length of 10 digits), and
/// for a document of the browser's engine its policy
/// (`kissly.policy_header`, 80): 451. Rounded up to 512, as
/// `docs/plans/client-travel.md` (section 3) has it: room for one more
/// header without moving every budget again. Checked below.
pub const header_reserve: u32 = 512;

comptime {
    // The longest headers `backfill_headers` writes fit the reserve,
    // whatever the body's length (a u32 has at most 10 digits) and
    // whichever cookie: so a page of either buffer has the same reserve.
    const headers_max = "HTTP/1.1 200 OK\r\n".len +
        "Content-Type: text/html; charset=utf-8\r\n".len +
        "Content-Length: ".len + 10 + "\r\nConnection: keep-alive\r\n".len +
        "Cache-Control: no-cache\r\n".len +
        auth.set_cookie_header_max + "\r\n".len;
    assert(headers_max == 371);
    assert(headers_max + kissly.policy_header.len == 451);
    assert(headers_max + kissly.policy_header.len <= header_reserve);
}

/// The buffer a response is encoded into: a connection's own
/// (`http.send_buf_max`), or a large one it borrowed from the pool
/// allocated at startup (`http.response_large_max`, `response_pool.zig`).
pub const ResponseBuffer = enum {
    connection,
    large,

    pub fn size(buffer: ResponseBuffer) u32 {
        return switch (buffer) {
            .connection => http.send_buf_max,
            .large => http.response_large_max,
        };
    }
};

/// The most bytes of page one response can carry: what is left of the
/// buffer it is encoded into once the response's own bytes are in it.
///
/// - A full page: the header reserve before the body (512, which holds
///   the longest headers with a cookie and the engine's policy).
/// - A Datastar request: the event stream's headers with room for the
///   longest cookie (`sse.headers_max`, 352), then one patch event's
///   framing around the page (`sse.patch_event_overhead`, 48). That is
///   for a page of one line: every line break in it adds a data line's
///   prefix (`sse.patch_event_line_overhead`, 15 bytes; 14 for a CR LF),
///   so a Datastar page's room depends on what it holds, and
///   `page_fits` is the check. This bound is the necessary half of it.
///
/// The largest page, in bytes, for each (for Datastar, of one line):
///
/// | buffer                 | full page            | Datastar                  |
/// |------------------------|----------------------|---------------------------|
/// | connection's, 65,536   | 65,536-512 = 65,024  | 65,536-352-48 = 65,136    |
/// | large, 131,072         | 131,072-512 = 130,560| 131,072-352-48 = 130,672  |
///
/// A sidecar's page is held to the smallest of every form's,
/// `answer_page_max` (130,320), by the SDK.
///
/// No length on the way is narrower than 32 bits: the response's offset
/// and length (`Response`), the connection's send positions, and
/// Content-Length, formatted from a u32 (6 digits here). The event
/// stream carries no length.
///
/// Why these buffers: `http.send_buf_max` (64 KiB per connection, a
/// benchmarked decision) and `http.response_large_max` (128 KiB,
/// borrowed by a sidecar's page over 64 KiB) say why.
///
/// What a page over it gets, and who checks (`page_fits` for each): a
/// sidecar's page that does not fit a large buffer is refused with its
/// whole handle answer when the server reads the RESULT, before any of
/// its writes are applied (`server.zig`, `page_refused`); one that fits
/// a large buffer and not the connection's borrows one, or is refused
/// the same way when all are held. The SDK refuses at the render a
/// page over the large full-page budget (`answer.ts`, `page_max` in the
/// vectors): the CALL does not say whether the request is Datastar's,
/// so a Datastar page within that budget that does not fit once
/// encoded is the server's to refuse alone.
///
/// Native handlers have the connection's budget only, and borrow
/// nothing: a native page is rendered straight into the connection's
/// own buffer (`render_buf_for_response` in `src/app.zig`) and its size
/// is bounded by the project at compile time (`list_max` in the shop's
/// `message.zig`); one over it still stops the server, in the HTML
/// writer or in `encode_response`.
pub fn page_max(buffer: ResponseBuffer, is_datastar_request: bool) u32 {
    const datastar_reserve: u32 = sse.headers_max + sse.patch_event_overhead;
    return if (is_datastar_request)
        buffer.size() - datastar_reserve
    else
        buffer.size() - header_reserve;
}

/// The most bytes of page a handle answer can carry: the page of one
/// line that every form of answer delivers from a large buffer, the
/// smallest of their budgets. The CALL does not say which form its
/// request is answered in, so the SDK holds a render's html to this one
/// number (`page_max` in the generated protocol constants), and the
/// server takes a page of one line at it in every form:
///
/// | form                    | budget in a large buffer, one line       |
/// |-------------------------|------------------------------------------|
/// | a full page             | 131,072-512 = 130,560                    |
/// | Datastar's event        | 131,072-352-48 = 130,672                 |
/// | the engine's event      | 131,072-352-102 = 130,618                |
/// | the engine's document   | 131,072-512-240 = 130,320 (live; 130,325)|
///
/// What the SDK cannot see stays the server's to refuse, as the
/// render's failure (nothing applied, the sidecar kept): a page of many
/// lines whose lines' framing does not fit (Datastar's and the engine's
/// events give each line a data line of its own), and a live page's
/// document or event over a stream's event (`engine_stream_event_max`).
/// A page over this one number broke the protocol: the SDK refuses it at
/// the render, the server where it reads the answer
/// (`sidecar_answer.zig`, `items_read`), whatever the form. Before the
/// engine this was 130,672, Datastar's budget, and a full page between
/// 130,561 and 130,672 passed the SDK and failed at the server.
pub const answer_page_max: u32 = @min(
    @min(page_max(.large, false), page_max(.large, true)),
    @min(engine_event_page_max, engine_document_page_max),
);

/// The html of one item of one line that the engine's call event holds
/// in a large buffer: the event's headers, its head and stamp, the
/// item's data line.
const engine_event_page_max: u32 = http.response_large_max - sse.headers_max -
    (kissly.event_empty_size + kissly.html_line_overhead);

/// The same for a navigation's document, live (the longer script): the
/// header reserve, the document's wrapping and its answer script.
const engine_document_page_max: u32 = http.response_large_max - header_reserve -
    @as(u32, @intCast(kissly.document_size(&.{.{ .kind = .html, .bytes = "" }}, true)));

comptime {
    assert(answer_page_max == 130_320);
    assert(answer_page_max == engine_document_page_max);
    assert(engine_event_page_max == 130_618);
    // At the limit, a page of one line fits every form.
    assert(answer_page_max <= page_max(.large, false));
    assert(answer_page_max <= page_max(.large, true));
}

/// Whether `page` fits the response it is for, in `buffer`, once
/// encoded: a full page within `page_max`; a Datastar page as its
/// patch event (`sse.patch_event_size`, one data line per line of the
/// page) within what the event stream's headers leave of the buffer.
///
/// The worst case is a Datastar page of only line breaks (LF or CR),
/// each byte a line of its own, 16 bytes in the event: such a page fits
/// up to 4,071 bytes in a connection's buffer and 8,167 in a large one,
/// where a page of one line fits up to 65,136 and 130,672. A page that
/// does not fit is refused whole, as any page over its budget is (the
/// callers: `server.zig`, `commit_render` for a native page,
/// `page_refused` and `page_buffer_reserve` for a sidecar's), never cut:
/// `encode_response` (`src/app.zig`) stops the server on one.
///
/// What it costs: a Datastar page is read once to count its line
/// breaks, at most 128 KiB, per check. A full page is not read.
pub fn page_fits(buffer: ResponseBuffer, is_datastar_request: bool, page: []const u8) bool {
    if (!is_datastar_request) return page.len <= page_max(buffer, false);
    // A page longer than the one-line bound cannot fit: no need to read it.
    if (page.len > page_max(buffer, true)) return false;
    const event_max = buffer.size() - sse.headers_max;
    return sse.patch_event_size(page) <= event_max;
}

comptime {
    // Each subtrahend fits, so a budget regression fails to build
    // rather than underflowing at runtime (TB's `message_buffer.zig`
    // shape: comptime asserts guard a specific unsafe operation).
    assert(http.send_buf_max > header_reserve);
    assert(http.send_buf_max > sse.headers_max + sse.patch_event_overhead);
    assert(page_max(.connection, false) == 65_024);
    assert(page_max(.connection, true) == 65_136);
    assert(page_max(.large, false) == 130_560);
    assert(page_max(.large, true) == 130_672);
    // A large page is one a connection's buffer cannot hold.
    assert(page_max(.large, false) > page_max(.connection, true));
    // The worst case of `page_fits`: a Datastar page of only line
    // breaks, 16 bytes each in the event. The largest such page that
    // fits, and one byte more that does not.
    const line_break_event_bytes = sse.patch_event_line_overhead + 1;
    for ([_]ResponseBuffer{ .connection, .large }, [_]u32{ 4_071, 8_167 }) |buffer, breaks_max| {
        const event_max = buffer.size() - sse.headers_max;
        assert(sse.patch_event_overhead + line_break_event_bytes * breaks_max <= event_max);
        assert(sse.patch_event_overhead + line_break_event_bytes * (breaks_max + 1) > event_max);
    }
    // The event stream's headers keep 256 bytes for a cookie
    // (`sse.headers_max`): the longest the server writes fits.
    const sse_headers_without_cookie = sse.headers_max - 256;
    assert(auth.set_cookie_header_max <= 256);
    assert(sse_headers_without_cookie + auth.set_cookie_header_max <= sse.headers_max);
    // And, after the longest cookie, the `retry` event an answer to a
    // request that polls begins with (`sse.encode_headers`): no
    // answer's budget is less for it.
    assert(sse_headers_without_cookie + auth.set_cookie_header_max + sse.retry_event_max <=
        sse.headers_max);
}

/// The most bytes of page a stream's event carries, for a page of one
/// line: what a connection's own buffer (`http.send_buf_max`) leaves
/// once the answer that opens a stream is in it, the longest of its
/// parts (`sse.encode_stream_open`): the headers with room for the
/// longest cookie and the chunk's size line (`sse.stream_event_offset`,
/// 391), the event's framing (`sse.patch_event_overhead`, 48) and the
/// chunk's CR LF. 65,536 - 391 - 48 - 2 = 65,095.
///
/// One bound for every event of a stream, its first or a later one: a
/// page fits a stream or does not, whenever it is rendered. A stream
/// never borrows a large buffer (`response_pool.zig`): one per stream
/// would be held for the stream's whole life.
pub const stream_page_max: u32 = http.send_buf_max - sse.stream_event_offset -
    sse.patch_event_overhead - sse.stream_chunk_tail.len;

/// Whether `page` fits an event of a stream once encoded, beside
/// `page_fits` for an answer that is not a stream: its patch event
/// (one data line per line of the page) and the chunk around it, after
/// a stream's headers, within a connection's own buffer. The caller is
/// the server, before it sends a stream's page: one that does not fit
/// is a render that failed (`docs/internal/decision-live-updates.md`, "Failure").
/// `connection.zig` stops the server on one that reaches it.
///
/// The worst case is a page of only line breaks, 16 bytes each in the
/// event: such a page fits up to 4,068 bytes, where a page of one line
/// fits up to 65,095.
///
/// What it costs: a page within `stream_page_max` is read once to
/// count its line breaks, at most 64 KiB.
pub fn stream_page_fits(page: []const u8) bool {
    // A page longer than the one-line bound cannot fit: no need to read it.
    if (page.len > stream_page_max) return false;
    return sse.patch_event_size(page) <= stream_event_max;
}

/// The most bytes of a stream's event: what a connection's buffer
/// leaves after the headers, the chunk's size line and its CR LF.
const stream_event_max = http.send_buf_max - sse.stream_event_offset - sse.stream_chunk_tail.len;

comptime {
    assert(sse.stream_event_offset == 391);
    assert(stream_page_max == 65_095);
    assert(stream_page_max == stream_event_max - sse.patch_event_overhead);
    // The worst case of `stream_page_fits`: a page of only line breaks,
    // 16 bytes each in the event. The largest such page that fits, and
    // one byte more that does not.
    const line_break_event_bytes = sse.patch_event_line_overhead + 1;
    assert(sse.patch_event_overhead + line_break_event_bytes * 4_068 <= stream_event_max);
    assert(sse.patch_event_overhead + line_break_event_bytes * 4_069 > stream_event_max);
    // A stream's page is one a connection's buffer holds as a Datastar
    // answer that is not a stream, too: a stream's framing is the larger.
    assert(stream_page_max < page_max(.connection, true));
    // The stream's headers keep 256 bytes for a cookie, as an SSE
    // answer's (`sse.stream_headers_max`): the longest the server
    // writes fits.
    assert(auth.set_cookie_header_max <= 256);
    // Every chunk a connection's buffer holds has a size of at most
    // five hex digits (`sse.stream_chunk_head_max`).
    assert(http.send_buf_max < 1 << 20);
}

// =====================================================================
// The browser engine's answers (`kissly.zig`), measured on the items as
// the sidecar sent them, before any write of the answer is applied
// (`docs/plans/client-travel.md`, section 4). The budgets are a page's:
// a call's event and a document in a connection's own buffer or a large
// one borrowed; a live event, and a live operation's document, in a
// connection's own.
// =====================================================================

/// The bytes a call's answer takes in its buffer: the event stream's
/// headers with room for the longest cookie (`sse.headers_max`), then
/// its one event.
pub fn engine_event_size(items: []const kissly.Item) usize {
    return sse.headers_max + kissly.event_size(items);
}

/// The bytes a document's answer takes: the header reserve, then the
/// document and its script.
pub fn engine_document_size(items: []const kissly.Item, live: bool) usize {
    return header_reserve + kissly.document_size(items, live);
}

/// The bytes a live event takes after a stream's headers and the
/// chunk's size line: the event and the chunk's CR LF. Within
/// `stream_event_max` for a live operation's every answer: its events,
/// and its document at the navigation too, so that a page that loads is
/// a page whose updates fit (section 3).
pub fn engine_stream_event_fits(items: []const kissly.Item) bool {
    return kissly.event_size(items) <= stream_event_max;
}

/// The most bytes of a live event: `stream_event_max`, for messages.
pub const engine_stream_event_max = stream_event_max;

/// Write HTTP headers right-aligned into the reserved space before the body.
/// Always 200 OK — see decisions/always-200.md. `policy`: a document of
/// the browser's engine, sent with its Content-Security-Policy
/// (`kissly.policy_header`).
pub fn backfill_headers(
    send_buf: []u8,
    body_len: usize,
    set_cookie_header: ?[]const u8,
    policy: bool,
) Response {
    // Build headers into a stack buffer.
    var hdr_buf: [header_reserve]u8 = undefined;
    var pos: usize = 0;

    const status_line = backfill_status_line;
    stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..status_line.len], status_line);
    pos += status_line.len;

    const content_type = backfill_content_type;
    stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..content_type.len], content_type);
    pos += content_type.len;

    const cl_prefix = backfill_length_prefix;
    stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..cl_prefix.len], cl_prefix);
    pos += cl_prefix.len;

    var cl_buf: [10]u8 = undefined;
    const cl_str = stdx.format_u32(&cl_buf, @intCast(body_len));
    stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..cl_str.len], cl_str);
    pos += cl_str.len;

    const conn_cache = header_connection ++ header_keep_alive ++ "\r\n" ++
        "Cache-Control: no-cache\r\n";
    stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..conn_cache.len], conn_cache);
    pos += conn_cache.len;

    if (set_cookie_header) |cookie_hdr| {
        assert(cookie_hdr.len > 0);
        assert(cookie_hdr.len <= auth.set_cookie_header_max);
        stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..cookie_hdr.len], cookie_hdr);
        pos += cookie_hdr.len;
    }

    if (policy) {
        const header = kissly.policy_header;
        stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..header.len], header);
        pos += header.len;
    }

    const crlf = "\r\n";
    stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..crlf.len], crlf);
    pos += crlf.len;

    assert(pos <= header_reserve);

    // Copy headers right-aligned so they abut the body.
    const start = header_reserve - pos;
    stdx.copy_disjoint(.exact, u8, send_buf[start..][0..pos], hdr_buf[0..pos]);

    return .{
        .offset = @intCast(start),
        .len = @intCast(pos + body_len),
        .after = .keep,
    };
}

// What `backfill_headers` writes before the Content-Length's digits:
// `close_instead` finds the `Connection` header by them.
const backfill_status_line = "HTTP/1.1 200 OK\r\n";
const backfill_content_type = "Content-Type: text/html; charset=utf-8\r\n";
const backfill_length_prefix = "Content-Length: ";

/// Formatted Set-Cookie header value.
pub const CookieHeader = struct {
    buf: [auth.set_cookie_header_max]u8,
    len: u8,

    comptime {
        assert(auth.set_cookie_header_max <= std.math.maxInt(u8));
    }

    pub fn slice(self: *const CookieHeader) []const u8 {
        return self.buf[0..self.len];
    }
};

/// The Set-Cookie header a response carries: the request's identity
/// with the handle's session change applied, signed, stamped with
/// `identity.issued_ms`. Zero-length when the cookie the browser sent
/// stays right: a visitor it already had, a session still valid, and no
/// change to this browser's session (a plain revoke changes none). A
/// new visitor, and one whose session was over (`user_ended`), get one
/// whatever the handle answered. Signing out keeps the visitor and
/// writes the user id zero.
///
/// Called only for an answer whose session change took effect: after
/// the commit (a handler's page, or the page for writes saved and not
/// shown). A page for a request that failed passes `.none`.
pub fn format_cookie_header(
    identity: *const Identity,
    session: SessionChange,
    secret_key: *const [auth.key_length]u8,
) CookieHeader {
    assert(identity.visitor != 0);
    assert(identity.issued_ms > 0);
    if (identity.cookie_stale()) assert(identity.user == 0);
    var result = CookieHeader{ .buf = undefined, .len = 0 };

    const changes = session.changes_browser();
    if (!changes and !identity.cookie_stale()) return result;
    const user: u128 = if (changes) session.user_after() else identity.user;
    if (session == .sign_in or session == .revoke_sign_in) assert(user != 0);

    const hdr = auth.format_set_cookie_header(
        &result.buf,
        .{ .visitor = identity.visitor, .user = user, .issued_ms = identity.issued_ms },
        secret_key,
    );
    assert(hdr.len == auth.set_cookie_header_max);
    result.len = @intCast(hdr.len);
    return result;
}

test "close_instead: a kept response says close, and nothing else of it changes" {
    // Every length of Content-Length's digits, with and without the
    // cookie and the policy: the response `close_instead` leaves is the
    // one `backfill_headers` wrote, its `keep-alive` read as `close`.
    const allocator = std.testing.allocator;
    const buffer = try allocator.alloc(u8, http.response_large_max);
    defer allocator.free(buffer);

    const expected = try allocator.alloc(u8, http.response_large_max);
    defer allocator.free(expected);

    var cookie: [auth.set_cookie_header_max]u8 = undefined;
    @memset(&cookie, 'c');
    const body_most = http.response_large_max - header_reserve;
    const body_lens = [_]usize{ 0, 9, 10, 99, 100, 12_345, body_most };
    for (body_lens) |body_len| {
        for ([_]bool{ false, true }) |with_cookie| {
            for ([_]bool{ false, true }) |policy| {
                for (buffer[header_reserve..][0..body_len], 0..) |*byte, index| {
                    byte.* = @truncate(index);
                }
                const kept = backfill_headers(
                    buffer,
                    body_len,
                    if (with_cookie) &cookie else null,
                    policy,
                );
                try std.testing.expectEqual(After.keep, kept.after);
                const kept_bytes = buffer[kept.offset..][0..kept.len];
                const keep_text = header_connection ++ header_keep_alive ++ "\r\n";
                const close_text = header_connection ++ header_close ++ "\r\n";
                const keeps = std.mem.count(u8, kept_bytes, keep_text);
                try std.testing.expectEqual(@as(usize, 1), keeps);
                const expected_len = std.mem.replacementSize(u8, kept_bytes, keep_text, close_text);
                _ = std.mem.replace(u8, kept_bytes, keep_text, close_text, expected);

                const closed = close_instead(buffer, kept);
                try std.testing.expectEqual(After.close, closed.after);
                try std.testing.expectEqual(expected_len, closed.len);
                try std.testing.expectEqual(kept.offset + kept.len, closed.offset + closed.len);
                try std.testing.expectEqualSlices(
                    u8,
                    expected[0..expected_len],
                    buffer[closed.offset..][0..closed.len],
                );
            }
        }
    }
}
