const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const auth = @import("auth.zig");
const http = @import("http.zig");
const sse = @import("sse.zig");

/// HTTP response location in the send buffer.
pub const Response = struct {
    /// Byte offset into send_buf where the response starts.
    offset: u32,
    /// Total response length (headers + body).
    len: u32,
    /// Whether the connection can be reused.
    keep_alive: bool,
};

/// Reserve space for HTTP headers so we can backfill Content-Length.
/// "HTTP/1.1 200 OK\r\n" (17) +
/// "Content-Type: text/html; charset=utf-8\r\n" (40) +
/// "Content-Length: NNNNNN\r\n" (24 for the 6 digits of a large
/// buffer's page; 28 for the 10 of any u32) +
/// "Cache-Control: no-cache\r\n" (25) +
/// "Connection: keep-alive\r\n" (24) +
/// "Set-Cookie: tiger_id=...;...\r\n" (`auth.set_cookie_header_max`, 170) +
/// "\r\n" (2) = 306 at most.  Round up for safety; checked below.
pub const header_reserve: u32 = 384;

comptime {
    // The longest headers `backfill_headers` writes fit the reserve,
    // whatever the body's length (a u32 has at most 10 digits) and
    // whichever cookie: so a page of either buffer has the same reserve.
    const headers_max = "HTTP/1.1 200 OK\r\n".len +
        "Content-Type: text/html; charset=utf-8\r\n".len +
        "Content-Length: ".len + 10 + "\r\nConnection: keep-alive\r\n".len +
        "Cache-Control: no-cache\r\n".len +
        @max(auth.set_cookie_header_max, auth.clear_cookie_header_max) + "\r\n".len;
    assert(headers_max <= header_reserve);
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
/// - A full page: the header reserve before the body (384, which holds
///   the longest headers with a cookie).
/// - A Datastar request: the event stream's headers with room for the
///   longest cookie (`sse.headers_max`, 352), then one patch event's
///   framing around the page (`sse.patch_event_overhead`, 48).
///
/// The largest page, in bytes, for each:
///
/// | buffer                 | full page            | Datastar                  |
/// |------------------------|----------------------|---------------------------|
/// | connection's, 65,536   | 65,536-384 = 65,152  | 65,536-352-48 = 65,136    |
/// | large, 131,072         | 131,072-384 = 130,688| 131,072-352-48 = 130,672  |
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
/// What a page over it gets, and who checks: a sidecar's page over the
/// large budget is refused with its whole handle answer when the
/// server reads the RESULT, before any of its writes are applied
/// (`server.zig`, `page_fits_response`); between the two budgets it
/// borrows a large buffer, or is refused the same way when all are
/// held. The SDK refuses at the render a page over the large full-page
/// budget (`answer.ts`, `page_max` in the vectors): the CALL does not
/// say whether the request is Datastar's, so the 16 bytes between the
/// two budgets are the server's to refuse alone.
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

comptime {
    // Each subtrahend fits, so a budget regression fails to build
    // rather than underflowing at runtime (TB's `message_buffer.zig`
    // shape: comptime asserts guard a specific unsafe operation).
    assert(http.send_buf_max > header_reserve);
    assert(http.send_buf_max > sse.headers_max + sse.patch_event_overhead);
    assert(page_max(.connection, false) == 65_152);
    assert(page_max(.connection, true) == 65_136);
    assert(page_max(.large, false) == 130_688);
    assert(page_max(.large, true) == 130_672);
    // A large page is one a connection's buffer cannot hold.
    assert(page_max(.large, true) > page_max(.connection, false));
    // The event stream's headers keep 256 bytes for a cookie
    // (`sse.headers_max`): the longest the server writes fits.
    const sse_headers_without_cookie = sse.headers_max - 256;
    assert(sse_headers_without_cookie + auth.set_cookie_header_max <= sse.headers_max);
    assert(sse_headers_without_cookie + auth.clear_cookie_header_max <= sse.headers_max);
}

/// Write HTTP headers right-aligned into the reserved space before the body.
/// Always 200 OK — see decisions/always-200.md.
pub fn backfill_headers(send_buf: []u8, body_len: usize, set_cookie_header: ?[]const u8) Response {
    // Build headers into a stack buffer.
    var hdr_buf: [header_reserve]u8 = undefined;
    var pos: usize = 0;

    const status_line = "HTTP/1.1 200 OK\r\n";
    stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..status_line.len], status_line);
    pos += status_line.len;

    const content_type = "Content-Type: text/html; charset=utf-8\r\n";
    stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..content_type.len], content_type);
    pos += content_type.len;

    const cl_prefix = "Content-Length: ";
    stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..cl_prefix.len], cl_prefix);
    pos += cl_prefix.len;

    var cl_buf: [10]u8 = undefined;
    const cl_str = stdx.format_u32(&cl_buf, @intCast(body_len));
    stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..cl_str.len], cl_str);
    pos += cl_str.len;

    const conn_cache = "\r\nConnection: keep-alive\r\n" ++
        "Cache-Control: no-cache\r\n";
    stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..conn_cache.len], conn_cache);
    pos += conn_cache.len;

    if (set_cookie_header) |cookie_hdr| {
        assert(cookie_hdr.len > 0);
        assert(cookie_hdr.len <= header_reserve);
        stdx.copy_disjoint(.exact, u8, hdr_buf[pos..][0..cookie_hdr.len], cookie_hdr);
        pos += cookie_hdr.len;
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
        .keep_alive = true,
    };
}

/// Formatted Set-Cookie header value.
pub const CookieHeader = struct {
    buf: [auth.set_cookie_header_max]u8,
    len: u8,

    pub fn slice(self: *const CookieHeader) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Format Set-Cookie header from auth session action.
/// Returns zero-length if no cookie action is needed.
pub fn format_cookie_header(
    session_action: anytype,
    user_id: u128,
    is_authenticated: bool,
    is_new_visitor: bool,
    secret_key: *const [auth.key_length]u8,
) CookieHeader {
    var result = CookieHeader{ .buf = undefined, .len = 0 };

    switch (session_action) {
        .set_authenticated => {
            assert(user_id != 0);
            var hdr_buf: [auth.set_cookie_header_max]u8 = undefined;
            const hdr = auth.format_set_cookie_header(
                &hdr_buf,
                user_id,
                .authenticated,
                secret_key,
            );
            stdx.copy_disjoint(.exact, u8, result.buf[0..hdr.len], hdr);
            result.len = @intCast(hdr.len);
        },
        .clear => {
            assert(user_id != 0);
            const kind: auth.CookieKind = if (is_authenticated) .authenticated else .anonymous;
            var hdr_buf: [auth.clear_cookie_header_max]u8 = undefined;
            const hdr = auth.format_clear_cookie_header(&hdr_buf, user_id, kind, secret_key);
            stdx.copy_disjoint(.exact, u8, result.buf[0..hdr.len], hdr);
            result.len = @intCast(hdr.len);
        },
        .none => {
            if (is_new_visitor) {
                assert(user_id != 0);
                var hdr_buf: [auth.set_cookie_header_max]u8 = undefined;
                const hdr = auth.format_set_cookie_header(
                    &hdr_buf,
                    user_id,
                    .anonymous,
                    secret_key,
                );
                stdx.copy_disjoint(.exact, u8, result.buf[0..hdr.len], hdr);
                result.len = @intCast(hdr.len);
            }
        },
    }

    return result;
}
