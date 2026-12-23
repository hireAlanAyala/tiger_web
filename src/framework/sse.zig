const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;

/// The status line and the headers every SSE answer carries, without
/// the blank line that ends them: a Set-Cookie header may follow. Public
/// for the framework's failure page (`failure_page.zig`), which answers
/// a Datastar request with the same headers.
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

// A Datastar event (1.0.0-RC.7, the version the examples load) is an
// `event:` line, then `data:` lines, each `<key> <value>`, then a blank
// line. A value that spans lines is sent as one `data:` line per line,
// each with its key again: the browser splits the stream into lines at
// CR LF, CR or LF, joins an event's `data:` lines with LF, splits that
// again at LF, and joins the values of one key with LF
// (`getLines`, `getMessages` and the `datastar-patch-elements` handler
// in Datastar's `library/src/plugins/actions/fetch.ts`; the example on
// https://data-star.dev/reference/sse_events, "Elements can span
// multiple lines", prefixes each line with `data: elements `). So a
// line break in the content, whichever of the three, ends one data
// line and starts the next, and the browser gets the content back with
// every line break as LF: what HTML's own input preprocessing makes of
// CR LF and CR, so the page it builds is the same.
//
// Behind a single prefix, everything after the content's first line
// break leaves the data line: the browser reads the next line as a
// field of its own (one it ignores, or for a line that begins with
// `data:`, a value of some other key) and the page arrives cut to its
// first line. Hence one prefix per line.
const patch_event_head = "event: datastar-patch-elements\n";
const patch_data_prefix = "data: elements ";
const signal_event_head = "event: datastar-patch-signals\n";
const signal_data_prefix = "data: signals ";

/// Write a Datastar patch-elements event into buf: one `data: elements`
/// line for each line of the HTML fragment. Returns bytes written,
/// `patch_event_size(content)`; buf holds at least that (the caller
/// sized it: `http_response.page_fits`).
pub fn encode_patch_event(buf: []u8, content: []const u8) usize {
    return encode_event(buf, patch_event_head, patch_data_prefix, content);
}

/// Write a Datastar patch-signals event into buf: one `data: signals`
/// line for each line of the JSON. Returns bytes written,
/// `signal_event_size(content)`.
pub fn encode_signal_event(buf: []u8, content: []const u8) usize {
    return encode_event(buf, signal_event_head, signal_data_prefix, content);
}

/// The bytes `encode_patch_event` writes for `content`.
pub fn patch_event_size(content: []const u8) usize {
    return event_size(patch_event_head, patch_data_prefix, content);
}

/// The bytes `encode_signal_event` writes for `content`.
pub fn signal_event_size(content: []const u8) usize {
    return event_size(signal_event_head, signal_data_prefix, content);
}

fn encode_event(
    buf: []u8,
    comptime head: []const u8,
    comptime prefix: []const u8,
    content: []const u8,
) usize {
    var pos: usize = 0;
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..head.len], head);
    pos += head.len;

    var lines = Lines{ .content = content };
    var lines_count: usize = 0;
    while (lines.next()) |line| : (lines_count += 1) {
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..prefix.len], prefix);
        pos += prefix.len;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..line.len], line);
        pos += line.len;
        buf[pos] = '\n';
        pos += 1;
    }
    assert(lines_count >= 1);
    assert(lines_count == lines.breaks + 1);

    buf[pos] = '\n';
    pos += 1;
    // The pair of `event_size` (a second walk of the content) is
    // asserted by the caller under `constants.verify`
    // (`encode_response` in `src/app.zig`): this file is also built
    // where the build's options are not.
    return pos;
}

/// The event's head, one data line per line (prefix, line, LF), the
/// blank line. Each line break of the content becomes the end of one
/// data line and the prefix of the next: `prefix.len + 1` bytes for the
/// break's one (LF, CR) or two (CR LF).
fn event_size(
    comptime head: []const u8,
    comptime prefix: []const u8,
    content: []const u8,
) usize {
    var lines = Lines{ .content = content };
    var line_bytes: usize = 0;
    var lines_count: usize = 0;
    while (lines.next()) |line| : (lines_count += 1) line_bytes += line.len;
    assert(lines_count == lines.breaks + 1);
    assert(line_bytes + lines.break_bytes == content.len);
    return head.len + lines_count * (prefix.len + 1) + line_bytes + 1;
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

/// The value of `key` in the first event of `event_type` in an event
/// stream (the body after the response's headers), read as the browser
/// does (the steps above, `fetch.ts`): the stream cut into lines at
/// CR LF, CR or LF; an event's `data:` lines, one space after the colon
/// dropped, joined with LF; that cut at LF, each line split at its
/// first space into key and value; the values of one key joined with
/// LF. Null when there is no such event or key, or a data line has no
/// space. Written into `out`, which the caller sizes (the value is
/// never longer than the stream). For tests and fuzzers: the server
/// never reads an event.
pub fn read_event_value(
    stream: []const u8,
    event_type: []const u8,
    key: []const u8,
    out: []u8,
) ?[]const u8 {
    assert(out.len >= stream.len);
    var lines = Lines{ .content = stream };
    var event_matches = false;
    var found = false;
    var out_len: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) {
            // The blank line ends an event.
            if (event_matches and found) return out[0..out_len];
            event_matches = false;
            found = false;
            out_len = 0;
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const field = line[0..colon];
        var value = line[colon + 1 ..];
        if (value.len > 0 and value[0] == ' ') value = value[1..];
        if (std.mem.eql(u8, field, "event")) {
            event_matches = std.mem.eql(u8, value, event_type);
        } else if (std.mem.eql(u8, field, "data")) {
            const space = std.mem.indexOfScalar(u8, value, ' ') orelse return null;
            if (!std.mem.eql(u8, value[0..space], key)) continue;
            if (found) {
                out[out_len] = '\n';
                out_len += 1;
            }
            const part = value[space + 1 ..];
            stdx.copy_disjoint(.exact, u8, out[out_len..][0..part.len], part);
            out_len += part.len;
            found = true;
        }
    }
    return null;
}

/// Encode a handler render result into SSE events in buf.
/// Handles both return forms at comptime:
///   - []const u8 → single patch-elements event
///   - tuple of .{ event_type, content } → one event per element
/// Returns bytes written.
pub fn encode_render_result(buf: []u8, result: anytype) usize {
    const T = @TypeOf(result);

    // String return — single patch event.
    if (T == []const u8) {
        if (result.len == 0) return 0;
        return encode_patch_event(buf, result);
    }

    // Comptime string literal (pointer to array).
    const info = @typeInfo(T);
    if (info == .pointer) {
        const child = @typeInfo(info.pointer.child);
        if (child == .array and child.array.child == u8) {
            const slice: []const u8 = result;
            if (slice.len == 0) return 0;
            return encode_patch_event(buf, slice);
        }
    }

    // Tuple return — iterate fields, each is .{ event_type, content }.
    if (info == .@"struct" and info.@"struct".is_tuple) {
        var pos: usize = 0;
        inline for (std.meta.fields(T)) |field| {
            const element = @field(result, field.name);
            const event_type = comptime to_slice(element.@"0");
            const content = to_slice(element.@"1");

            if (comptime std.mem.eql(u8, event_type, "patch")) {
                pos += encode_patch_event(buf[pos..], content);
            } else if (comptime std.mem.eql(u8, event_type, "signal")) {
                pos += encode_signal_event(buf[pos..], content);
            } else {
                @compileError(
                    "unknown render event type: \"" ++ event_type ++ "\". Valid: patch, signal",
                );
            }
        }
        return pos;
    }

    @compileError(
        "render must return []const u8 or a tuple of .{ event_type, content }, " ++
            "got " ++ @typeName(T),
    );
}

/// Coerce string literals to []const u8.
fn to_slice(val: anytype) []const u8 {
    const VT = @TypeOf(val);
    if (VT == []const u8) return val;
    const vi = @typeInfo(VT);
    if (vi == .pointer) {
        const child = @typeInfo(vi.pointer.child);
        if (child == .array and child.array.child == u8) {
            return val;
        }
    }
    @compileError("expected []const u8 or string literal, got " ++ @typeName(VT));
}

/// The bytes of a patch-elements event around a content with no line
/// break: its head, one data line's prefix and LF, the blank line. 48.
pub const patch_event_overhead = patch_event_head.len + patch_data_prefix.len + "\n\n".len;

/// What each line break in a patch-elements content adds to the event:
/// the prefix of the data line it starts, 15 bytes, beyond the LF that
/// replaces the break (one byte less for a CR LF, two bytes replaced by
/// one). So a content of n bytes takes at most 48 + 16n in the event:
/// the worst case is a content of only LFs (or only CRs), each byte a
/// line of its own. `http_response.page_fits` checks the exact size.
pub const patch_event_line_overhead = patch_data_prefix.len;

pub const signal_event_overhead = signal_event_head.len + signal_data_prefix.len + "\n\n".len;

comptime {
    assert(patch_event_overhead == 48);
    assert(patch_event_line_overhead == 15);
    assert(signal_event_overhead == 46);
}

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
// No part of a Datastar stream is ever the terminating chunk
// (`0\r\n\r\n`): such a stream ends only by its connection being closed,
// from either side, before it. (An engine's stream the server ends is
// ended with it: `stream_end_chunk`.) Measured
// (Chromium 158, Datastar 1.0.0-RC.7): Datastar opens a stream again
// only when it ends as an error, and a chunked response cut before its
// terminating chunk is one; a stream that ends with it is finished,
// and its page is live no more. So a stream that has lived its time, a
// visitor's streams after a session change, and a refusal for no place
// (which the browser must ask again) all end the same way. Chunked and
// not delimited by the close for the same reason: a server that was
// killed would end a close-delimited stream as if it had finished.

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
/// `http_response.stream_page_fits`), and CR LF.
pub const stream_chunk_head_max = "fffff\r\n".len;
const stream_chunk_size_max: u32 = 0xfffff;
/// What ends a chunk's bytes.
pub const stream_chunk_tail = "\r\n";

/// Where an event's bytes begin in the buffer it is encoded into: after
/// room for the headers and the chunk's size line, which are written
/// right-aligned before it once the event's size is known (the shape of
/// `http_response.backfill_headers`). The event is read once.
pub const stream_event_offset = stream_headers_max + stream_chunk_head_max;

/// An SSE comment and the blank line after it: the heartbeat. Datastar
/// ignores both (an event whose type is not one of its own).
const stream_heartbeat_event = ":\n\n";

/// The part of a stream encoded into a buffer: where it lies.
pub const StreamBytes = struct {
    offset: u32,
    len: u32,
};

/// The answer that opens a stream: its headers, then the page as its
/// first event, one chunk. `page` is not in `buf`, and fits
/// (`http_response.stream_page_fits`).
pub fn encode_stream_open(
    buf: []u8,
    set_cookie_header: ?[]const u8,
    page: []const u8,
) StreamBytes {
    const event_len = encode_patch_event(buf[stream_event_offset..], page);
    return stream_open_frame(buf, set_cookie_header, event_len);
}

/// The answer that opens a stream around an event of `event_len` bytes
/// already written at `stream_event_offset` in `buf` (a Datastar patch
/// event, or the engine's `kissly` event, `kissly.zig`): the stream's
/// headers and the chunk's size line before it, its CR LF after.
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

/// A page as the next event of a stream: one chunk. `page` is not in
/// `buf`, and fits (`http_response.stream_page_fits`).
pub fn encode_stream_event(buf: []u8, page: []const u8) StreamBytes {
    const event_len = encode_patch_event(buf[stream_event_offset..], page);
    return stream_event_frame(buf, event_len);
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

/// The chunk that ends a chunked response. An engine's stream the server
/// ends is ended with it (`docs/plans/client-travel.md`, section 3, "A
/// live event"): the engine opens a stream again after a clean end too,
/// and without it a browser logs an error at each end. A Datastar
/// stream never is (above).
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
/// `retry_ms`, a whole line, which Datastar applies as soon as it reads
/// it and waits before it asks again. The connection is then held and
/// ended (`Connection.refusing`): no terminating chunk, since the
/// browser asks again only after an error.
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
    // holds (the bound `http_response.stream_page_fits` keeps).
    assert(stream_chunk_size_max == (1 << 20) - 1);
    assert(stream_chunk_head_max == 5 + 2);
    assert(stream_event_offset < 1024);
}

/// The chunks of a stream's body (after its headers), joined: what the
/// browser's event-stream parser reads. Null when the body is not whole
/// chunks, or holds the terminating chunk (no stream ever sends one).
/// Written into `out`, which the caller sizes. For tests: the server
/// never reads a stream.
pub fn read_stream_chunks(body: []const u8, out: []u8) ?[]const u8 {
    assert(out.len >= body.len);
    var position: usize = 0;
    var out_len: usize = 0;
    while (position < body.len) {
        const line_end = std.mem.indexOfPos(u8, body, position, "\r\n") orelse return null;
        const size = std.fmt.parseInt(u32, body[position..line_end], 16) catch return null;
        if (size == 0) return null;
        const data_start = line_end + 2;
        if (body.len < data_start + size + 2) return null;
        if (!std.mem.eql(u8, body[data_start + size ..][0..2], "\r\n")) return null;
        stdx.copy_disjoint(.exact, u8, out[out_len..][0..size], body[data_start..][0..size]);
        out_len += size;
        position = data_start + size + 2;
    }
    return out[0..out_len];
}

// =====================================================================
// Tests
// =====================================================================

test "encode_render_result: string" {
    var buf: [4096]u8 = undefined;
    const html: []const u8 = "<div id=\"product\">Widget</div>";
    const len = encode_render_result(&buf, html);
    const output = buf[0..len];
    try std.testing.expect(std.mem.startsWith(u8, output, "event: datastar-patch-elements\n"));
    try std.testing.expect(std.mem.indexOf(u8, output, "<div id=\"product\">Widget</div>") != null);
}

test "encode_render_result: string literal" {
    var buf: [4096]u8 = undefined;
    const len = encode_render_result(&buf, "<div>ok</div>");
    const output = buf[0..len];
    try std.testing.expect(std.mem.indexOf(u8, output, "<div>ok</div>") != null);
}

test "encode_render_result: empty string" {
    var buf: [4096]u8 = undefined;
    const empty: []const u8 = "";
    const len = encode_render_result(&buf, empty);
    try std.testing.expectEqual(@as(usize, 0), len);
}

test "encode_render_result: tuple single patch" {
    var buf: [4096]u8 = undefined;
    const html: []const u8 = "<div>hello</div>";
    const len = encode_render_result(&buf, .{
        .{ "patch", html },
    });
    const output = buf[0..len];
    try std.testing.expect(std.mem.startsWith(u8, output, "event: datastar-patch-elements\n"));
    try std.testing.expect(std.mem.indexOf(u8, output, "<div>hello</div>") != null);
}

test "encode_render_result: tuple mixed events" {
    var buf: [4096]u8 = undefined;
    const html: []const u8 = "<div>products</div>";
    const signals: []const u8 = "{\"count\":5}";
    const len = encode_render_result(&buf, .{
        .{ "patch", html },
        .{ "signal", signals },
    });
    const output = buf[0..len];
    try std.testing.expect(std.mem.indexOf(u8, output, "datastar-patch-elements") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "datastar-patch-signals") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "<div>products</div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "{\"count\":5}") != null);
}

test "encode_render_result: empty tuple" {
    var buf: [4096]u8 = undefined;
    const len = encode_render_result(&buf, .{});
    try std.testing.expectEqual(@as(usize, 0), len);
}

/// The content with every line break (CR LF, CR or LF) as LF: what the
/// browser gets back (`read_event_value`). For tests and fuzzers.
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

/// Encode `content` as a patch-elements event, check its size, read it
/// back as the browser does, and return the bytes of the event.
fn expect_patch_round_trip(buf: []u8, content: []const u8) ![]const u8 {
    const len = encode_patch_event(buf, content);
    try std.testing.expectEqual(patch_event_size(content), len);
    const event = buf[0..len];
    try std.testing.expect(std.mem.startsWith(u8, event, "event: datastar-patch-elements\n"));
    try std.testing.expect(std.mem.endsWith(u8, event, "\n\n"));

    var read_buf: [4096]u8 = undefined;
    var expected_buf: [4096]u8 = undefined;
    const read = read_event_value(event, "datastar-patch-elements", "elements", &read_buf);
    try std.testing.expectEqualStrings(line_breaks_as_lf(content, &expected_buf), read.?);
    return event;
}

test "encode_patch_event: one line" {
    var buf: [4096]u8 = undefined;
    const event = try expect_patch_round_trip(&buf, "<div id=\"a\">one</div>");
    try std.testing.expectEqualStrings(
        "event: datastar-patch-elements\ndata: elements <div id=\"a\">one</div>\n\n",
        event,
    );
    try std.testing.expectEqual(patch_event_overhead + 21, event.len);
}

test "encode_patch_event: every line has its own data line" {
    var buf: [4096]u8 = undefined;
    const event = try expect_patch_round_trip(&buf, "<ul>\n  <li>a</li>\n  <li>b</li>\n</ul>");
    try std.testing.expectEqualStrings("event: datastar-patch-elements\n" ++
        "data: elements <ul>\n" ++
        "data: elements   <li>a</li>\n" ++
        "data: elements   <li>b</li>\n" ++
        "data: elements </ul>\n" ++
        "\n", event);
}

test "encode_patch_event: a trailing line break comes back" {
    var buf: [4096]u8 = undefined;
    const event = try expect_patch_round_trip(&buf, "<p>x</p>\n");
    try std.testing.expectEqualStrings("event: datastar-patch-elements\n" ++
        "data: elements <p>x</p>\n" ++
        "data: elements \n" ++
        "\n", event);
}

test "encode_patch_event: empty lines, a leading break, an empty content" {
    var buf: [4096]u8 = undefined;
    _ = try expect_patch_round_trip(&buf, "<p>a</p>\n\n\n<p>b</p>");
    _ = try expect_patch_round_trip(&buf, "\n<p>a</p>");
    _ = try expect_patch_round_trip(&buf, "\n");
    const event = try expect_patch_round_trip(&buf, "");
    try std.testing.expectEqualStrings(
        "event: datastar-patch-elements\ndata: elements \n\n",
        event,
    );
}

test "encode_patch_event: CR LF and a lone CR break lines, and come back as LF" {
    var buf: [4096]u8 = undefined;
    const event = try expect_patch_round_trip(&buf, "<p>a</p>\r\n<p>b</p>\r<p>c</p>\r\n");
    try std.testing.expectEqualStrings("event: datastar-patch-elements\n" ++
        "data: elements <p>a</p>\n" ++
        "data: elements <p>b</p>\n" ++
        "data: elements <p>c</p>\n" ++
        "data: elements \n" ++
        "\n", event);
    // No CR reaches the event: a CR in a data line would end it.
    try std.testing.expect(std.mem.indexOfScalar(u8, event, '\r') == null);
    // CR LF then LF: two breaks, an empty line between them.
    _ = try expect_patch_round_trip(&buf, "a\r\n\nb\r\rc");
}

test "encode_patch_event: a line that begins with data: stays a line of the elements" {
    var buf: [4096]u8 = undefined;
    const content = "<pre>\ndata: selector #x\ndata: elements <b>no</b>\nevent: other\n</pre>";
    const event = try expect_patch_round_trip(&buf, content);
    var read_buf: [4096]u8 = undefined;
    // Nothing of the content became a key of its own.
    try std.testing.expect(read_event_value(
        event,
        "datastar-patch-elements",
        "selector",
        &read_buf,
    ) == null);
}

test "encode_patch_event: the size, at the worst case of only line breaks" {
    var buf: [4096]u8 = undefined;
    var content: [200]u8 = undefined;
    @memset(&content, '\n');
    _ = try expect_patch_round_trip(&buf, &content);
    try std.testing.expectEqual(
        patch_event_overhead + (patch_event_line_overhead + 1) * content.len,
        patch_event_size(&content),
    );
    @memset(&content, '\r');
    try std.testing.expectEqual(48 + 16 * content.len, patch_event_size(&content));
    // CR LF: two bytes of content to one line break, 14 bytes more.
    for (0..content.len / 2) |i| {
        content[2 * i] = '\r';
        content[2 * i + 1] = '\n';
    }
    _ = try expect_patch_round_trip(&buf, &content);
    try std.testing.expectEqual(
        48 + content.len + 14 * (content.len / 2),
        patch_event_size(&content),
    );
}

test "encode_signal_event: every line has its own data line" {
    var buf: [4096]u8 = undefined;
    const content = "{\n  \"count\": 5\n}";
    const len = encode_signal_event(&buf, content);
    try std.testing.expectEqual(signal_event_size(content), len);
    try std.testing.expectEqualStrings("event: datastar-patch-signals\n" ++
        "data: signals {\n" ++
        "data: signals   \"count\": 5\n" ++
        "data: signals }\n" ++
        "\n", buf[0..len]);
    var read_buf: [4096]u8 = undefined;
    const read = read_event_value(buf[0..len], "datastar-patch-signals", "signals", &read_buf);
    try std.testing.expectEqualStrings(content, read.?);
    try std.testing.expectEqual(signal_event_overhead + 3, signal_event_size("{a}"));
}

test "stream: the opening answer is the headers, then the page as one chunk" {
    var buf: [64 * 1024]u8 = undefined;
    const page = "<ul>\n  <li>a</li>\n</ul>";
    const cookie = "Set-Cookie: __Host-tiger_id=abc; Path=/\r\n";
    const encoded = encode_stream_open(&buf, cookie, page);
    const answer = buf[encoded.offset..][0..encoded.len];
    const headers = stream_status_and_headers ++ cookie ++ "\r\n";
    try std.testing.expect(std.mem.startsWith(u8, answer, headers));

    var chunks_buf: [4096]u8 = undefined;
    const event = read_stream_chunks(answer[headers.len..], &chunks_buf).?;
    var event_buf: [4096]u8 = undefined;
    const expected = event_buf[0..encode_patch_event(&event_buf, page)];
    try std.testing.expectEqualStrings(expected, event);
    // One chunk: its size line, the event, CR LF.
    try std.testing.expectEqual(headers.len + "65\r\n".len + 0x65 + 2, answer.len);
    try std.testing.expect(std.mem.startsWith(u8, answer[headers.len..], "65\r\n"));

    var read_buf: [4096]u8 = undefined;
    const read = read_event_value(event, "datastar-patch-elements", "elements", &read_buf);
    try std.testing.expectEqualStrings(page, read.?);

    // Without a cookie, the same event after the headers alone.
    const plain = encode_stream_open(&buf, null, page);
    try std.testing.expectEqual(encoded.len - cookie.len, plain.len);
}

test "stream: an event, a heartbeat and a refusal are one chunk each" {
    var buf: [64 * 1024]u8 = undefined;
    const event = encode_stream_event(&buf, "<p>x</p>");
    try std.testing.expectEqualStrings(
        "38\r\nevent: datastar-patch-elements\ndata: elements <p>x</p>\n\n\r\n",
        buf[event.offset..][0..event.len],
    );
    const heartbeat = encode_stream_heartbeat(&buf);
    try std.testing.expectEqualStrings("3\r\n:\n\n\r\n", buf[heartbeat.offset..][0..heartbeat.len]);
    const refusal = encode_stream_refusal(&buf, null, 60_000);
    try std.testing.expectEqualStrings(
        stream_status_and_headers ++ "\r\n" ++ "e\r\nretry: 60000\n\n\r\n",
        buf[refusal.offset..][0..refusal.len],
    );
    // No terminating chunk in any of them.
    var chunks_buf: [4096]u8 = undefined;
    try std.testing.expect(read_stream_chunks("0\r\n\r\n", &chunks_buf) == null);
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
