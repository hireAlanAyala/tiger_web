const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;

/// The status line and the headers every SSE answer carries, without
/// the blank line that ends them: a Set-Cookie header may follow. Public
/// for the checks of what an answer to the engine begins with.
pub const status_and_headers = "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: text/event-stream\r\n" ++
    "Cache-Control: no-cache\r\n" ++
    "Connection: close\r\n";

/// An SSE `retry` field of the most digits, as an event of its own: a
/// whole line and a blank one. A reader of events sets its wait from it
/// and dispatches nothing.
pub const retry_event_max = "retry: ".len + 10 + "\n\n".len;

/// Write the `retry` event of `retry_ms` into `buf`: the bytes written.
pub fn retry_event(buf: *[retry_event_max]u8, retry_ms: u32) []const u8 {
    assert(retry_ms > 0);
    var digits_buf: [10]u8 = undefined;
    const digits = stdx.format_u32(&digits_buf, retry_ms);
    const parts = [_][]const u8{ "retry: ", digits, "\n\n" };
    return buf[0..write_parts(buf, &parts)];
}

/// SSE response headers — Content-Type: text/event-stream, Connection: close.
/// Optionally includes a Set-Cookie header. With `retry_ms`, the body
/// begins with that `retry` event: the one answer of a request that
/// asked for a stream and cannot be given one (`http.Request.polls`),
/// so that its client asks again after that wait, a slow poll, and not
/// at once. Every caller says which; the retry is within `headers_max`
/// (the room for a cookie is wider than the longest cookie by more than
/// it: asserted in `http_response.zig`), so no answer's budget knows it.
pub fn encode_headers(buf: []u8, set_cookie_header: ?[]const u8, retry_ms: ?u32) usize {
    var pos: usize = 0;

    const status_line = status_and_headers;
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..status_line.len], status_line);
    pos += status_line.len;

    if (set_cookie_header) |cookie_hdr| {
        assert(cookie_hdr.len > 0);
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..cookie_hdr.len], cookie_hdr);
        pos += cookie_hdr.len;
    }

    const crlf = "\r\n";
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..crlf.len], crlf);
    pos += crlf.len;

    if (retry_ms) |retry| {
        var event_buf: [retry_event_max]u8 = undefined;
        const event = retry_event(&event_buf, retry);
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..event.len], event);
        pos += event.len;
    }
    assert(pos <= headers_max);
    return pos;
}

/// The lines of a content as the browser's event-stream parser cuts
/// them: at CR LF, CR or LF. Always at least one line (an empty content
/// is one empty line), and one more than its line breaks: a content
/// that ends with a break ends with an empty line, which the browser
/// joins back as that final LF.
pub const Lines = struct {
    content: []const u8,
    position: usize = 0,
    done: bool = false,
    breaks: usize = 0,
    break_bytes: usize = 0,

    pub fn next(lines: *Lines) ?[]const u8 {
        if (lines.done) return null;
        const start = lines.position;
        const end = std.mem.indexOfAnyPos(u8, lines.content, start, "\r\n") orelse {
            lines.done = true;
            lines.position = lines.content.len;
            return lines.content[start..];
        };
        const crlf = lines.content[end] == '\r' and end + 1 < lines.content.len and
            lines.content[end + 1] == '\n';
        const break_len: usize = if (crlf) 2 else 1;
        lines.position = end + break_len;
        lines.breaks += 1;
        lines.break_bytes += break_len;
        assert(lines.position <= lines.content.len);
        return lines.content[start..end];
    }
};

pub const headers_max = (status_and_headers ++ "\r\n").len + 256; // room for Set-Cookie

// =====================================================================
// Streams (live updates, `docs/internal/decision-live-updates.md`)
// =====================================================================
//
// A stream is one chunked response that stays open: its headers, then
// each event as one HTTP chunk (`<size in hex>\r\n<event>\r\n`), each
// written into the connection's own send buffer while no other part of
// it is being sent (`connection.zig`, `.streaming`).
//
// A stream the server ends, and a refusal, end with the terminating
// chunk (`stream_end_chunk`); one whose client went, whose send is
// overdue or whose server was killed is cut before it. The engine opens
// a stream again after either. Chunked and not delimited by the close,
// so that a browser can tell the two apart.

/// The status line and headers of a stream, without the blank line that
/// ends them: a Set-Cookie header may follow. No Content-Length (a
/// stream has none) and no `Connection: close` (the connection is kept
/// for the stream's whole life). `Cache-Control: no-cache` and
/// `X-Accel-Buffering: no`: no proxy holds an event back.
pub const stream_status_and_headers = "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: text/event-stream\r\n" ++
    "Cache-Control: no-cache\r\n" ++
    "X-Accel-Buffering: no\r\n" ++
    "Transfer-Encoding: chunked\r\n";

/// A stream's headers with room for the longest cookie, as `headers_max`.
pub const stream_headers_max = (stream_status_and_headers ++ "\r\n").len + 256;

/// The size line before a chunk's bytes: at most five hex digits, for a
/// chunk under 1 MiB (every chunk is within a connection's send buffer:
/// `http_response.stream_event_max`), and CR LF.
pub const stream_chunk_head_max = "fffff\r\n".len;
const stream_chunk_size_max: u32 = 0xfffff;
/// What ends a chunk's bytes.
pub const stream_chunk_tail = "\r\n";

/// Where an event's bytes begin in the buffer it is encoded into: after
/// room for the headers and the chunk's size line, which are written
/// right-aligned before it once the event's size is known (the shape of
/// `http_response.backfill_headers`). The event is read once.
pub const stream_event_offset = stream_headers_max + stream_chunk_head_max;

/// An SSE comment and the blank line after it: the heartbeat. A reader
/// of events ignores both.
const stream_heartbeat_event = ":\n\n";

/// The part of a stream encoded into a buffer: where it lies.
pub const StreamBytes = struct {
    offset: u32,
    len: u32,
};

/// The answer that opens a stream around an event of `event_len` bytes
/// already written at `stream_event_offset` in `buf` (a `kissly` event,
/// `kissly.zig`): the stream's headers and the chunk's size line before
/// it, its CR LF after.
pub fn stream_open_frame(
    buf: []u8,
    set_cookie_header: ?[]const u8,
    event_len: usize,
) StreamBytes {
    const event = stream_event_frame(buf, event_len);
    const headers_len = stream_headers_len(set_cookie_header);
    assert(headers_len <= event.offset);
    const start = event.offset - headers_len;
    write_stream_headers(buf[start..][0..headers_len], set_cookie_header);
    return .{ .offset = @intCast(start), .len = @intCast(headers_len + event.len) };
}

/// An event of `event_len` bytes already written at
/// `stream_event_offset` in `buf`, as one chunk of a stream.
pub fn stream_event_frame(buf: []u8, event_len: usize) StreamBytes {
    assert(event_len > 0);
    assert(event_len <= stream_chunk_size_max);
    const tail_start = stream_event_offset + event_len;
    stdx.copy_disjoint(.exact, u8, buf[tail_start..][0..stream_chunk_tail.len], stream_chunk_tail);

    var head_buf: [stream_chunk_head_max]u8 = undefined;
    const head = stream_chunk_head(&head_buf, @intCast(event_len));
    const start = stream_event_offset - head.len;
    stdx.copy_disjoint(.exact, u8, buf[start..][0..head.len], head);
    return .{
        .offset = @intCast(start),
        .len = @intCast(head.len + event_len + stream_chunk_tail.len),
    };
}

/// The chunk that ends a chunked response. A stream the server ends is
/// ended with it (`docs/plans/client-travel.md`, section 3, "A live
/// event"): the engine opens a stream again after a clean end too, and
/// without it a browser logs an error at each end.
pub const stream_end_chunk = "0\r\n\r\n";

/// A stream's heartbeat: one chunk holding an SSE comment.
pub fn encode_stream_heartbeat(buf: []u8) StreamBytes {
    var head_buf: [stream_chunk_head_max]u8 = undefined;
    const head = stream_chunk_head(&head_buf, stream_heartbeat_event.len);
    const parts = [_][]const u8{ head, stream_heartbeat_event, stream_chunk_tail };
    return .{ .offset = 0, .len = @intCast(write_parts(buf, &parts)) };
}

/// A stream refused (no place, or its first page not given): a
/// stream's headers, then one chunk holding an SSE `retry` field of
/// `retry_ms`, a whole line, which the engine waits before it asks
/// again. The caller ends it with the terminating chunk
/// (`Connection.stream_refuse`).
pub fn encode_stream_refusal(
    buf: []u8,
    set_cookie_header: ?[]const u8,
    retry_ms: u32,
) StreamBytes {
    var event_buf: [retry_event_max]u8 = undefined;
    const event = retry_event(&event_buf, retry_ms);

    const headers_len = stream_headers_len(set_cookie_header);
    write_stream_headers(buf[0..headers_len], set_cookie_header);
    var head_buf: [stream_chunk_head_max]u8 = undefined;
    const head = stream_chunk_head(&head_buf, @intCast(event.len));
    const parts = [_][]const u8{ head, event, stream_chunk_tail };
    const len = headers_len + write_parts(buf[headers_len..], &parts);
    return .{ .offset = 0, .len = @intCast(len) };
}

fn stream_headers_len(set_cookie_header: ?[]const u8) usize {
    const cookie_len = if (set_cookie_header) |cookie| cookie.len else 0;
    const len = stream_status_and_headers.len + cookie_len + "\r\n".len;
    assert(len <= stream_headers_max);
    return len;
}

fn write_stream_headers(buf: []u8, set_cookie_header: ?[]const u8) void {
    if (set_cookie_header) |cookie| assert(cookie.len > 0);
    const parts = [_][]const u8{
        stream_status_and_headers,
        set_cookie_header orelse "",
        "\r\n",
    };
    assert(write_parts(buf, &parts) == buf.len);
}

/// A chunk's size line: the size in lowercase hex, without leading
/// zeros, and CR LF. Written by hand: no `std.fmt` on the send path.
fn stream_chunk_head(buf: *[stream_chunk_head_max]u8, size: u32) []const u8 {
    assert(size > 0);
    assert(size <= stream_chunk_size_max);
    const hex = "0123456789abcdef";
    var digits: [5]u8 = undefined;
    var position: usize = digits.len;
    var rest = size;
    while (rest > 0) : (rest >>= 4) {
        position -= 1;
        digits[position] = hex[rest & 0xf];
    }
    const parts = [_][]const u8{ digits[position..], "\r\n" };
    return buf[0..write_parts(buf, &parts)];
}

/// Copy `parts` one after another to the start of `buf`; the bytes
/// written.
fn write_parts(buf: []u8, parts: []const []const u8) usize {
    var position: usize = 0;
    for (parts) |part| {
        stdx.copy_disjoint(.exact, u8, buf[position..][0..part.len], part);
        position += part.len;
    }
    assert(position <= buf.len);
    return position;
}

comptime {
    // Five hex digits hold the size of any chunk a connection's buffer
    // holds (the bound `http_response.stream_event_max` keeps).
    assert(stream_chunk_size_max == (1 << 20) - 1);
    assert(stream_chunk_head_max == 5 + 2);
    assert(stream_event_offset < 1024);
}

/// What `read_stream_chunks` read: the chunks' data joined, and whether
/// the terminating chunk ended them.
pub const StreamChunks = struct { data: []const u8, ended: bool };

/// The chunks of a stream's body (after its headers), joined: what the
/// browser's event-stream parser reads. Null when the body is not whole
/// chunks, or has bytes after the terminating chunk. Written into `out`,
/// which the caller sizes. For tests: the server never reads a stream.
pub fn read_stream_chunks(body: []const u8, out: []u8) ?StreamChunks {
    assert(out.len >= body.len);
    var position: usize = 0;
    var out_len: usize = 0;
    while (position < body.len) {
        const line_end = std.mem.indexOfPos(u8, body, position, "\r\n") orelse return null;
        const size = std.fmt.parseInt(u32, body[position..line_end], 16) catch return null;
        if (size == 0) {
            if (!std.mem.eql(u8, body[position..], stream_end_chunk)) return null;
            return .{ .data = out[0..out_len], .ended = true };
        }
        const data_start = line_end + 2;
        if (body.len < data_start + size + 2) return null;
        if (!std.mem.eql(u8, body[data_start + size ..][0..2], "\r\n")) return null;
        stdx.copy_disjoint(.exact, u8, out[out_len..][0..size], body[data_start..][0..size]);
        out_len += size;
        position = data_start + size + 2;
    }
    return .{ .data = out[0..out_len], .ended = false };
}

// =====================================================================
// Tests
// =====================================================================

/// The content with every line break (CR LF, CR or LF) as LF: what the
/// browser gets back from an event. For tests and fuzzers.
pub fn line_breaks_as_lf(content: []const u8, out: []u8) []const u8 {
    var lines = Lines{ .content = content };
    var out_len: usize = 0;
    var first = true;
    while (lines.next()) |line| {
        if (!first) {
            out[out_len] = '\n';
            out_len += 1;
        }
        first = false;
        stdx.copy_disjoint(.exact, u8, out[out_len..][0..line.len], line);
        out_len += line.len;
    }
    return out[0..out_len];
}

test "stream: the opening answer is the headers, then the event as one chunk" {
    var buf: [1024]u8 = undefined;
    const event = "event: kissly\ndata: html <ul>\ndata: html </ul>\n\n";
    const cookie = "Set-Cookie: __Host-tiger_id=abc; Path=/\r\n";
    stdx.copy_disjoint(.exact, u8, buf[stream_event_offset..][0..event.len], event);
    const encoded = stream_open_frame(&buf, cookie, event.len);
    const answer = buf[encoded.offset..][0..encoded.len];
    const headers = stream_status_and_headers ++ cookie ++ "\r\n";
    comptime assert(event.len == 0x30);
    try std.testing.expectEqualStrings(headers ++ "30\r\n" ++ event ++ "\r\n", answer);
    var chunks_buf: [1024]u8 = undefined;
    const read = read_stream_chunks(answer[headers.len..], &chunks_buf).?;
    try std.testing.expectEqualStrings(event, read.data);
    try std.testing.expect(!read.ended);

    // Without a cookie, the same event after the headers alone.
    const plain = stream_open_frame(&buf, null, event.len);
    try std.testing.expectEqualStrings(
        stream_status_and_headers ++ "\r\n" ++ "30\r\n" ++ event ++ "\r\n",
        buf[plain.offset..][0..plain.len],
    );
}

test "stream: an event, a heartbeat and a refusal are one chunk each" {
    var buf: [1024]u8 = undefined;
    const content = "event: kissly\n\n";
    stdx.copy_disjoint(.exact, u8, buf[stream_event_offset..][0..content.len], content);
    const event = stream_event_frame(&buf, content.len);
    const event_chunk = "f\r\n" ++ content ++ "\r\n";
    try std.testing.expectEqualStrings(event_chunk, buf[event.offset..][0..event.len]);
    const heartbeat = encode_stream_heartbeat(&buf);
    try std.testing.expectEqualStrings("3\r\n:\n\n\r\n", buf[heartbeat.offset..][0..heartbeat.len]);
    const refusal = encode_stream_refusal(&buf, null, 60_000);
    try std.testing.expectEqualStrings(
        stream_status_and_headers ++ "\r\n" ++ "e\r\nretry: 60000\n\n\r\n",
        buf[refusal.offset..][0..refusal.len],
    );
    // The terminating chunk is what ends a stream, and nothing follows.
    var chunks_buf: [1024]u8 = undefined;
    const ended = read_stream_chunks("3\r\n:\n\n\r\n" ++ stream_end_chunk, &chunks_buf).?;
    try std.testing.expect(ended.ended);
    try std.testing.expectEqualStrings(":\n\n", ended.data);
    try std.testing.expect(read_stream_chunks(stream_end_chunk ++ "3", &chunks_buf) == null);
}

test "lines: cut at CR LF, CR and LF, and joined again with LF" {
    const cases = [_]struct { content: []const u8, breaks: usize, joined: []const u8 }{
        .{ .content = "", .breaks = 0, .joined = "" },
        .{ .content = "\n", .breaks = 1, .joined = "\n" },
        .{ .content = "<p>x</p>", .breaks = 0, .joined = "<p>x</p>" },
        .{ .content = "a\r\n\nb\r\rc\r\n", .breaks = 5, .joined = "a\n\nb\n\nc\n" },
    };
    for (cases) |case| {
        var lines = Lines{ .content = case.content };
        var count: usize = 0;
        while (lines.next()) |line| : (count += 1) {
            try std.testing.expect(std.mem.indexOfAny(u8, line, "\r\n") == null);
        }
        try std.testing.expectEqual(case.breaks, lines.breaks);
        try std.testing.expectEqual(case.breaks + 1, count);
        var joined_buf: [16]u8 = undefined;
        const joined = line_breaks_as_lf(case.content, &joined_buf);
        try std.testing.expectEqualStrings(case.joined, joined);
    }
}

test "stream: a chunk's size line, at each count of hex digits" {
    var head_buf: [stream_chunk_head_max]u8 = undefined;
    const sizes = [_]u32{ 1, 0xf, 0x10, 0xff, 0x100, 0xabcd, 0x10000, stream_chunk_size_max };
    const heads = [_][]const u8{ "1", "f", "10", "ff", "100", "abcd", "10000", "fffff" };
    for (sizes, heads) |size, head| {
        const line = stream_chunk_head(&head_buf, size);
        try std.testing.expectEqualStrings(head, line[0 .. line.len - 2]);
        try std.testing.expectEqualStrings("\r\n", line[line.len - 2 ..]);
    }
}
