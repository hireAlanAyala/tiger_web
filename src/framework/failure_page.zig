//! The page the framework answers with when it cannot carry a request
//! out: no sidecar, a timeout, a limit, a query or write that failed.
//! It needs no sidecar, handler or query, so it can be given when none
//! of them can (`docs/internal/decision-teapot.md`).
//!
//! The answer is HTTP 200, as every answer is: the page is the only
//! channel. A navigation gets a whole small document; a Datastar
//! request gets one `datastar-patch-elements` event that appends a
//! notice to the page the user is on (Datastar does not paint an
//! answer with an error status, and replacing their page would lose
//! it). The connection is closed after it, as after every failure.
//!
//! The page says only what the server knows about the outcome
//! (`Outcome`), never the detail of the failure: that is for the log.
//! A failure of an operation that held a slot carries its reference
//! (`PipelineSlot.reference`, 32 lowercase hex digits): the same is in
//! every log line about it and in its record (`failure_record.zig`), so
//! a user's report leads to the record. It says nothing about the
//! application. A request answered before it held a slot (no sidecar
//! ready, every slot stuck) has none, and its page none.
//!
//! Every page carries its outcome in the attribute
//! `data-tiger-web-failure` (on `<body>` for a navigation, on the
//! notice for Datastar). It is how tests and tools tell a failure page
//! from a handler's page (`outcome_of`): there is no response header
//! for it, because the page is the one channel.
//!
//! Not configurable by a project: every response is fixed at comptime.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");

const http = @import("http.zig");
const auth = @import("auth.zig");
const sse = @import("sse.zig");

/// What the server knows about a request it could not carry out, and
/// so what the page may tell the reader.
pub const Outcome = enum {
    /// The server's infrastructure could not do it (no sidecar ready,
    /// every slot stuck, a CALL that could not be sent, no answer in
    /// time, the sidecar gone before the commit, no large response
    /// buffer free), and nothing of the request was applied. Asking
    /// again can work. The reader is told nothing was changed, and to
    /// try again.
    nothing_applied,
    /// The request as it is cannot succeed (an answer over a limit or
    /// one that does not parse, a query or write that failed, a value
    /// over the cell limit), and nothing of it was applied. The reader
    /// is told nothing was changed, and that trying again will not
    /// help.
    failed,
    /// The request's writes committed, and then its page could not be
    /// produced. The reader is told their changes were saved and that
    /// the page could not be shown, so they do not submit them again.
    saved_not_shown,
};

const Wording = struct {
    heading: []const u8,
    paragraph: []const u8,
    /// The value of `data-tiger-web-failure`.
    marker: []const u8,
};

fn wording(comptime outcome: Outcome) Wording {
    return switch (outcome) {
        .nothing_applied => .{
            .heading = "Something went wrong",
            .paragraph = "Nothing was changed. Please try again.",
            .marker = "nothing-applied",
        },
        .failed => .{
            .heading = "This could not be done",
            .paragraph = "Nothing was changed. Trying again will not help.",
            .marker = "failed",
        },
        .saved_not_shown => .{
            .heading = "Your changes were saved",
            .paragraph = "This page could not be shown. Your changes were saved.",
            .marker = "saved-not-shown",
        },
    };
}

const marker_attribute = "data-tiger-web-failure=\"";

/// Before the reference's digits, on both pages.
const reference_label = "Reference: ";
/// Where the digits go: patched at the write (`reference_write`).
const reference_placeholder = "0" ** reference_digits;
const reference_digits = 32;

/// The whole response to a navigation: a complete small document,
/// never cached (it describes one request, not the URL).
fn navigation_response(comptime outcome: Outcome, comptime with_reference: bool) []const u8 {
    const words = comptime wording(outcome);
    const reference = if (with_reference)
        "<p>" ++ reference_label ++ reference_placeholder ++ "</p>\n"
    else
        "";
    const body = "<!DOCTYPE html>\n" ++
        "<html lang=\"en\">\n" ++
        "<head>\n" ++
        "<meta charset=\"utf-8\">\n" ++
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" ++
        "<title>" ++ words.heading ++ "</title>\n" ++
        "<style>body{font-family:system-ui,sans-serif;line-height:1.5;" ++
        "max-width:32rem;margin:4rem auto;padding:0 1rem;color:#222}</style>\n" ++
        "</head>\n" ++
        "<body " ++ marker_attribute ++ words.marker ++ "\">\n" ++
        "<h1>" ++ words.heading ++ "</h1>\n" ++
        "<p>" ++ words.paragraph ++ "</p>\n" ++
        reference ++
        "</body>\n" ++
        "</html>\n";
    return "HTTP/1.1 200 OK\r\n" ++
        "Content-Type: text/html; charset=utf-8\r\n" ++
        "Cache-Control: no-store\r\n" ++
        "Content-Length: " ++ std.fmt.comptimePrint("{d}", .{body.len}) ++ "\r\n" ++
        "Connection: close\r\n" ++
        "\r\n" ++
        body;
}

/// The whole response to a Datastar request: the SSE headers every
/// Datastar answer carries, then one event that appends a notice to
/// the page's body. Data lines are `<key> <value>`, the spelling of
/// Datastar 1.0.0-RC.7 (the version the examples load): `selector`,
/// `mode` (`append` is one of its modes) and `elements`, on one line.
///
/// The notice has no id: a second failure appends a second notice,
/// and ids must not repeat. It sits fixed at the top of the viewport
/// and is removed by a click.
fn datastar_response(comptime outcome: Outcome, comptime with_reference: bool) []const u8 {
    const words = comptime wording(outcome);
    const reference = if (with_reference)
        " <span>" ++ reference_label ++ reference_placeholder ++ "</span>"
    else
        "";
    const element = "<div class=\"tiger-web-failure\" role=\"alert\" " ++
        marker_attribute ++ words.marker ++ "\" onclick=\"this.remove()\" " ++
        "style=\"position:fixed;top:0;left:0;right:0;z-index:2147483647;" ++
        "padding:0.75rem 1rem;background:#fff4f4;color:#222;" ++
        "border-bottom:1px solid #d99;font-family:system-ui,sans-serif;cursor:pointer\">" ++
        "<strong>" ++ words.heading ++ "</strong> " ++ words.paragraph ++ reference ++ "</div>";
    // One data line: the element holds no line break, LF or CR, each
    // of which would end the line and leave the rest out of the event
    // (`sse.zig`).
    comptime {
        @setEvalBranchQuota(8 * element.len);
        assert(std.mem.indexOfAny(u8, element, "\r\n") == null);
    }
    return sse.status_and_headers ++
        "\r\n" ++
        "event: datastar-patch-elements\n" ++
        "data: selector body\n" ++
        "data: mode append\n" ++
        "data: elements " ++ element ++ "\n" ++
        "\n";
}

fn response(
    comptime outcome: Outcome,
    comptime is_datastar_request: bool,
    comptime with_reference: bool,
) []const u8 {
    return if (is_datastar_request)
        datastar_response(outcome, with_reference)
    else
        navigation_response(outcome, with_reference);
}

/// The bytes of a response before the blank line that ends its
/// headers: where a cookie's header goes.
fn response_head_len(comptime bytes: []const u8) usize {
    return (std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse unreachable) + "\r\n".len;
}

/// Where the reference's digits are in a response, after its head.
fn reference_offset(comptime bytes: []const u8) usize {
    @setEvalBranchQuota(16 * bytes.len);
    const label = std.mem.indexOf(u8, bytes, reference_label ++ reference_placeholder).?;
    // One reference in a page, and after the head.
    assert(std.mem.lastIndexOf(u8, bytes, reference_label).? == label);
    assert(label > response_head_len(bytes));
    return label + reference_label.len;
}

/// The longest of the responses, with the longest cookie: what a
/// buffer handed to `write` must hold.
pub const response_size_max: u32 = size_max: {
    @setEvalBranchQuota(100_000);
    var size: usize = 0;
    for (std.enums.values(Outcome)) |outcome| {
        for ([_]bool{ false, true }) |is_datastar_request| {
            for ([_]bool{ false, true }) |with_reference| {
                size = @max(size, response(outcome, is_datastar_request, with_reference).len);
            }
        }
    }
    break :size_max size + auth.set_cookie_header_max;
};

comptime {
    // A failure page goes out of a connection's own send buffer, the
    // smallest a response is ever encoded into.
    assert(response_size_max <= http.send_buf_max);
    assert(response_size_max > 0);
}

/// Copy the failure page for `outcome` into `buffer`, with the
/// `set_cookie` header line when there is one (the server's: a new
/// visitor's cookie, or the session change of writes saved and not
/// shown), and the operation's `reference` when it held a slot; returns
/// its length. The caller sends it and closes the connection.
pub fn write(
    buffer: []u8,
    outcome: Outcome,
    is_datastar_request: bool,
    set_cookie: ?[]const u8,
    reference: ?u128,
) u32 {
    assert(buffer.len >= response_size_max);
    if (set_cookie) |cookie_header| {
        assert(cookie_header.len == auth.set_cookie_header_max);
        assert(std.mem.startsWith(u8, cookie_header, "Set-Cookie: "));
        assert(std.mem.endsWith(u8, cookie_header, "\r\n"));
    }
    if (reference) |value| assert(value != 0);
    switch (outcome) {
        inline else => |outcome_comptime| switch (is_datastar_request) {
            inline else => |datastar_comptime| if (reference) |value| {
                const bytes = comptime response(outcome_comptime, datastar_comptime, true);
                const len = write_bytes(buffer, bytes, set_cookie);
                const offset = comptime reference_offset(bytes);
                const cookie_len = if (set_cookie) |cookie_header| cookie_header.len else 0;
                reference_write(buffer[offset + cookie_len ..][0..reference_digits], value);
                return len;
            } else {
                const bytes = comptime response(outcome_comptime, datastar_comptime, false);
                return write_bytes(buffer, bytes, set_cookie);
            },
        },
    }
}

fn write_bytes(buffer: []u8, comptime bytes: []const u8, set_cookie: ?[]const u8) u32 {
    const head_len = comptime response_head_len(bytes);
    comptime assert(bytes.len + auth.set_cookie_header_max <= response_size_max);
    var pos: usize = 0;
    stdx.copy_disjoint(.exact, u8, buffer[0..head_len], bytes[0..head_len]);
    pos += head_len;
    if (set_cookie) |cookie_header| {
        stdx.copy_disjoint(.exact, u8, buffer[pos..][0..cookie_header.len], cookie_header);
        pos += cookie_header.len;
    }
    const rest = bytes[head_len..];
    stdx.copy_disjoint(.exact, u8, buffer[pos..][0..rest.len], rest);
    pos += rest.len;
    assert(pos <= response_size_max);
    return @intCast(pos);
}

/// The reference as 32 lowercase hex digits, most significant first.
fn reference_write(target: *[reference_digits]u8, reference: u128) void {
    assert(reference != 0);
    const digits = "0123456789abcdef";
    for (target, 0..) |*digit, index| {
        const shift: u7 = @intCast(4 * (reference_digits - 1 - index));
        digit.* = digits[@as(u4, @truncate(reference >> shift))];
    }
}

/// The outcome a failure page carries, or null for any other page:
/// for tests and tools reading answers, never the server's hot path.
/// `body` is the response's body (the event stream for Datastar).
pub fn outcome_of(body: []const u8) ?Outcome {
    const start = std.mem.indexOf(u8, body, marker_attribute) orelse return null;
    const value_start = start + marker_attribute.len;
    const value_len = std.mem.indexOfScalar(u8, body[value_start..], '"') orelse return null;
    const value = body[value_start..][0..value_len];
    inline for (comptime std.enums.values(Outcome)) |outcome| {
        if (std.mem.eql(u8, value, comptime wording(outcome).marker)) return outcome;
    }
    return null;
}

/// The reference a failure page carries, or null for a page that is not
/// one or that has none: for tests and tools, as `outcome_of`.
pub fn reference_of(body: []const u8) ?u128 {
    if (outcome_of(body) == null) return null;
    const start = std.mem.indexOf(u8, body, reference_label) orelse return null;
    const value_start = start + reference_label.len;
    if (body.len < value_start + reference_digits) return null;
    const digits = body[value_start..][0..reference_digits];
    for (digits) |digit| {
        // Lowercase only, as `reference_write` writes.
        if (std.ascii.isUpper(digit)) return null;
    }
    const value = std.fmt.parseInt(u128, digits, 16) catch return null;
    if (value == 0) return null;
    return value;
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

const Parsed = struct {
    head: []const u8,
    body: []const u8,
};

/// Split a response at the blank line, asserting a 200 status line.
fn parse(bytes: []const u8) !Parsed {
    try testing.expect(std.mem.startsWith(u8, bytes, "HTTP/1.1 200 OK\r\n"));
    const head_end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return error.NoHeadEnd;
    return .{ .head = bytes[0 .. head_end + 2], .body = bytes[head_end + 4 ..] };
}

fn header(head: []const u8, comptime name: []const u8) ?[]const u8 {
    const key = "\r\n" ++ name ++ ": ";
    const start = (std.mem.indexOf(u8, head, key) orelse return null) + key.len;
    const end = std.mem.indexOfPos(u8, head, start, "\r\n") orelse return null;
    return head[start..end];
}

test "failure page: navigation is a complete response with its Content-Length" {
    var buffer: [http.send_buf_max]u8 = undefined;
    for (std.enums.values(Outcome)) |outcome| {
        const len = write(&buffer, outcome, false, null, null);
        try testing.expect(len <= response_size_max);
        const parsed = try parse(buffer[0..len]);
        const content_length_text = header(parsed.head, "Content-Length").?;
        const content_length = try std.fmt.parseInt(usize, content_length_text, 10);
        try testing.expectEqual(parsed.body.len, content_length);
        const content_type = header(parsed.head, "Content-Type").?;
        try testing.expectEqualStrings("text/html; charset=utf-8", content_type);
        try testing.expectEqualStrings("no-store", header(parsed.head, "Cache-Control").?);
        try testing.expectEqualStrings("close", header(parsed.head, "Connection").?);
        const document_start = "<!DOCTYPE html>\n<html lang=\"en\">";
        try testing.expect(std.mem.startsWith(u8, parsed.body, document_start));
        try testing.expect(std.mem.endsWith(u8, parsed.body, "</html>\n"));
        try testing.expect(std.mem.indexOf(u8, parsed.body, "<script") == null);
        try testing.expectEqual(@as(?Outcome, outcome), outcome_of(parsed.body));

        const words = switch (outcome) {
            inline else => |o| comptime wording(o),
        };
        const body_open = "<body " ++ marker_attribute;
        try testing.expect(std.mem.indexOf(u8, parsed.body, body_open) != null);
        try testing.expect(std.mem.indexOf(u8, parsed.body, words.heading) != null);
        try testing.expect(std.mem.indexOf(u8, parsed.body, words.paragraph) != null);
    }
}

test "failure page: Datastar is one append event with the SSE headers" {
    var buffer: [http.send_buf_max]u8 = undefined;
    for (std.enums.values(Outcome)) |outcome| {
        const len = write(&buffer, outcome, true, null, null);
        try testing.expect(len <= response_size_max);
        const bytes = buffer[0..len];
        try testing.expect(std.mem.startsWith(u8, bytes, sse.status_and_headers ++ "\r\n"));
        const parsed = try parse(bytes);
        // An event stream has no length: the close ends it.
        try testing.expectEqual(@as(?[]const u8, null), header(parsed.head, "Content-Length"));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, parsed.body, "event: "));
        try testing.expect(std.mem.startsWith(u8, parsed.body, "event: datastar-patch-elements\n" ++
            "data: selector body\ndata: mode append\ndata: elements <div "));
        try testing.expect(std.mem.endsWith(u8, parsed.body, "</div>\n\n"));
        try testing.expect(std.mem.indexOf(u8, parsed.body, " id=") == null);
        try testing.expect(std.mem.indexOf(u8, parsed.body, "onclick=\"this.remove()\"") != null);
        try testing.expectEqual(@as(?Outcome, outcome), outcome_of(parsed.body));
    }
}

test "failure page: every response fits the smallest send buffer" {
    for (std.enums.values(Outcome)) |outcome| {
        for ([_]bool{ false, true }) |is_datastar_request| {
            for ([_]?u128{ null, std.math.maxInt(u128) }) |reference| {
                var buffer: [response_size_max]u8 = undefined;
                const len = write(&buffer, outcome, is_datastar_request, null, reference);
                try testing.expect(len <= http.send_buf_max);
                try testing.expect(len > 0);
            }
        }
    }
}

test "failure page: outcome_of finds none in a page that is not one" {
    try testing.expectEqual(@as(?Outcome, null), outcome_of("<p>ok</p>"));
    try testing.expectEqual(@as(?Outcome, null), outcome_of(marker_attribute ++ "other\""));
    try testing.expectEqual(@as(?Outcome, null), outcome_of(marker_attribute ++ "failed"));
}

test "failure page: a cookie's header sits among the headers, the body unchanged" {
    const cookie = "Set-Cookie: tiger_id=" ++ "a" ** auth.cookie_value_max ++
        "; Path=/; HttpOnly; SameSite=Lax; Max-Age=31536000\r\n";
    comptime assert(cookie.len == auth.set_cookie_header_max);
    var plain: [response_size_max]u8 = undefined;
    var with_cookie: [response_size_max]u8 = undefined;
    for (std.enums.values(Outcome)) |outcome| {
        for ([_]bool{ false, true }) |is_datastar_request| {
            const plain_len = write(&plain, outcome, is_datastar_request, null, 0x1234);
            const len = write(&with_cookie, outcome, is_datastar_request, cookie, 0x1234);
            try testing.expectEqual(plain_len + cookie.len, len);
            const parsed = try parse(with_cookie[0..len]);
            const parsed_plain = try parse(plain[0..plain_len]);
            try testing.expectEqualStrings(parsed_plain.body, parsed.body);
            try testing.expect(std.mem.endsWith(u8, parsed.head, cookie));
            try testing.expectEqual(@as(?Outcome, outcome), outcome_of(parsed.body));
            try testing.expectEqual(@as(?u128, 0x1234), reference_of(parsed.body));
        }
    }
}

test "failure page: the reference is on both pages, and read back; none without it" {
    const reference: u128 = 0x0123456789abcdef_fedcba9876543210;
    const hex = "0123456789abcdeffedcba9876543210";
    var buffer: [response_size_max]u8 = undefined;
    for (std.enums.values(Outcome)) |outcome| {
        for ([_]bool{ false, true }) |is_datastar_request| {
            const len = write(&buffer, outcome, is_datastar_request, null, reference);
            const parsed = try parse(buffer[0..len]);
            try testing.expect(std.mem.indexOf(u8, parsed.body, reference_label ++ hex) != null);
            try testing.expectEqual(@as(?u128, reference), reference_of(parsed.body));
            try testing.expectEqual(@as(?Outcome, outcome), outcome_of(parsed.body));
            if (!is_datastar_request) {
                const length_text = header(parsed.head, "Content-Length").?;
                const length = try std.fmt.parseInt(usize, length_text, 10);
                try testing.expectEqual(parsed.body.len, length);
            }

            const plain_len = write(&buffer, outcome, is_datastar_request, null, null);
            const plain = try parse(buffer[0..plain_len]);
            try testing.expect(std.mem.indexOf(u8, plain.body, reference_label) == null);
            try testing.expectEqual(@as(?u128, null), reference_of(plain.body));
            try testing.expectEqual(@as(?Outcome, outcome), outcome_of(plain.body));
        }
    }
    // A handler's page that says "Reference: " is not a failure page.
    try testing.expectEqual(@as(?u128, null), reference_of("<p>" ++ reference_label ++ hex));
}
