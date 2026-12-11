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

/// SSE response headers — Content-Type: text/event-stream, Connection: close.
/// Optionally includes a Set-Cookie header.
pub fn encode_headers(buf: []u8, set_cookie_header: ?[]const u8) usize {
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
const Lines = struct {
    content: []const u8,
    position: usize = 0,
    done: bool = false,
    breaks: usize = 0,
    break_bytes: usize = 0,

    fn next(lines: *Lines) ?[]const u8 {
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
