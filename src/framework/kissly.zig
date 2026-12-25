//! The browser engine's answers on the wire (`docs/plans/client-travel.md`,
//! section 3): what the server sends a page that runs the engine, built
//! from a render's list of items as the sidecar sent them. Pure: no
//! server, no connection, no allocation. The server picks the form
//! (`server_answers.zig`) and gives the buffer; this file writes into
//! it and says how many bytes it will take, so that a size is checked
//! before any write of the answer is applied.
//!
//! Every answer carries a stamp, `<build> <sum>`: the build, the digest
//! of the engine's file the project was built with (`App.engine`), and
//! the sum, the checksum of the list as the sidecar encoded it (`sum`),
//! each as 32 lowercase hex digits.
//!
//! - A call's answer and a live event: one server-sent event named
//!   `kissly` (`event_write`): the stamp line, then each item in the
//!   list's order; markup one `data:` line a line of it (`html` begins an
//!   item, `+` continues it; CR LF and CR sent as LF), a `js` or
//!   `signals` item one line; a placement its kind and selector on one
//!   line (`append #list`), then its markup a `+` line a line of it; a
//!   removal its kind and selector on one line (`remove #row-7`).
//! - A navigation's document (`document_write`): the html items as they
//!   are, then one inert answer script holding the stamp (and `live`
//!   for a live operation) and the js and signals items, one a line.
//!   Markup that is not a whole document is put inside one that loads
//!   the engine (`document_wraps`), as the stand-in does
//!   (`packages/client/test/stand_in/wire.js`).
//!
//! The engine reads what this writes (`packages/client/src/wire.js`):
//! the vectors this file writes (`packages/vectors/answer_vectors.json`)
//! hold the bytes for a set of fixed answers, and the engine's reader and
//! the stand-in are tested against them (`packages/client/test/vectors_test.js`).

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const protocol = @import("protocol.zig");
const sse = @import("sse.zig");
const checksum = @import("checksum.zig");

pub const ItemKind = protocol.ItemKind;

/// One item of a checked list: its kind and its bytes, a slice of the
/// answer it was read from.
pub const Item = struct {
    kind: ItemKind,
    bytes: []const u8,
};

/// The stamp of an answer: the build it was made for and its sum.
pub const Stamp = struct {
    build: u128,
    sum: u128,
};

/// The header a document that runs the engine is sent with: its scripts
/// are the engine's file and the project's own, from the server's
/// origin; no plugin; no `<base>`. Styles are not restricted
/// (`docs/plans/client-travel.md`, "Chosen here").
pub const policy_header = "Content-Security-Policy: script-src 'self'; " ++
    "object-src 'none'; base-uri 'none'\r\n";

const event_head = "event: kissly\n";
const stamp_prefix = "data: at ";
const html_prefix = "data: html";
const continued_prefix = "data: +";
const data_prefix = "data: ";
const script_open = "<script type=\"kissly-answer\">\nat ";
const script_close = "</script>";
const live_word = " live";
const hex_digits = 32;
const stamp_size = hex_digits + 1 + hex_digits;

/// What a document whose markup is not a whole document is put inside,
/// up to the engine's address and from it: the stand-in's
/// (`documentOf` in `packages/client/test/stand_in/wire.js`), so that a
/// page asked for by a navigation runs the engine.
const wrap_before_build = "<!DOCTYPE html><html><head><meta charset=\"utf-8\">" ++
    "<script src=/kissly-";
const wrap_after_build = ".js></script></head><body>";

/// The bytes the wrap adds.
pub const wrap_size = wrap_before_build.len + hex_digits + wrap_after_build.len;

/// The items of a list the server checked (`sidecar_answer.zig`,
/// `items_read`): `[count]` then per item `[kind][len: u32 BE][bytes]`.
/// Each is a slice of `list`, in order, in `out`.
pub fn items_of(list: []const u8, out: *[protocol.items_max]Item) []const Item {
    assert(list.len >= 1);
    const count = list[0];
    assert(count <= protocol.items_max);
    var pos: usize = 1;
    for (out[0..count]) |*item| {
        const kind = std.meta.intToEnum(ItemKind, list[pos]) catch unreachable;
        const len = std.mem.readInt(u32, list[pos + 1 ..][0..4], .big);
        pos += protocol.item_header_size;
        item.* = .{ .kind = kind, .bytes = list[pos..][0..len] };
        pos += len;
    }
    assert(pos == list.len);
    return out[0..count];
}

/// The sum of a list: the checksum of its bytes as the sidecar encoded
/// them, from its count to its last byte. Streamed, so that a list the
/// server made (a native page, a notice) need not be encoded first.
/// The same as `checksum(list)` for a list read from an answer
/// (`SidecarAnswer.Slot.handle_items_checksum`).
pub fn sum(items: []const Item) u128 {
    assert(items.len <= protocol.items_max);
    var stream = checksum.ChecksumStream.init();
    const count = [1]u8{@intCast(items.len)};
    stream.add(&count);
    for (items) |item| {
        var header: [protocol.item_header_size]u8 = undefined;
        header[0] = @intFromEnum(item.kind);
        std.mem.writeInt(u32, header[1..5], @intCast(item.bytes.len), .big);
        stream.add(&header);
        stream.add(item.bytes);
    }
    return stream.finish();
}

/// The bytes of an event with no item: its name, its stamp and the
/// blank line that ends it.
pub const event_empty_size = event_head.len + stamp_prefix.len + stamp_size + 1 + 1;

/// The bytes one line of markup adds to an event beside its own: its
/// prefix, the space after it and its line feed.
pub const html_line_overhead = html_prefix.len + 2;

/// The selector of a placement or a removal (`ItemKind.targets`): a
/// removal's bytes, a placement's up to its line feed, which the server
/// checked is there (`sidecar_answer.zig`, `item_check`).
pub fn selector_of(item: Item) []const u8 {
    assert(item.kind.targets());
    if (item.kind == .remove) return item.bytes;
    const at = std.mem.indexOfScalar(u8, item.bytes, '\n').?;
    return item.bytes[0..at];
}

/// The markup of an item: an html item's bytes, a placement's past its
/// selector and line feed, none of any other.
pub fn markup_of(item: Item) []const u8 {
    if (item.kind == .html) return item.bytes;
    if (!item.kind.places()) return item.bytes[0..0];
    return item.bytes[selector_of(item).len + 1 ..];
}

/// The bytes `event_write` writes for `items`.
pub fn event_size(items: []const Item) usize {
    var size: usize = event_empty_size;
    for (items) |item| size += item_event_size(item);
    return size;
}

fn item_event_size(item: Item) usize {
    switch (item.kind) {
        .html => return markup_lines_size(item.bytes, html_prefix.len),
        .js, .signals, .remove => {
            return data_prefix.len + @tagName(item.kind).len + 1 + item.bytes.len + 1;
        },
        .append, .prepend, .before, .after => {
            const selector = selector_of(item);
            return data_prefix.len + @tagName(item.kind).len + 1 + selector.len + 1 +
                markup_lines_size(markup_of(item), continued_prefix.len);
        },
    }
}

/// The bytes of markup's data lines: the first under a prefix of
/// `first_len` bytes, each after it under `+`.
fn markup_lines_size(markup: []const u8, first_len: usize) usize {
    var lines = sse.Lines{ .content = markup };
    var size: usize = 0;
    var first = true;
    while (lines.next()) |line| {
        const prefix_len = if (first) first_len else continued_prefix.len;
        first = false;
        size += prefix_len + (if (line.len > 0) 1 + line.len else 0) + 1;
    }
    assert(!first);
    return size;
}

/// Markup's data lines, the first under `first`, each after it under
/// `+`: one line of the markup a line, CR LF and CR sent as LF.
fn markup_lines_write(out: *Out, markup: []const u8, first: []const u8) void {
    var lines = sse.Lines{ .content = markup };
    var at_first = true;
    while (lines.next()) |line| {
        out.raw(if (at_first) first else continued_prefix);
        at_first = false;
        if (line.len > 0) {
            out.raw(" ");
            out.raw(line);
        }
        out.raw("\n");
    }
    assert(!at_first);
}

/// Write the one `kissly` event of `items` under `stamp` at the start of
/// `buf`, which holds `event_size(items)`; returns that.
pub fn event_write(buf: []u8, stamp: Stamp, items: []const Item) usize {
    assert(items.len <= protocol.items_max);
    var out = Out{ .buf = buf };
    out.raw(event_head);
    out.raw(stamp_prefix);
    out.stamp(stamp);
    out.raw("\n");
    for (items) |item| {
        switch (item.kind) {
            .html => markup_lines_write(&out, item.bytes, html_prefix),
            // Its kind and selector on one line (the server refused a
            // control byte in a selector, `selector_length`), then its
            // markup's lines, each continued.
            .append, .prepend, .before, .after, .remove => {
                out.raw(data_prefix);
                out.raw(@tagName(item.kind));
                out.raw(" ");
                out.raw(selector_of(item));
                out.raw("\n");
                if (item.kind.places()) {
                    markup_lines_write(&out, markup_of(item), continued_prefix);
                }
            },
            .js, .signals => {
                // One line: the server refused a line break in either
                // (`sidecar_answer.zig`, `item_check`); its writer checks
                // it again with `constants.verify` (`server_answers.zig`,
                // `items_verify`), which this pure file does not import.
                out.raw(data_prefix);
                out.raw(@tagName(item.kind));
                out.raw(" ");
                out.raw(item.bytes);
                out.raw("\n");
            },
        }
    }
    out.raw("\n");
    return out.pos;
}

/// The bytes `script_write` writes.
pub fn script_size(items: []const Item, live: bool) usize {
    var size: usize = script_open.len + stamp_size + (if (live) live_word.len else 0) + 1;
    for (items) |item| {
        // A document carries no placement or removal: the server refused
        // a navigation's answer with one (`items_unplaceable`).
        assert(!item.kind.targets());
        if (item.kind == .html) continue;
        size += @tagName(item.kind).len + 1 + item.bytes.len + 1;
    }
    return size + script_close.len;
}

/// The answer script a document ends with: the stamp, `live` for a live
/// operation, then the js and signals items, one a line, in the list's
/// order. Inert: the browser runs no script of its type, and no item
/// holds a `<` that could end it.
pub fn script_write(buf: []u8, stamp: Stamp, live: bool, items: []const Item) usize {
    var out = Out{ .buf = buf };
    out.raw(script_open);
    out.stamp(stamp);
    if (live) out.raw(live_word);
    out.raw("\n");
    for (items) |item| {
        assert(!item.kind.targets());
        if (item.kind == .html) continue;
        // Refused by the server (`item_check`), checked again by its
        // writer with `constants.verify` (`items_verify`).
        out.raw(@tagName(item.kind));
        out.raw(" ");
        out.raw(item.bytes);
        out.raw("\n");
    }
    out.raw(script_close);
    return out.pos;
}

/// Whether a document's markup, its html items joined, is put inside
/// the wrap: unless it begins, after spaces, tabs and line breaks, with
/// `<!doctype` or `<html`, in any case (the stand-in's `documentIs`;
/// markup holds no other control byte, `item_check`).
/// Reads at most the markup's first white space and nine bytes.
pub fn document_wraps(items: []const Item) bool {
    const words = [_][]const u8{ "<!doctype", "<html" };
    var prefix: [9]u8 = undefined;
    var prefix_len: usize = 0;
    var started = false;
    outer: for (items) |item| {
        if (item.kind != .html) continue;
        for (item.bytes) |byte| {
            const space = byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
            if (!started and space) continue;
            started = true;
            prefix[prefix_len] = std.ascii.toLower(byte);
            prefix_len += 1;
            if (prefix_len == prefix.len) break :outer;
        }
    }
    for (words) |word| {
        if (prefix_len >= word.len and std.mem.eql(u8, prefix[0..word.len], word)) return false;
    }
    return true;
}

/// The bytes of a document: its markup (wrapped or not), then its script.
pub fn document_size(items: []const Item, live: bool) usize {
    var size: usize = if (document_wraps(items)) wrap_size else 0;
    for (items) |item| {
        if (item.kind == .html) size += item.bytes.len;
    }
    return size + script_size(items, live);
}

/// Write a navigation's document at the start of `buf`: the html items
/// in order, inside the wrap when `document_wraps`, then the answer
/// script. Returns `document_size(items, live)`.
pub fn document_write(buf: []u8, stamp: Stamp, live: bool, items: []const Item) usize {
    var out = Out{ .buf = buf };
    const wraps = document_wraps(items);
    if (wraps) {
        out.raw(wrap_before_build);
        out.hex(stamp.build);
        out.raw(wrap_after_build);
    }
    for (items) |item| {
        if (item.kind == .html) out.raw(item.bytes);
    }
    out.pos += script_write(buf[out.pos..], stamp, live, items);
    return out.pos;
}

/// The engine's script element for `build`, as the stand-in writes it
/// (`engineElement` in `packages/client/test/stand_in/pages/head.js`):
/// what the server's own documents carry (`failure_page.zig`).
pub const element_size = "<script src=/kissly-".len + hex_digits + ".js></script>".len;

pub fn element_write(buf: *[element_size]u8, build: u128) void {
    var out = Out{ .buf = buf };
    out.raw("<script src=/kissly-");
    out.hex(build);
    out.raw(".js></script>");
    assert(out.pos == element_size);
}

/// A number as 32 lowercase hex digits, most significant first.
pub fn hex_write(target: *[hex_digits]u8, value: u128) void {
    const digits = "0123456789abcdef";
    for (target, 0..) |*digit, index| {
        const shift: u7 = @intCast(4 * (hex_digits - 1 - index));
        digit.* = digits[@as(u4, @truncate(value >> shift))];
    }
}

const Out = struct {
    buf: []u8,
    pos: usize = 0,

    fn raw(out: *Out, bytes: []const u8) void {
        stdx.copy_disjoint(.exact, u8, out.buf[out.pos..][0..bytes.len], bytes);
        out.pos += bytes.len;
    }

    fn hex(out: *Out, value: u128) void {
        hex_write(out.buf[out.pos..][0..hex_digits], value);
        out.pos += hex_digits;
    }

    fn stamp(out: *Out, value: Stamp) void {
        out.hex(value.build);
        out.raw(" ");
        out.hex(value.sum);
    }
};

comptime {
    assert(event_empty_size == 90);
    assert(wrap_size == 127);
    assert(policy_header.len == 80);
}

// =====================================================================
// The cross-language vectors: generated from this file, never written
// by hand. For each fixed answer: its items, its stamp, and the bytes of
// its event, its answer script and its document. The engine's reader
// must read them back to the items, and the stand-in must write the same
// bytes (`packages/client/test/vectors_test.js`). `zig build unit-test`
// writes them; the committed file must be what it wrote (the gates
// refuse a tree that is not).
// =====================================================================

const vector_build: u128 = 0x00112233445566778899aabbccddeeff;

const VectorCase = struct {
    name: []const u8,
    live: bool,
    items: []const Item,
};

fn html(bytes: []const u8) Item {
    return .{ .kind = .html, .bytes = bytes };
}
fn js(bytes: []const u8) Item {
    return .{ .kind = .js, .bytes = bytes };
}
fn signals(bytes: []const u8) Item {
    return .{ .kind = .signals, .bytes = bytes };
}
fn placed(kind: ItemKind, bytes: []const u8) Item {
    assert(kind.targets());
    return .{ .kind = kind, .bytes = bytes };
}

const vector_cases = [_]VectorCase{
    .{ .name = "no items", .live = false, .items = &.{} },
    .{ .name = "one fragment", .live = false, .items = &.{html("<div id=\"a\">A</div>")} },
    .{ .name = "a document, live", .live = true, .items = &.{
        html("<!DOCTYPE html>\n<html><head><title>T</title></head>\n" ++
            "<body><ul id=\"l\"></ul></body></html>\n"),
    } },
    .{ .name = "a document after white space, any case", .live = false, .items = &.{
        html(" \t\r\n<HTML><body>x</body></HTML>"),
    } },
    .{ .name = "the order: html, js, html, signals", .live = false, .items = &.{
        html("<div id=\"a\"><span>A1</span></div>"),
        js("{\"code\":\"window.__order = 1\",\"values\":{}}"),
        html("<div id=\"c\">C1</div>"),
        signals("{\"d\":\"after1\",\"n\":2.5,\"ok\":true}"),
    } },
    .{ .name = "edges: adjacent, empty, trailing break, CR LF, CR", .live = false, .items = &.{
        html("<b id=\"x1\">1</b>"),
        html("<b id=\"x2\">2</b>"),
        html(""),
        html("<p id=\"x3\">t</p>\n"),
        html("<textarea id=\"x4\">a\r\nb\rc</textarea>"),
        html("a\n\nb"),
        html("\n"),
    } },
    .{ .name = "values escaped and not", .live = false, .items = &.{
        js("{\"code\":\"f(s)\",\"values\":{\"s\":" ++
            "\"\\u003c/script\\u003e\\\"'` \\\\ ${x} \u{2028}\u{2029} caf\u{e9}\"}}"),
        signals("{\"message\":\"Saved \\u003cb\\u003e\",\"count\":0}"),
    } },
    .{ .name = "signals alone, live", .live = true, .items = &.{
        signals("{\"message\":\"Saved\"}"),
    } },
    .{ .name = "non-ASCII markup", .live = false, .items = &.{
        html("<p id=\"u\">caf\u{e9} \u{1f600} \u{2028}</p>"),
    } },
    // Protocol 23: a placement's selector on its kind's line, its markup
    // on `+` lines; a removal one line. No document carries one.
    .{ .name = "placements and a removal, in order", .live = false, .items = &.{
        placed(.append, "#list\n<li id=\"r3\">three</li>"),
        signals("{\"count\":3}"),
        placed(.prepend, "ul > li:first-child\n<b>new</b>"),
        placed(.before, "[data-row=\"7\"]\n<hr>"),
        placed(.after, ".cart\n<p id=\"a\">a\nb</p>\n"),
        placed(.remove, "#row-\u{e9}"),
    } },
    .{ .name = "a placement of nothing, and of an empty line", .live = false, .items = &.{
        placed(.append, "#a\n"),
        placed(.after, "#b\n\n"),
    } },
};

/// The cross-language vectors (`packages/vectors/answer_vectors.json`):
/// compared with the committed file on every run, written only when
/// asked (`vectors.zig`). A change to the wire form shows as a failure
/// here until the file is written again and the engine's reader and the
/// stand-in pass it (`packages/client/test/vectors_test.js`).
const vectors_path = "packages/vectors/answer_vectors.json";

test "kissly: the cross-language vectors are the committed ones" {
    const allocator = std.testing.allocator;
    const written = try vectors_write(allocator);
    defer allocator.free(written);

    try @import("vectors.zig").check(vectors_path, .text, written);
}

fn vectors_write(allocator: std.mem.Allocator) ![]u8 {
    const http_response = @import("http_response.zig");
    var list = std.ArrayList(u8).init(allocator);
    errdefer list.deinit();

    const w = list.writer();
    const scratch = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(scratch);

    try w.print("{{\n  \"label\": \"tiger_web.kissly.answers.v2\",\n", .{});
    try w.print("  \"build\": \"{x:0>32}\",\n  \"answers\": [\n", .{vector_build});
    for (vector_cases, 0..) |case, index| {
        const stamp: Stamp = .{ .build = vector_build, .sum = sum(case.items) };
        try w.writeAll("    {\"name\": ");
        try std.json.stringify(case.name, .{}, w);
        try w.print(", \"live\": {}, \"sum\": \"{x:0>32}\",\n      \"items\": [", .{
            case.live,
            stamp.sum,
        });
        for (case.items, 0..) |item, item_index| {
            if (item_index > 0) try w.writeAll(", ");
            try w.print("{{\"kind\": \"{s}\", \"text\": ", .{@tagName(item.kind)});
            try std.json.stringify(item.bytes, .{}, w);
            try w.writeAll("}");
        }
        try w.writeAll("],\n      \"event\": ");
        const event_len = event_write(scratch, stamp, case.items);
        try std.testing.expectEqual(event_size(case.items), event_len);
        try std.json.stringify(scratch[0..event_len], .{}, w);
        // A list that places or removes has no document: a navigation's
        // answer with one is refused (`items_unplaceable`).
        const targets = for (case.items) |item| {
            if (item.kind.targets()) break true;
        } else false;
        if (targets) {
            try w.writeAll(",\n      \"script\": null,\n      \"document\": null");
            try w.writeAll(",\n      \"call_response\": ");
            var call_len_placed = sse.encode_headers(scratch, null, null);
            call_len_placed += event_write(scratch[call_len_placed..], stamp, case.items);
            try std.json.stringify(scratch[0..call_len_placed], .{}, w);
            try w.writeAll(",\n      \"document_response\": null");
            try vector_stream_write(w, scratch, stamp, case.items);
            try w.print("}}{s}\n", .{if (index + 1 < vector_cases.len) "," else ""});
            continue;
        }
        try w.writeAll(",\n      \"script\": ");
        const script_len = script_write(scratch, stamp, case.live, case.items);
        try std.testing.expectEqual(script_size(case.items, case.live), script_len);
        try std.json.stringify(scratch[0..script_len], .{}, w);
        try w.writeAll(",\n      \"document\": ");
        const document_len = document_write(scratch, stamp, case.live, case.items);
        try std.testing.expectEqual(document_size(case.items, case.live), document_len);
        try std.json.stringify(scratch[0..document_len], .{}, w);

        // A call's whole response: its headers, then its event.
        try w.writeAll(",\n      \"call_response\": ");
        var call_len = sse.encode_headers(scratch, null, null);
        call_len += event_write(scratch[call_len..], stamp, case.items);
        try std.json.stringify(scratch[0..call_len], .{}, w);
        // A navigation's whole response: its head (Content-Length, the
        // policy), then its document.
        try w.writeAll(",\n      \"document_response\": ");
        const body = scratch[http_response.header_reserve..];
        const body_len = document_write(body, stamp, case.live, case.items);
        const document_response = http_response.backfill_headers(scratch, body_len, null, true);
        try std.json.stringify(
            scratch[document_response.offset..][0..document_response.len],
            .{},
            w,
        );
        try vector_stream_write(w, scratch, stamp, case.items);
        try w.print("}}{s}\n", .{if (index + 1 < vector_cases.len) "," else ""});
    }
    try w.writeAll("  ],\n");
    try vectors_write_framework(w, scratch);
    try w.writeAll("}\n");
    return list.toOwnedSlice();
}

/// A stream: its opening (headers and the first event's chunk), and the
/// event as a later chunk.
fn vector_stream_write(w: anytype, scratch: []u8, stamp: Stamp, items: []const Item) !void {
    try w.writeAll(",\n      \"stream_open\": ");
    const opened_len = event_write(scratch[sse.stream_event_offset..], stamp, items);
    const opened = sse.stream_open_frame(scratch, null, opened_len);
    try std.json.stringify(scratch[opened.offset..][0..opened.len], .{}, w);
    try w.writeAll(",\n      \"stream_event\": ");
    const again_len = event_write(scratch[sse.stream_event_offset..], stamp, items);
    const again = sse.stream_event_frame(scratch, again_len);
    try std.json.stringify(scratch[again.offset..][0..again.len], .{}, w);
}

/// The framework's own answers to the engine: a stream's end, the
/// refusal for room, and the notices (`failure_page.write_engine`).
fn vectors_write_framework(w: anytype, scratch: []u8) !void {
    const failure_page = @import("failure_page.zig");
    try w.writeAll("  \"stream_end\": ");
    try std.json.stringify(sse.stream_end_chunk, .{}, w);
    // The engine's refusal for room: the retry, then the terminating
    // chunk at once (`Connection.stream_refuse`).
    try w.writeAll(",\n  \"stream_refusal\": ");
    const refusal_retry_ms = 2_500;
    const refusal = sse.encode_stream_refusal(scratch, null, refusal_retry_ms);
    const refusal_end = refusal.offset + refusal.len;
    const end_chunk = sse.stream_end_chunk;
    stdx.copy_disjoint(.exact, u8, scratch[refusal_end..][0..end_chunk.len], end_chunk);
    const refusal_bytes = scratch[refusal.offset..][0 .. refusal.len + sse.stream_end_chunk.len];
    try std.json.stringify(refusal_bytes, .{}, w);
    try w.print(",\n  \"stream_refusal_retry_ms\": {d},\n  \"notices\": [\n", .{
        refusal_retry_ms,
    });
    const notices = std.enums.values(failure_page.Notice);
    for (notices, 0..) |notice, index| {
        const len =
            failure_page.write_engine(scratch, notice, vector_build, null, null, null, null);
        try w.print("    {{\"notice\": \"{s}\", \"response\": ", .{@tagName(notice)});
        try std.json.stringify(scratch[0..len], .{}, w);
        try w.print("}}{s}\n", .{if (index + 1 < notices.len) "," else ""});
    }
    try w.writeAll("  ]\n");
}

test "kissly: the sum is the checksum of the encoded list, and covers every item" {
    var list: [256]u8 = undefined;
    const case = vector_cases[4];
    var pos: usize = 1;
    list[0] = @intCast(case.items.len);
    for (case.items) |item| {
        list[pos] = @intFromEnum(item.kind);
        std.mem.writeInt(u32, list[pos + 1 ..][0..4], @intCast(item.bytes.len), .big);
        pos += protocol.item_header_size;
        stdx.copy_disjoint(.exact, u8, list[pos..][0..item.bytes.len], item.bytes);
        pos += item.bytes.len;
    }
    try std.testing.expectEqual(checksum.checksum(list[0..pos]), sum(case.items));
    var out: [protocol.items_max]Item = undefined;
    const read = items_of(list[0..pos], &out);
    try std.testing.expectEqual(case.items.len, read.len);
    // A list that differs only in its signals item has another sum.
    var changed = case.items[0..4].*;
    changed[3] = signals("{\"d\":\"after2\",\"n\":2.5,\"ok\":true}");
    try std.testing.expect(sum(&changed) != sum(case.items));
    // And one with the same bytes, split differently, too.
    const joined = [_]Item{html("<div id=\"a\"><span>A1</span></div><div id=\"c\">C1</div>")};
    const split = [_]Item{
        html("<div id=\"a\"><span>A1</span></div>"),
        html("<div id=\"c\">C1</div>"),
    };
    try std.testing.expect(sum(&joined) != sum(&split));
}

test "kissly: a fragment is wrapped, a document is not" {
    try std.testing.expect(document_wraps(&.{html("<div>x</div>")}));
    try std.testing.expect(document_wraps(&.{}));
    try std.testing.expect(document_wraps(&.{ html(""), html("  <p>") }));
    try std.testing.expect(!document_wraps(&.{html("<!doctype html>")}));
    try std.testing.expect(!document_wraps(&.{ html("  "), html("<HtMl>") }));
    const script_first = [_]Item{ js("{\"code\":\"\",\"values\":{}}"), html("\n<!DOCTYPE html>") };
    try std.testing.expect(!document_wraps(&script_first));
    try std.testing.expect(document_wraps(&.{html("<htm")}));
}
