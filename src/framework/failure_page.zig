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
//!
//! In development the page also shows the failure's record
//! (`write_development`): the server was started with
//! `--failures-on-page`, which `tiger-web dev` passes and nothing else
//! implies. The record is put under the plain message, in the same
//! response: the operation, the stage, the cause and its kind, what was
//! applied, how long the CALL took, the sidecar's error text, and the
//! commands that read and replay it. A page without that flag is the
//! production page, byte for byte (`write`): what went wrong is the
//! developer's, never the browser's (`docs/internal/decision-teapot.md`),
//! and a handler's error text may hold anything its code put there.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");

const http = @import("http.zig");
const auth = @import("auth.zig");
const sse = @import("sse.zig");
const protocol = @import("protocol.zig");
const failure_record = @import("failure_record.zig");
const cross_site = @import("cross_site.zig");
const kissly = @import("kissly.zig");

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

/// What a page says beyond its outcome, where the server knows more
/// that is true for the reader. Its outcome is the same, and so its
/// marker: tools and tests read the outcome (`outcome_of`).
pub const Words = enum {
    /// The outcome's own words.
    outcome,
    /// A navigation (a form or a link with no script, or another
    /// program) to a write whose render answered for the page's script,
    /// a js or signals item (cause `items_undeliverable`): only the
    /// engine's call carries one, and the answer was refused before the
    /// commit. Outcome `failed`, never to a Datastar request, whose page
    /// did run its script.
    needs_script,
};

const Wording = struct {
    heading: []const u8,
    paragraph: []const u8,
    /// The value of `data-tiger-web-failure`.
    marker: []const u8,
};

fn wording(comptime outcome: Outcome) Wording {
    return words_wording(outcome, .outcome);
}

fn words_wording(comptime outcome: Outcome, comptime words: Words) Wording {
    if (words == .needs_script) {
        assert(outcome == .failed);
        return .{
            .heading = "This page needs its script",
            .paragraph = "Its script did not run, so this could not be done. " ++
                "Nothing was changed.",
            .marker = wording(.failed).marker,
        };
    }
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
fn navigation_response(
    comptime outcome: Outcome,
    comptime words: Words,
    comptime with_reference: bool,
) []const u8 {
    const body = navigation_body(outcome, words, with_reference);
    return navigation_head(std.fmt.comptimePrint("{d}", .{body.len})) ++ "\r\n" ++ body;
}

/// A navigation's headers, but the blank line that ends them: where a
/// cookie's header goes.
fn navigation_head(comptime content_length: []const u8) []const u8 {
    return "HTTP/1.1 200 OK\r\n" ++
        "Content-Type: text/html; charset=utf-8\r\n" ++
        "Cache-Control: no-store\r\n" ++
        "Content-Length: " ++ content_length ++ "\r\n" ++
        "Connection: close\r\n";
}

fn navigation_body(
    comptime outcome: Outcome,
    comptime page_words: Words,
    comptime with_reference: bool,
) []const u8 {
    const words = comptime words_wording(outcome, page_words);
    const reference = if (with_reference)
        "<p>" ++ reference_label ++ reference_placeholder ++ "</p>\n"
    else
        "";
    return "<!DOCTYPE html>\n" ++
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
    comptime words: Words,
    comptime is_datastar_request: bool,
    comptime with_reference: bool,
) []const u8 {
    if (words == .needs_script) assert(!is_datastar_request);
    return if (is_datastar_request)
        datastar_response(outcome, with_reference)
    else
        navigation_response(outcome, words, with_reference);
}

/// Whether `words` is said on a page of `outcome`: the outcome's own
/// on every page; that the page needs its script, on a navigation's
/// page of a failure.
fn words_valid(outcome: Outcome, words: Words, is_datastar_request: bool) bool {
    return switch (words) {
        .outcome => true,
        .needs_script => outcome == .failed and !is_datastar_request,
    };
}

/// The bytes of a response before the blank line that ends its
/// headers: where a cookie's header goes.
fn response_head_len(comptime bytes: []const u8) usize {
    return (std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse unreachable) + "\r\n".len;
}

/// Where the reference's digits are in a response, after its head.
fn reference_offset(comptime bytes: []const u8) usize {
    return comptime offset: {
        @setEvalBranchQuota(16 * bytes.len);
        const label = std.mem.indexOf(u8, bytes, reference_label ++ reference_placeholder).?;
        // One reference in a page, and after the head.
        assert(std.mem.lastIndexOf(u8, bytes, reference_label).? == label);
        assert(label > response_head_len(bytes));
        break :offset label + reference_label.len;
    };
}

/// The longest of the responses, with the longest cookie: what a
/// buffer handed to `write` must hold.
pub const response_size_max: u32 = size_max: {
    @setEvalBranchQuota(100_000);
    var size: usize = 0;
    for (std.enums.values(Outcome)) |outcome| {
        for (std.enums.values(Words)) |words| {
            for ([_]bool{ false, true }) |is_datastar_request| {
                if (!words_valid(outcome, words, is_datastar_request)) continue;
                for ([_]bool{ false, true }) |with_reference| {
                    size = @max(
                        size,
                        response(outcome, words, is_datastar_request, with_reference).len,
                    );
                }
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

/// Copy the failure page for `outcome` into `buffer`, in `words`, with
/// the `set_cookie` header line when there is one (the server's: a new
/// visitor's cookie, or the session change of writes saved and not
/// shown), and the operation's `reference` when it held a slot; returns
/// its length. The caller sends it and closes the connection.
pub fn write(
    buffer: []u8,
    outcome: Outcome,
    words: Words,
    is_datastar_request: bool,
    set_cookie: ?[]const u8,
    reference: ?u128,
) u32 {
    assert(buffer.len >= response_size_max);
    assert(words_valid(outcome, words, is_datastar_request));
    if (set_cookie) |cookie_header| {
        assert(cookie_header.len == auth.set_cookie_header_max);
        assert(std.mem.startsWith(u8, cookie_header, "Set-Cookie: "));
        assert(std.mem.endsWith(u8, cookie_header, "\r\n"));
    }
    if (reference) |value| assert(value != 0);
    return switch (words) {
        inline else => |words_comptime| write_words(
            buffer,
            outcome,
            words_comptime,
            is_datastar_request,
            set_cookie,
            reference,
        ),
    };
}

fn write_words(
    buffer: []u8,
    outcome: Outcome,
    comptime words: Words,
    is_datastar_request: bool,
    set_cookie: ?[]const u8,
    reference: ?u128,
) u32 {
    switch (outcome) {
        inline else => |outcome_comptime| switch (is_datastar_request) {
            inline else => |datastar_comptime| {
                // `write` asserted the combination.
                if (comptime !words_valid(outcome_comptime, words, datastar_comptime)) {
                    unreachable;
                } else if (reference) |value| {
                    const bytes = comptime response(
                        outcome_comptime,
                        words,
                        datastar_comptime,
                        true,
                    );
                    const len = write_bytes(buffer, bytes, set_cookie);
                    const offset = comptime reference_offset(bytes);
                    const cookie_len = if (set_cookie) |cookie_header| cookie_header.len else 0;
                    reference_write(buffer[offset + cookie_len ..][0..reference_digits], value);
                    return len;
                } else {
                    const bytes = comptime response(
                        outcome_comptime,
                        words,
                        datastar_comptime,
                        false,
                    );
                    return write_bytes(buffer, bytes, set_cookie);
                }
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

// =====================================================================
// The record on the page, in development (`--failures-on-page`).
// =====================================================================

/// The longest operation or stage name the page shows. The server
/// asserts at compile time that its operations' names fit
/// (`server_failures.zig`); a stage's and a cause's are the record's own
/// tags, all shorter.
pub const name_max = 128;

/// The longest database path the page's commands name. `main.zig`
/// refuses `--failures-on-page` with a longer `--db`, rather than show a
/// command cut short: 1,024 bytes is past any path a developer types,
/// and it keeps the page inside a connection's send buffer
/// (`development_response_size_max`).
pub const db_path_max = 1024;

/// The most bytes one byte of the database path becomes in a command:
/// a `'` is closed, escaped and opened again for the shell (`'\''`, four
/// bytes), each `'` of which is `&#39;` for HTML: 5 + 1 + 5 + 5 = 16. Any
/// other byte is at most `&quot;`, 6.
const path_byte_growth_max = 16;

/// A path in a command: each byte at its most, the quotes around it
/// (`&#39;` each), and `./` before one that begins with `-`, which the
/// command would take for a flag.
const command_path_max = db_path_max * path_byte_growth_max + 2 * "&#39;".len + "./".len;

/// The most bytes one byte of shown text becomes: `&quot;`. A line
/// break is `&#10;` or `&#13;`, 5, so that the section is one line, as a
/// Datastar event's data line must be (`sse.zig`).
const escaped_growth_max = 6;

/// The section's own words, every shown value aside. Measured by the
/// test "the record's section: the worst case fits", which writes every
/// value at its longest: about 1,200 bytes today, given room to be
/// reworded.
const section_words_max = 2048;

/// The longest section: its words; an operation's and a stage's name; a
/// cause and its kind (the record's tags, inside `name_max` each); the
/// sidecar's error text escaped (`protocol.failure_text_max`, 1,024
/// bytes, 6 each at most: 6,144); a duration; a log entry's number (20
/// digits); and the two commands, each a path and a reference.
/// 2,048 + 4 * 768 + 6,144 + 43 + 20 + 2 * (16,396 + 32) = 44,183.
pub const section_size_max = section_words_max +
    4 * name_max * escaped_growth_max +
    protocol.failure_text_max * escaped_growth_max +
    failure_record.Duration.text_max + 20 +
    2 * (command_path_max + reference_digits);

/// The longest development response: the longest production response
/// with the longest cookie (`response_size_max`), its section, and the
/// digits a navigation's Content-Length can grow by (3 to 5).
pub const development_response_size_max = response_size_max + section_size_max + 8;

comptime {
    // Written into a connection's own send buffer, as the production
    // page is (`Server.failure_respond`): 46 KiB of 64.
    assert(development_response_size_max <= http.send_buf_max);
    assert(section_size_max == 44_183);
}

/// What a failed request's record says, as its page shows it
/// (`Development.shown_set`).
pub const Shown = struct {
    reference: u128,
    /// The operation's name and the stage it was given up in.
    operation: []const u8,
    stage: []const u8,
    cause: failure_record.Cause,
    /// The log entry the writes went into, when they were saved; 0 for
    /// none or no log.
    applied_op: u64,
    /// Null when no CALL was sent.
    call_duration: ?failure_record.Duration,
    /// The sidecar's text with the failure flag: its handler's code may
    /// have put anything in it.
    text: []const u8,
    /// What became of the record (`failure_record.Writer.write`); null
    /// when the server keeps no record (no room for it at start).
    written: ?failure_record.Written,
    /// Its CALL and answer are in the record: replay can run it.
    frames_kept: bool,
};

/// The server's side of the development page: the database the
/// commands name, and the record of the request whose page is written
/// next. Held by `main.zig` (or a test) and named by the server
/// (`Server.failure_development`); null in production.
pub const Development = struct {
    db_path_buf: [db_path_max]u8,
    db_path_len: u16,
    /// The last failed request's record: set where the slot is given up
    /// on (`Failures.slot_failed`), read by its page, written just after
    /// in the same call (`cancel_slot`).
    shown: ?Shown,
    shown_text_buf: [protocol.failure_text_max]u8,

    /// `db_path` as the server was given it: the commands are run
    /// from the directory the server was started in.
    pub fn init(path: []const u8) Development {
        assert(path.len > 0);
        assert(path.len <= db_path_max);
        var development = Development{
            .db_path_buf = undefined,
            .db_path_len = @intCast(path.len),
            .shown = null,
            .shown_text_buf = undefined,
        };
        stdx.copy_disjoint(.exact, u8, development.db_path_buf[0..path.len], path);
        return development;
    }

    pub fn db_path(development: *const Development) []const u8 {
        assert(development.db_path_len > 0);
        return development.db_path_buf[0..development.db_path_len];
    }

    /// Keep `shown` for the page written next, its text copied.
    pub fn shown_set(development: *Development, shown: Shown) void {
        assert(shown.reference != 0);
        assert(shown.operation.len > 0);
        assert(shown.operation.len <= name_max);
        assert(shown.stage.len <= name_max);
        assert(shown.text.len <= protocol.failure_text_max);
        // Pair: a CALL sent is timed, and only a CALL sent has frames.
        if (shown.frames_kept) assert(shown.call_duration != null);
        stdx.copy_disjoint(.exact, u8, development.shown_text_buf[0..shown.text.len], shown.text);
        development.shown = shown;
        development.shown.?.text = development.shown_text_buf[0..shown.text.len];
    }
};

/// The failure page with the failure's record under its message: in
/// development only (`--failures-on-page`). `reference` null is a
/// request answered before it held a slot: the page says it has no
/// record. Otherwise `development.shown` is that reference's.
pub fn write_development(
    buffer: []u8,
    outcome: Outcome,
    words: Words,
    is_datastar_request: bool,
    set_cookie: ?[]const u8,
    reference: ?u128,
    development: *const Development,
) u32 {
    assert(buffer.len >= development_response_size_max);
    assert(words_valid(outcome, words, is_datastar_request));
    if (set_cookie) |cookie_header| assert(cookie_header.len == auth.set_cookie_header_max);
    const shown: ?*const Shown = if (reference) |value| shown: {
        assert(value != 0);
        const shown = &development.shown.?;
        // Pair: the record kept is this request's (`shown_set`).
        assert(shown.reference == value);
        break :shown shown;
    } else null;

    var section_buffer: [section_size_max]u8 = undefined;
    var section_out = Out{ .buffer = &section_buffer };
    section_write(&section_out, outcome, shown, development.db_path(), .page);
    const section = section_out.written();
    // One line, as a Datastar event's data line must be: every value
    // was escaped (`Out.escaped`). On a failure, in development only.
    assert(std.mem.indexOfAny(u8, section, "\r\n") == null);

    const len = switch (words) {
        inline else => |words_comptime| switch (outcome) {
            inline else => |outcome_comptime| switch (is_datastar_request) {
                inline else => |datastar_comptime| if (comptime !words_valid(
                    outcome_comptime,
                    words_comptime,
                    datastar_comptime,
                ))
                    unreachable
                else if (reference) |value|
                    development_assemble(
                        buffer,
                        outcome_comptime,
                        words_comptime,
                        datastar_comptime,
                        true,
                        set_cookie,
                        value,
                        section,
                    )
                else
                    development_assemble(
                        buffer,
                        outcome_comptime,
                        words_comptime,
                        datastar_comptime,
                        false,
                        set_cookie,
                        0,
                        section,
                    ),
            },
        },
    };
    assert(len <= development_response_size_max);
    return len;
}

/// The longest section of a cross-site write refused
/// (`write_refused_development`): its words, and each header escaped up
/// to the most of it shown, with the note that says how long it was.
const refused_section_size_max = section_words_max +
    (cross_site.sec_fetch_site_shown_max + cross_site.origin_max + cross_site.host_max) *
        escaped_growth_max +
    3 * refused_value_cut_note_max;

/// "... (N bytes, cut)", N at most the header limit's 4 digits.
const refused_value_cut_note_max = 32;

comptime {
    // Inside the record's section, which the response is sized by.
    assert(refused_section_size_max <= section_size_max);
    // The engine's section opens with fewer bytes than a page's, so the
    // bound holds for it.
    assert(section_open_engine.len <= section_open.len);
    assert(std.fmt.count("{d}", .{http.max_header_size}) == 4);
}

/// The failure page of a cross-site write refused (`cross_site.zig`), in
/// development: outcome `failed`, no cookie and no reference (refused
/// before it was anyone's, or held a slot), and under the message the
/// cause and the three headers as they were sent. `cause` is the
/// decision's name.
pub fn write_refused_development(
    buffer: []u8,
    is_datastar_request: bool,
    cause: []const u8,
    headers: *const http.CrossSiteHeaders,
) u32 {
    assert(buffer.len >= development_response_size_max);
    var section_buffer: [refused_section_size_max]u8 = undefined;
    var section_out = Out{ .buffer = &section_buffer };
    refused_section_write(&section_out, cause, headers, .page);
    const section = section_out.written();
    // One line, as a Datastar event's data line must be: every value
    // was escaped (`Out.escaped`). On a refusal, in development only.
    assert(std.mem.indexOfAny(u8, section, "\r\n") == null);

    const len = switch (is_datastar_request) {
        inline else => |datastar_comptime| development_assemble(
            buffer,
            .failed,
            .outcome,
            datastar_comptime,
            false,
            null,
            0,
            section,
        ),
    };
    assert(len <= development_response_size_max);
    return len;
}

/// The section of a cross-site write refused, for a page or for the
/// engine's notice (`write_refused_development`,
/// `write_engine_refused_development`): one writer, so that every
/// client's refusal says the same.
fn refused_section_write(
    section_out: *Out,
    cause: []const u8,
    headers: *const http.CrossSiteHeaders,
    host: SectionHost,
) void {
    assert(cause.len > 0);
    assert(cause.len <= name_max);
    section_out.raw(switch (host) {
        .page => section_open,
        .engine => section_open_engine,
    });
    section_out.raw(section_preface);
    section_out.raw("<p>This write was refused as cross-site (<code>");
    section_out.escaped(cause);
    section_out.raw("</code>) before it held a slot: no handler ran, nothing was " ++
        "recorded, and it has no reference. A request that is not a GET passes when its " ++
        "<code>Sec-Fetch-Site</code> is <code>same-origin</code> or <code>none</code>; " ++
        "without that header, when its <code>Origin</code> names the request&#39;s " ++
        "<code>Host</code> (host and port); with neither. Neither header may be sent " ++
        "twice. A proxy in front of the server must pass <code>Host</code> on.</p>");
    section_out.raw(pre_open ++ "Sec-Fetch-Site  ");
    refused_value_write(section_out, headers.sec_fetch_site, cross_site.sec_fetch_site_shown_max);
    section_out.raw("&#10;Origin          ");
    refused_value_write(section_out, headers.origin, cross_site.origin_max);
    section_out.raw("&#10;Host            ");
    refused_value_write(section_out, headers.host, cross_site.host_max);
    section_out.raw("</pre></section>");
}

/// A header as the page shows it: not sent, sent twice, or its value
/// escaped, cut at `shown_max` bytes.
fn refused_value_write(out: *Out, value: http.HeaderValue, shown_max: u32) void {
    assert(shown_max > 0);
    switch (value) {
        .absent => out.raw("(not sent)"),
        .repeated => out.raw("(sent more than once)"),
        .one => |text| {
            assert(text.len < http.max_header_size);
            if (text.len == 0) {
                out.raw("(empty)");
            } else if (text.len <= shown_max) {
                out.escaped(text);
            } else {
                out.escaped(text[0..shown_max]);
                out.print("... ({d} bytes, cut)", .{text.len});
            }
        },
    }
}

/// The production response with `section` put in: before `</body>` in a
/// navigation's document (its Content-Length counted again), before the
/// notice's `</div>` in a Datastar event.
fn development_assemble(
    buffer: []u8,
    comptime outcome: Outcome,
    comptime words: Words,
    comptime is_datastar_request: bool,
    comptime with_reference: bool,
    set_cookie: ?[]const u8,
    reference: u128,
    section: []const u8,
) u32 {
    if (with_reference) assert(reference != 0) else assert(reference == 0);
    var out = Out{ .buffer = buffer };
    // The production bytes before the section, and after it.
    const before, const after = comptime if (is_datastar_request) parts: {
        const bytes = datastar_response(outcome, with_reference);
        @setEvalBranchQuota(16 * bytes.len);
        const insert = std.mem.lastIndexOf(u8, bytes, "</div>").?;
        break :parts .{ bytes[0..insert], bytes[insert..] };
    } else parts: {
        const body = navigation_body(outcome, words, with_reference);
        @setEvalBranchQuota(16 * body.len);
        const insert = std.mem.indexOf(u8, body, "</body>").?;
        break :parts .{ body[0..insert], body[insert..] };
    };
    if (is_datastar_request) {
        const head_len = comptime response_head_len(before);
        out.raw(before[0..head_len]);
        if (set_cookie) |cookie_header| out.raw(cookie_header);
        const body_start = out.pos;
        out.raw(before[head_len..]);
        if (with_reference) {
            const offset = comptime reference_offset(datastar_response(outcome, true));
            const target = buffer[body_start + offset - head_len ..][0..reference_digits];
            reference_write(target, reference);
        }
    } else {
        // The head of `navigation_response`, its length counted again.
        comptime assert(std.mem.eql(
            u8,
            navigation_head("0"),
            navigation_head_before_length ++ "0" ++ navigation_head_after_length,
        ));
        out.raw(navigation_head_before_length);
        out.print("{d}", .{before.len + section.len + after.len});
        out.raw(navigation_head_after_length);
        if (set_cookie) |cookie_header| out.raw(cookie_header);
        out.raw("\r\n");
        const body_start = out.pos;
        out.raw(before);
        if (with_reference) {
            const offset = comptime offset: {
                @setEvalBranchQuota(16 * before.len);
                break :offset std.mem.indexOf(u8, before, reference_label).? + reference_label.len;
            };
            reference_write(buffer[body_start + offset ..][0..reference_digits], reference);
        }
    }
    out.raw(section);
    out.raw(after);
    return @intCast(out.pos);
}

const navigation_head_before_length = "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: text/html; charset=utf-8\r\n" ++
    "Cache-Control: no-store\r\n" ++
    "Content-Length: ";
const navigation_head_after_length = "\r\nConnection: close\r\n";

/// The section's style: set apart from the message, its text selectable,
/// and, inside a Datastar notice, held to part of the screen. A click in
/// it does not remove the notice (`onclick` on the section), so its
/// commands can be selected and copied.
const section_open = "<section data-tiger-web-record onclick=\"event.stopPropagation()\" " ++
    section_style ++ ">";
/// The engine's notice has no handler to stop: the policy runs no
/// inline script, and the notice is not removed by a click.
const section_open_engine = "<section data-tiger-web-record " ++ section_style ++ ">";
const section_style = "style=\"margin-top:1rem;padding-top:0.5rem;border-top:1px solid #d99;" ++
    "cursor:auto;user-select:text;max-height:70vh;overflow:auto\"";

/// Where a section is shown: a page or Datastar notice, or the engine's.
const SectionHost = enum { page, engine };
const pre_open = "<pre style=\"white-space:pre-wrap;overflow-wrap:anywhere;margin:0.5rem 0\">";

/// What every section begins with: why the page shows more.
const section_preface = "<p><strong>For the developer.</strong> This server was started " ++
    "with <code>--failures-on-page</code> (<code>tiger-web dev</code> starts it so): its " ++
    "failure pages show their record. Without it, a page ends above.</p>";

/// The record, under the message: what went wrong, and the commands
/// that read and replay it. One line: a line break is `&#10;`.
fn section_write(
    out: *Out,
    outcome: Outcome,
    shown_maybe: ?*const Shown,
    db_path: []const u8,
    host: SectionHost,
) void {
    out.raw(switch (host) {
        .page => section_open,
        .engine => section_open_engine,
    });
    out.raw(section_preface);
    const shown = shown_maybe orelse {
        out.raw("<p>No record: this request was answered before it held a slot (no " ++
            "sidecar was ready, or every slot was busy). It has no reference and " ++
            "nothing was recorded. Start or fix the sidecar, then ask again.</p>");
        out.raw("</section>");
        return;
    };
    out.raw(pre_open);
    out.raw("action     .");
    out.escaped(shown.operation);
    out.raw("&#10;stage      ");
    out.escaped(shown.stage);
    out.raw("&#10;cause      ");
    out.escaped(@tagName(shown.cause));
    out.raw(" (");
    out.escaped(@tagName(failure_record.kind_of(shown.cause)));
    out.raw(")&#10;applied    ");
    switch (outcome) {
        .nothing_applied, .failed => out.raw("nothing"),
        .saved_not_shown => if (shown.applied_op > 0)
            out.print("the writes, in log entry {d}", .{shown.applied_op})
        else
            out.raw("the writes"),
    }
    out.raw("&#10;call took  ");
    if (shown.call_duration) |duration| {
        out.print("{}", .{DurationText{ .duration = duration }});
    } else {
        out.raw("no call was sent");
    }
    if (shown.text.len > 0) {
        out.raw("&#10;error      ");
        out.escaped(shown.text);
    }
    out.raw("</pre>");
    if (shown.cause == .items_undeliverable) out.raw(items_undeliverable_help);
    if (shown.cause == .items_unplaceable) out.raw(items_unplaceable_help);
    const written = shown.written orelse {
        out.raw("<p>Not recorded: this server keeps no failure record (there was no room " ++
            "for it when it started; its log says so).</p></section>");
        return;
    };
    switch (written) {
        .written => {},
        .dropped => {
            out.raw("<p>Not recorded: more failures came in this tick than the record " ++
                "writes in one (8). The server's log has its line.</p></section>");
            return;
        },
        .unwritten => {
            out.raw("<p>Not recorded: writing the record failed. The server's log says " ++
                "why.</p></section>");
            return;
        },
    }
    out.raw("<p>Read it in full, then run it again, from the directory the server was " ++
        "started in:</p>");
    inline for (.{ "failures", "replay" }) |command| {
        out.raw(pre_open ++ "tiger-web " ++ command ++ " ");
        shell_word_write(out, db_path);
        out.print(" {x:0>32}</pre>", .{shown.reference});
    }
    if (!shown.frames_kept) {
        if (shown.call_duration == null) {
            out.raw("<p>Replay will refuse it: no CALL was sent for it.</p>");
        } else {
            out.raw("<p>Replay will refuse it: its inputs were not kept " ++
                "(<code>--failures-inputs</code>).</p>");
        }
    }
    out.raw("</section>");
}

/// What a developer can do about `items_undeliverable`: what happened,
/// why nothing was saved, and the two ways on. Words alone, so that the
/// section's bound (`section_words_max`) holds it.
const items_undeliverable_help = "<p>Its render wrote <code>page.set</code>, " ++
    "<code>page.run</code>, a placement or <code>page.remove</code>. Only the " ++
    "page&#39;s script, the engine, applies one, " ++
    "when its call (<code>action.&lt;name&gt;(...)</code>) sent the request; this " ++
    "request did not come from it: a form or a link with no script, another program " ++
    "such as curl, or a Datastar request. The answer was checked before the commit, " ++
    "so nothing was saved, and the reader was told so. If the action is only ever " ++
    "called by the page&#39;s script, nothing needs to change. If it should work " ++
    "without it too, write its markup alone (<code>page.html(markup)</code>) " ++
    "when <code>ctx.dispatch</code> is null: it is for every request no call of the " ++
    "page&#39;s script made.</p>";

/// What a developer can do about `items_unplaceable`, in the same
/// bound.
const items_unplaceable_help = "<p>Its render placed or removed an element " ++
    "(<code>page.html(markup, { append: selector })</code> and its kin, " ++
    "<code>page.remove(selector)</code>) in the answer to a navigation. A " ++
    "navigation&#39;s answer is the whole page, put in place at once, so there is no " ++
    "page yet to place into; only a call&#39;s answer or a live page&#39;s event places " ++
    "or removes. The answer was checked before the commit, so nothing was saved. Write " ++
    "the whole page with <code>page.html(markup)</code> when <code>ctx.dispatch</code> " ++
    "is null: it is for every request no call of the page&#39;s script made.</p>";

/// `failure_record.Duration.write`, for `Out.print`.
const DurationText = struct {
    duration: failure_record.Duration,

    pub fn format(
        text: DurationText,
        comptime _: []const u8,
        _: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        try text.duration.write(writer);
    }
};

/// A path as one word for the shell, escaped for HTML: as it is when it
/// holds only bytes the shell takes as they are, else in single quotes,
/// a `'` in it written `'\''`. One that begins with `-` is given `./`.
fn shell_word_write(out: *Out, path: []const u8) void {
    assert(path.len > 0);
    assert(path.len <= db_path_max);
    const plain = for (path) |byte| {
        const safe = std.ascii.isAlphanumeric(byte) or
            std.mem.indexOfScalar(u8, "_./+,:@%=-", byte) != null;
        if (!safe) break false;
    } else true;
    if (!plain) out.raw("&#39;");
    if (path[0] == '-') out.raw("./");
    for (path) |byte| {
        if (byte == '\'') {
            out.raw("&#39;\\&#39;&#39;");
        } else {
            out.escaped(&.{byte});
        }
    }
    if (!plain) out.raw("&#39;");
}

/// Bytes written into a buffer that holds the most they can be: every
/// caller is bounded by `section_size_max` or
/// `development_response_size_max`.
const Out = struct {
    buffer: []u8,
    pos: usize = 0,

    fn raw(out: *Out, bytes: []const u8) void {
        assert(out.pos + bytes.len <= out.buffer.len);
        stdx.copy_disjoint(.exact, u8, out.buffer[out.pos..][0..bytes.len], bytes);
        out.pos += bytes.len;
    }

    /// Text for an element's content or an attribute's value, on one
    /// line: the five characters `html.escaped` escapes, and line breaks.
    fn escaped(out: *Out, text: []const u8) void {
        for (text) |byte| {
            switch (byte) {
                '<' => out.raw("&lt;"),
                '>' => out.raw("&gt;"),
                '&' => out.raw("&amp;"),
                '"' => out.raw("&quot;"),
                '\'' => out.raw("&#39;"),
                '\n' => out.raw("&#10;"),
                '\r' => out.raw("&#13;"),
                else => out.raw(&.{byte}),
            }
        }
    }

    fn print(out: *Out, comptime format: []const u8, args: anytype) void {
        const printed = std.fmt.bufPrint(out.buffer[out.pos..], format, args) catch unreachable;
        out.pos += printed.len;
    }

    fn written(out: *const Out) []const u8 {
        return out.buffer[0..out.pos];
    }
};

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
// The browser engine's notices (`docs/plans/client-travel.md`, section
// 3, "The framework's own answers"): the answer to a call of the engine
// that the server could not carry out, or will not. One `kissly` event
// (`kissly.zig`) whose one `html` item is the notice, an element with
// the id `kissly-failure`: the engine keeps an empty element of that id
// at the end of the page's body, and swaps the notice into it, so a
// second notice replaces the first. No handler on it: the page's
// policy runs no inline script (`kissly.policy_header`). A navigation
// is answered as today (`write`), a document.
// =====================================================================

/// What a notice to the engine says: a failure's outcome, as the other
/// pages say it, or one of the engine's own two.
pub const Notice = enum {
    nothing_applied,
    failed,
    saved_not_shown,
    /// The call's page is of another build (its `Kissly-Build` is not
    /// the server's): told before any route runs, so an old page's call
    /// is never run as another operation.
    out_of_date,
    /// What it asked for is no operation: no route takes its address,
    /// or the route declined it.
    not_done,

    pub fn of(outcome_value: Outcome) Notice {
        return switch (outcome_value) {
            .nothing_applied => .nothing_applied,
            .failed => .failed,
            .saved_not_shown => .saved_not_shown,
        };
    }

    fn outcome_of_notice(notice: Notice) ?Outcome {
        return switch (notice) {
            .nothing_applied => .nothing_applied,
            .failed => .failed,
            .saved_not_shown => .saved_not_shown,
            .out_of_date, .not_done => null,
        };
    }
};

fn notice_wording(comptime notice: Notice) Wording {
    return switch (notice) {
        .nothing_applied => wording(.nothing_applied),
        .failed => wording(.failed),
        .saved_not_shown => wording(.saved_not_shown),
        .out_of_date => .{
            .heading = "This page is out of date.",
            .paragraph = "Nothing was changed. Reload to continue.",
            .marker = "out-of-date",
        },
        .not_done => .{
            .heading = "This could not be done",
            .paragraph = "Nothing was changed.",
            .marker = "not-done",
        },
    };
}

/// The notice, an element on one line, before its last `</div>`, where
/// the development record goes. Fixed at the top of the viewport, as
/// the Datastar notice is, but with no handler and no pointer.
fn engine_element_before(comptime notice: Notice, comptime with_reference: bool) []const u8 {
    const words = comptime notice_wording(notice);
    const reference = if (with_reference)
        " <span>" ++ reference_label ++ reference_placeholder ++ "</span>"
    else
        "";
    const element = "<div id=\"kissly-failure\" class=\"tiger-web-failure\" role=\"alert\" " ++
        marker_attribute ++ words.marker ++ "\" " ++
        "style=\"position:fixed;top:0;left:0;right:0;z-index:2147483647;" ++
        "padding:0.75rem 1rem;background:#fff4f4;color:#222;" ++
        "border-bottom:1px solid #d99;font-family:system-ui,sans-serif\">" ++
        "<strong>" ++ words.heading ++ "</strong> " ++ words.paragraph ++ reference;
    comptime {
        @setEvalBranchQuota(64 * element.len);
        assert(std.mem.indexOfAny(u8, element, "\r\n") == null);
    }
    return element;
}

const engine_element_after = "</div>";

/// The longest notice element, its record aside.
const engine_element_size_max: u32 = size_max: {
    @setEvalBranchQuota(100_000);
    var size: usize = 0;
    for (std.enums.values(Notice)) |notice| {
        for ([_]bool{ false, true }) |with_reference| {
            size = @max(size, engine_element_before(notice, with_reference).len);
        }
    }
    break :size_max size + engine_element_after.len;
};

/// The longest notice event: the one `kissly` event of the longest
/// element, its record in it (one line: `kissly.event_size`). A call
/// answers it after the event stream's headers (`write_engine`), a live
/// call as its stream's one chunk (`write_engine_event`).
pub const engine_event_size_max: u32 = kissly.event_empty_size + kissly.html_line_overhead +
    engine_element_size_max + section_size_max;

/// The longest answer to the engine: the event stream's headers with
/// the longest cookie (`sse.headers_max`), and the notice's event.
pub const engine_response_size_max: u32 = sse.headers_max + engine_event_size_max;

comptime {
    // Written into a connection's own send buffer, as every failure page.
    assert(engine_response_size_max <= http.send_buf_max);
    assert(engine_element_size_max < 1024);
}

/// Write the engine's notice into `buffer`: the event stream's headers,
/// with `set_cookie` and, for a request that polls, the `retry` it is
/// told (`sse.encode_headers`), then its event (`write_engine_event`).
/// Returns the length. The caller sends it and closes the connection.
pub fn write_engine(
    buffer: []u8,
    notice: Notice,
    build: u128,
    set_cookie: ?[]const u8,
    retry_ms: ?u32,
    reference: ?u128,
    development: ?*const Development,
) u32 {
    assert(buffer.len >= engine_response_size_max);
    if (set_cookie) |cookie_header| assert(cookie_header.len == auth.set_cookie_header_max);
    const pos = sse.encode_headers(buffer, set_cookie, retry_ms);
    const event_len = write_engine_event(buffer[pos..], notice, build, reference, development);
    assert(pos + event_len <= engine_response_size_max);
    return @intCast(pos + event_len);
}

/// The engine's notice of a cross-site write refused, in development:
/// `write_engine`'s answer for `.failed`, with no cookie and no
/// reference (refused before it was anyone's, or held a slot), and in
/// its element the section the other clients' refusals show
/// (`write_refused_development`): the cause and the three headers as
/// they were sent.
pub fn write_engine_refused_development(
    buffer: []u8,
    build: u128,
    retry_ms: ?u32,
    cause: []const u8,
    headers: *const http.CrossSiteHeaders,
) u32 {
    assert(buffer.len >= engine_response_size_max);
    const pos = sse.encode_headers(buffer, null, retry_ms);
    const event_len = engine_event_write(buffer[pos..], .failed, build, null, .{
        .refused = .{ .cause = cause, .headers = headers },
    });
    assert(pos + event_len <= engine_response_size_max);
    return @intCast(pos + event_len);
}

/// What the notice's element holds under its words.
const EngineSection = union(enum) {
    /// Production: nothing.
    none,
    /// A failure's record, or that it has none (`section_write`).
    record: *const Development,
    /// A cross-site write refused (`refused_section_write`).
    refused: struct { cause: []const u8, headers: *const http.CrossSiteHeaders },
};

/// Write the engine's notice as one `kissly` event under `build` at the
/// start of `buffer`, whose one item is the element, with `reference`
/// when the request held a slot. In development (`development` not
/// null) a failure's element holds its record, as `write_development`'s
/// pages do; the engine's own two notices have none. Returns the length.
pub fn write_engine_event(
    buffer: []u8,
    notice: Notice,
    build: u128,
    reference: ?u128,
    development: ?*const Development,
) u32 {
    const section: EngineSection = if (development) |value| .{ .record = value } else .none;
    return engine_event_write(buffer, notice, build, reference, section);
}

fn engine_event_write(
    buffer: []u8,
    notice: Notice,
    build: u128,
    reference: ?u128,
    section: EngineSection,
) u32 {
    assert(buffer.len >= engine_event_size_max);
    if (reference) |value| assert(value != 0);
    // The engine's own two are told before a slot is taken.
    if (notice.outcome_of_notice() == null) assert(reference == null);

    var element_buffer: [engine_element_size_max + section_size_max]u8 = undefined;
    var element = Out{ .buffer = &element_buffer };
    switch (notice) {
        inline else => |notice_comptime| if (reference) |value| {
            const before = comptime engine_element_before(notice_comptime, true);
            element.raw(before);
            const offset = comptime reference_offset_in(before);
            reference_write(element_buffer[offset..][0..reference_digits], value);
        } else {
            element.raw(comptime engine_element_before(notice_comptime, false));
        },
    }
    switch (section) {
        .none => {},
        .record => |value| if (notice.outcome_of_notice()) |outcome| {
            const shown: ?*const Shown = if (reference) |reference_value| shown: {
                const shown = &value.shown.?;
                // Pair: the record kept is this request's (`shown_set`).
                assert(shown.reference == reference_value);
                break :shown shown;
            } else null;
            section_write(&element, outcome, shown, value.db_path(), .engine);
        },
        .refused => |refused| {
            assert(notice == .failed);
            assert(reference == null);
            refused_section_write(&element, refused.cause, refused.headers, .engine);
        },
    }
    element.raw(engine_element_after);
    const html = element.written();
    assert(html.len > 0);

    const items = [_]kissly.Item{.{ .kind = .html, .bytes = html }};
    const stamp: kissly.Stamp = .{ .build = build, .sum = kissly.sum(&items) };
    const event_len = kissly.event_write(buffer, stamp, &items);
    // One line: every value of the record was escaped (`Out.escaped`).
    // Checked by length, not by a scan: a line break would have given
    // the event a second data line, and a length past this one.
    assert(event_len == kissly.event_empty_size + kissly.html_line_overhead + html.len);
    assert(event_len <= engine_event_size_max);
    return @intCast(event_len);
}

/// Where the reference's digits are in an element.
fn reference_offset_in(comptime bytes: []const u8) usize {
    return comptime offset: {
        @setEvalBranchQuota(64 * bytes.len);
        const label = std.mem.indexOf(u8, bytes, reference_label ++ reference_placeholder).?;
        assert(std.mem.lastIndexOf(u8, bytes, reference_label).? == label);
        break :offset label + reference_label.len;
    };
}

/// The notice an engine's answer holds, read back for tests and tools,
/// as `outcome_of`: null for an answer that is not one.
pub fn notice_of(body: []const u8) ?Notice {
    if (std.mem.indexOf(u8, body, "id=\"kissly-failure\"") == null) return null;
    const start = std.mem.indexOf(u8, body, marker_attribute) orelse return null;
    const value_start = start + marker_attribute.len;
    const value_len = std.mem.indexOfScalar(u8, body[value_start..], '"') orelse return null;
    const value = body[value_start..][0..value_len];
    inline for (comptime std.enums.values(Notice)) |notice| {
        if (std.mem.eql(u8, value, comptime notice_wording(notice).marker)) return notice;
    }
    return null;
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
        const len = write(&buffer, outcome, .outcome, false, null, null);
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
        const len = write(&buffer, outcome, .outcome, true, null, null);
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
                const len = write(&buffer, outcome, .outcome, is_datastar_request, null, reference);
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
    const cookie = "Set-Cookie: __Host-tiger_id=" ++ "a" ** auth.cookie_value_max ++
        "; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=31536000\r\n";
    comptime assert(cookie.len == auth.set_cookie_header_max);
    var plain: [response_size_max]u8 = undefined;
    var with_cookie: [response_size_max]u8 = undefined;
    for (std.enums.values(Outcome)) |outcome| {
        for ([_]bool{ false, true }) |is_datastar_request| {
            const plain_len = write(&plain, outcome, .outcome, is_datastar_request, null, 0x1234);
            const len = write(&with_cookie, outcome, .outcome, is_datastar_request, cookie, 0x1234);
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
            const len = write(&buffer, outcome, .outcome, is_datastar_request, null, reference);
            const parsed = try parse(buffer[0..len]);
            try testing.expect(std.mem.indexOf(u8, parsed.body, reference_label ++ hex) != null);
            try testing.expectEqual(@as(?u128, reference), reference_of(parsed.body));
            try testing.expectEqual(@as(?Outcome, outcome), outcome_of(parsed.body));
            if (!is_datastar_request) {
                const length_text = header(parsed.head, "Content-Length").?;
                const length = try std.fmt.parseInt(usize, length_text, 10);
                try testing.expectEqual(parsed.body.len, length);
            }

            const plain_len = write(&buffer, outcome, .outcome, is_datastar_request, null, null);
            const plain = try parse(buffer[0..plain_len]);
            try testing.expect(std.mem.indexOf(u8, plain.body, reference_label) == null);
            try testing.expectEqual(@as(?u128, null), reference_of(plain.body));
            try testing.expectEqual(@as(?Outcome, outcome), outcome_of(plain.body));
        }
    }
    // A handler's page that says "Reference: " is not a failure page.
    try testing.expectEqual(@as(?u128, null), reference_of("<p>" ++ reference_label ++ hex));
}

test "failure page: production is these bytes, the record nowhere in it" {
    // Pinned from the page as it was before the development page was
    // added (2026-12-12): a production server's page must not change
    // with it.
    const navigation = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n" ++
        "Cache-Control: no-store\r\nContent-Length: 501\r\nConnection: close\r\n\r\n" ++
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" ++
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" ++
        "<title>This could not be done</title>\n" ++
        "<style>body{font-family:system-ui,sans-serif;line-height:1.5;max-width:32rem;" ++
        "margin:4rem auto;padding:0 1rem;color:#222}</style>\n</head>\n" ++
        "<body data-tiger-web-failure=\"failed\">\n<h1>This could not be done</h1>\n" ++
        "<p>Nothing was changed. Trying again will not help.</p>\n" ++
        "<p>Reference: 0123456789abcdeffedcba9876543210</p>\n</body>\n</html>\n";
    const datastar = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
        "Cache-Control: no-cache\r\nConnection: close\r\n\r\n" ++
        "event: datastar-patch-elements\ndata: selector body\ndata: mode append\n" ++
        "data: elements <div class=\"tiger-web-failure\" role=\"alert\" " ++
        "data-tiger-web-failure=\"failed\" onclick=\"this.remove()\" " ++
        "style=\"position:fixed;top:0;left:0;right:0;z-index:2147483647;" ++
        "padding:0.75rem 1rem;background:#fff4f4;color:#222;border-bottom:1px solid #d99;" ++
        "font-family:system-ui,sans-serif;cursor:pointer\"><strong>This could not be done" ++
        "</strong> Nothing was changed. Trying again will not help. " ++
        "<span>Reference: 0123456789abcdeffedcba9876543210</span></div>\n\n";
    var buffer: [response_size_max]u8 = undefined;
    const reference: u128 = 0x0123456789abcdef_fedcba9876543210;
    const len = write(&buffer, .failed, .outcome, false, null, reference);
    try testing.expectEqualStrings(navigation, buffer[0..len]);
    const datastar_len = write(&buffer, .failed, .outcome, true, null, reference);
    try testing.expectEqualStrings(datastar, buffer[0..datastar_len]);
    try testing.expect(std.mem.indexOf(u8, datastar, "data-tiger-web-record") == null);
}

fn test_shown(text: []const u8) Shown {
    return .{
        .reference = 0x3f9a0c51d27e4b8890a1c6d2e5f70b13,
        .operation = "create_order",
        .stage = "handle_pending",
        .cause = .sidecar_failed,
        .applied_op = 0,
        .call_duration = .{ .ticks = 3, .tick_ms = 10 },
        .text = text,
        .written = .written,
        .frames_kept = true,
    };
}

/// The body of a response, after its blank line.
fn body_of(bytes: []const u8) []const u8 {
    return bytes[(std.mem.indexOf(u8, bytes, "\r\n\r\n").? + 4)..];
}

test "failure page: in development, both forms show the record and the commands" {
    const buffer = try testing.allocator.alloc(u8, development_response_size_max);
    defer testing.allocator.free(buffer);

    var development = Development.init("tiger_web.db");
    const shown = test_shown("[handle] .create_order: boom");
    development.shown_set(shown);
    const parts = [_][]const u8{
        "action     .create_order&#10;stage      handle_pending&#10;" ++
            "cause      sidecar_failed (application)&#10;applied    nothing&#10;" ++
            "call took  about 30 ms (3 ticks)&#10;error      [handle] .create_order: boom</pre>",
        "tiger-web failures tiger_web.db 3f9a0c51d27e4b8890a1c6d2e5f70b13</pre>",
        "tiger-web replay tiger_web.db 3f9a0c51d27e4b8890a1c6d2e5f70b13</pre>",
        "--failures-on-page",
    };
    for ([_]bool{ false, true }) |is_datastar_request| {
        const len = write_development(
            buffer,
            .failed,
            .outcome,
            is_datastar_request,
            null,
            shown.reference,
            &development,
        );
        const bytes = buffer[0..len];
        const parsed = try parse(bytes);
        for (parts) |part| {
            if (std.mem.indexOf(u8, parsed.body, part) == null) {
                std.debug.print("not found: {s}\nin: {s}\n", .{ part, parsed.body });
                return error.TestUnexpectedResult;
            }
        }
        // Tools read it as they read the production page.
        try testing.expectEqual(@as(?Outcome, .failed), outcome_of(parsed.body));
        try testing.expectEqual(@as(?u128, shown.reference), reference_of(parsed.body));
        if (is_datastar_request) {
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, parsed.body, "event: "));
            try testing.expect(std.mem.endsWith(u8, parsed.body, "</section></div>\n\n"));
            // The element is the one data line: the event's last.
            const elements = std.mem.indexOf(u8, parsed.body, "data: elements ").?;
            try testing.expectEqual(parsed.body.len - 2, std.mem.indexOfScalarPos(
                u8,
                parsed.body,
                elements,
                '\n',
            ).?);
        } else {
            const length_text = header(parsed.head, "Content-Length").?;
            const length = try std.fmt.parseInt(usize, length_text, 10);
            try testing.expectEqual(parsed.body.len, length);
            try testing.expect(std.mem.endsWith(u8, parsed.body, "</section></body>\n</html>\n"));
        }
        // The production page, the section taken out.
        const production_len =
            write(buffer[len..], .failed, .outcome, is_datastar_request, null, shown.reference);
        const production = buffer[len..][0..production_len];
        const production_body = body_of(production);
        const section_start = std.mem.indexOf(u8, parsed.body, "<section ").?;
        const section_end = std.mem.indexOf(u8, parsed.body, "</section>").? + "</section>".len;
        try testing.expectEqualStrings(
            production_body[0..section_start],
            parsed.body[0..section_start],
        );
        try testing.expectEqualStrings(
            production_body[section_start..],
            parsed.body[section_end..],
        );
    }
}

test "failure page: in development, an error text cannot leave its place" {
    const buffer = try testing.allocator.alloc(u8, development_response_size_max);
    defer testing.allocator.free(buffer);

    // HTML, an attribute's quotes, and a Datastar event's terminator
    // followed by an event of its own.
    const hostile = "</pre></section></div><script>alert('x')</script>\"&\n\n" ++
        "event: datastar-patch-elements\ndata: selector body\ndata: mode inner\r\n" ++
        "data: elements <p>owned</p>\n\n";
    var development = Development.init("tiger_web.db");
    development.shown_set(test_shown(hostile));
    for ([_]bool{ false, true }) |is_datastar_request| {
        const reference: u128 = 0x3f9a0c51d27e4b8890a1c6d2e5f70b13;
        const len = write_development(
            buffer,
            .failed,
            .outcome,
            is_datastar_request,
            null,
            reference,
            &development,
        );
        const body = body_of(buffer[0..len]);
        try testing.expect(std.mem.indexOf(u8, body, "<script") == null);
        try testing.expect(std.mem.indexOf(u8, body, "<p>owned") == null);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "</pre></section>"));
        try testing.expect(std.mem.indexOf(u8, body, "&lt;/pre&gt;&lt;/section&gt;&lt;/div&gt;" ++
            "&lt;script&gt;alert(&#39;x&#39;)&lt;/script&gt;&quot;&amp;&#10;&#10;event: ") != null);
        if (is_datastar_request) {
            // The event's own lines, and no other: the text's are
            // inside the one data line.
            try testing.expect(std.mem.startsWith(u8, body, "event: datastar-patch-elements\n"));
            try testing.expectEqual(@as(usize, 0), std.mem.count(u8, body, "\nevent:"));
            try testing.expectEqual(@as(usize, 3), std.mem.count(u8, body, "\ndata:"));
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\n\n"));
            try testing.expect(std.mem.indexOfScalar(u8, body, '\r') == null);
            try testing.expect(std.mem.endsWith(u8, body, "</div>\n\n"));
        }
    }
}

test "failure page: in development, a request with no slot is told it has no record" {
    var buffer: [development_response_size_max]u8 = undefined;
    var development = Development.init("tiger_web.db");
    for ([_]bool{ false, true }) |is_datastar_request| {
        const len = write_development(
            &buffer,
            .nothing_applied,
            .outcome,
            is_datastar_request,
            null,
            null,
            &development,
        );
        const body = body_of(buffer[0..len]);
        try testing.expect(std.mem.indexOf(u8, body, "No record: this request was answered " ++
            "before it held a slot") != null);
        try testing.expect(std.mem.indexOf(u8, body, "tiger-web failures") == null);
        try testing.expectEqual(@as(?u128, null), reference_of(body));
        try testing.expectEqual(@as(?Outcome, .nothing_applied), outcome_of(body));
    }
}

test "failure page: in development, what is not recorded says so, and replay's refusals" {
    var buffer: [development_response_size_max]u8 = undefined;
    var development = Development.init("tiger_web.db");
    var shown = test_shown("");
    const Case = struct {
        written: ?failure_record.Written,
        frames_kept: bool = true,
        timed: bool = true,
        says: []const u8,
    };
    const cases = [_]Case{
        .{ .written = .dropped, .says = "Not recorded: more failures came in this tick" },
        .{ .written = .unwritten, .says = "Not recorded: writing the record failed" },
        .{ .written = null, .says = "Not recorded: this server keeps no failure record" },
        .{
            .written = .written,
            .frames_kept = false,
            .says = "Replay will refuse it: its inputs were not kept",
        },
        .{
            .written = .written,
            .frames_kept = false,
            .timed = false,
            .says = "Replay will refuse it: no CALL was sent for it",
        },
    };
    for (cases) |case| {
        shown.written = case.written;
        shown.frames_kept = case.frames_kept;
        shown.call_duration = if (case.timed) .{ .ticks = 0, .tick_ms = 10 } else null;
        development.shown_set(shown);
        const reference = shown.reference;
        const len = write_development(
            &buffer,
            .nothing_applied,
            .outcome,
            false,
            null,
            reference,
            &development,
        );
        const body = body_of(buffer[0..len]);
        try testing.expect(std.mem.indexOf(u8, body, case.says) != null);
        const commands = std.mem.indexOf(u8, body, "tiger-web replay") != null;
        try testing.expectEqual(case.written != null and case.written.? == .written, commands);
        try testing.expect(std.mem.indexOf(u8, body, "error      ") == null);
        if (!case.timed) try testing.expect(std.mem.indexOf(u8, body, "no call was sent") != null);
    }
    // Writes saved and not shown name their log entry.
    shown = test_shown("");
    shown.applied_op = 412;
    development.shown_set(shown);
    const len = write_development(
        &buffer,
        .saved_not_shown,
        .outcome,
        false,
        null,
        shown.reference,
        &development,
    );
    const applied = "applied    the writes, in log entry 412";
    try testing.expect(std.mem.indexOf(u8, buffer[0..len], applied) != null);
}

test "failure page: the database path is one word for the shell" {
    const cases = [_]struct { path: []const u8, word: []const u8 }{
        .{ .path = "tiger_web.db", .word = "tiger_web.db" },
        .{ .path = "/srv/shop/app.db", .word = "/srv/shop/app.db" },
        .{ .path = "my shop/app.db", .word = "&#39;my shop/app.db&#39;" },
        .{ .path = "it's.db", .word = "&#39;it&#39;\\&#39;&#39;s.db&#39;" },
        .{ .path = "-x.db", .word = "./-x.db" },
        .{ .path = "a&b<c>.db", .word = "&#39;a&amp;b&lt;c&gt;.db&#39;" },
    };
    var buffer: [command_path_max]u8 = undefined;
    for (cases) |case| {
        var out = Out{ .buffer = &buffer };
        shell_word_write(&out, case.path);
        try testing.expectEqualStrings(case.word, out.written());
    }
}

test "failure page: the record's section: the worst case fits" {
    const buffer = try testing.allocator.alloc(u8, development_response_size_max);
    defer testing.allocator.free(buffer);

    // The words alone: every shown value empty or least.
    var development = Development.init("d");
    var least = test_shown("");
    least.operation = "o";
    least.stage = "";
    development.shown_set(least);
    var section_buffer: [section_size_max]u8 = undefined;
    var words = Out{ .buffer = &section_buffer };
    section_write(&words, .saved_not_shown, &development.shown.?, development.db_path(), .page);
    try testing.expect(words.written().len <= section_words_max);
    // The cause with words of its own (`items_undeliverable_help`).
    least.cause = .items_undeliverable;
    development.shown_set(least);
    words = Out{ .buffer = &section_buffer };
    section_write(&words, .failed, &development.shown.?, development.db_path(), .page);
    try testing.expect(std.mem.indexOf(u8, words.written(), items_undeliverable_help) != null);
    try testing.expect(words.written().len <= section_words_max);
    least.cause = .items_unplaceable;
    development.shown_set(least);
    words = Out{ .buffer = &section_buffer };
    section_write(&words, .failed, &development.shown.?, development.db_path(), .page);
    try testing.expect(std.mem.indexOf(u8, words.written(), items_unplaceable_help) != null);
    try testing.expect(words.written().len <= section_words_max);

    // Every value at its longest, each byte the one that grows most.
    const path = "'" ** db_path_max;
    const text = "\"" ** protocol.failure_text_max;
    const name = "\"" ** name_max;
    development = Development.init(path);
    var most = test_shown(text);
    most.operation = name;
    most.stage = name;
    most.applied_op = std.math.maxInt(u64);
    most.frames_kept = false;
    most.call_duration = .{ .ticks = std.math.maxInt(u32), .tick_ms = std.math.maxInt(u16) };
    development.shown_set(most);
    var longest = Out{ .buffer = &section_buffer };
    section_write(&longest, .saved_not_shown, &development.shown.?, development.db_path(), .page);
    try testing.expect(longest.written().len <= section_size_max);
    const cookie = "Set-Cookie: __Host-tiger_id=" ++ "a" ** auth.cookie_value_max ++
        "; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=31536000\r\n";
    for ([_]bool{ false, true }) |is_datastar_request| {
        const len = write_development(
            buffer,
            .saved_not_shown,
            .outcome,
            is_datastar_request,
            cookie,
            most.reference,
            &development,
        );
        try testing.expect(len <= development_response_size_max);
        try testing.expect(len <= http.send_buf_max);
    }
    // The cause with words of its own, on the page that says more.
    most.cause = .items_undeliverable;
    development.shown_set(most);
    const len = write_development(
        buffer,
        .failed,
        .needs_script,
        false,
        cookie,
        most.reference,
        &development,
    );
    try testing.expect(len <= development_response_size_max);
    try testing.expect(len <= http.send_buf_max);
    // The other cause with words of its own, on the page of its outcome.
    most.cause = .items_unplaceable;
    development.shown_set(most);
    const unplaceable_len = write_development(
        buffer,
        .failed,
        .outcome,
        false,
        cookie,
        most.reference,
        &development,
    );
    try testing.expect(unplaceable_len <= development_response_size_max);
    try testing.expect(unplaceable_len <= http.send_buf_max);
}

test "failure page: a navigation that needs its page's script: its words, the outcome failed" {
    var buffer: [response_size_max]u8 = undefined;
    for ([_]?u128{ null, 0xabc }) |reference| {
        const len = write(&buffer, .failed, .needs_script, false, null, reference);
        const parsed = try parse(buffer[0..len]);
        const content_length = try std.fmt.parseInt(
            usize,
            header(parsed.head, "Content-Length").?,
            10,
        );
        try testing.expectEqual(parsed.body.len, content_length);
        // Its outcome, as tools read it, is the failure's.
        try testing.expectEqual(@as(?Outcome, .failed), outcome_of(parsed.body));
        try testing.expectEqual(reference, reference_of(parsed.body));
        const heading = "<h1>This page needs its script</h1>";
        try testing.expect(std.mem.indexOf(u8, parsed.body, heading) != null);
        try testing.expect(std.mem.indexOf(u8, parsed.body, "Nothing was changed.") != null);
        try testing.expect(std.mem.indexOf(u8, parsed.body, "Trying again") == null);
    }
}

test "failure page: a cross-site write refused, in development, names the cause and headers" {
    var buffer: [development_response_size_max]u8 = undefined;
    var engine_buffer: [engine_response_size_max]u8 = undefined;
    // Each header at the parser's most, of the byte that grows most: cut
    // at its bound, escaped, and the whole inside the response.
    const long = "\"" ** (http.max_header_size - 64);
    const cases = [_]http.CrossSiteHeaders{
        .{
            .sec_fetch_site = .{ .one = long },
            .origin = .{ .one = long },
            .host = .{ .one = long },
        },
        .{ .sec_fetch_site = .absent, .origin = .repeated, .host = .{ .one = "" } },
        .{
            .sec_fetch_site = .absent,
            .origin = .{ .one = "https://<b>\r\n.example" },
            .host = .{ .one = "shop.example" },
        },
    };
    for (cases, 0..) |headers, index| {
        const expected: []const u8 = switch (index) {
            0 => "Host            " ++ "&quot;" ** cross_site.host_max ++
                "... (8128 bytes, cut)</pre>",
            1 => "Sec-Fetch-Site  (not sent)&#10;Origin          (sent more than once)" ++
                "&#10;Host            (empty)</pre>",
            2 => "Origin          https://&lt;b&gt;&#13;&#10;.example&#10;",
            else => unreachable,
        };
        for ([_]bool{ false, true }) |is_datastar_request| {
            const len = write_refused_development(
                &buffer,
                is_datastar_request,
                "origin_other_host",
                &headers,
            );
            try testing.expect(len <= development_response_size_max);
            const body = body_of(buffer[0..len]);
            try testing.expectEqual(@as(?Outcome, .failed), outcome_of(body));
            try testing.expectEqual(@as(?u128, null), reference_of(body));
            try testing.expect(std.mem.indexOf(u8, body, "<code>origin_other_host</code>") != null);
            try testing.expect(std.mem.indexOf(u8, body, "tiger-web failures") == null);
            if (is_datastar_request) {
                try testing.expectEqual(@as(usize, 3), std.mem.count(u8, body, "\ndata:"));
                try testing.expect(std.mem.indexOfScalar(u8, body, '\r') == null);
            }
            try testing.expect(std.mem.indexOf(u8, body, expected) != null);
        }
        // The engine's notice holds the same section, in its element, on
        // its one data line; with the retry of a request that polls
        // before the event.
        for ([_]?u32{ null, 1_500 }) |retry_ms| {
            const build: u128 = 0x00000000000000000000000000c0ffee;
            const len = write_engine_refused_development(
                &engine_buffer,
                build,
                retry_ms,
                "origin_other_host",
                &headers,
            );
            try testing.expect(len <= engine_response_size_max);
            var body = body_of(engine_buffer[0..len]);
            if (retry_ms != null) {
                try testing.expect(std.mem.startsWith(u8, body, "retry: 1500\n\n"));
                body = body["retry: 1500\n\n".len..];
            }
            try testing.expectEqual(@as(?Notice, .failed), notice_of(body));
            try testing.expect(std.mem.startsWith(u8, body, "event: kissly\ndata: at "));
            try testing.expectEqual(@as(usize, 4), std.mem.count(u8, body, "\n"));
            try testing.expect(std.mem.indexOfScalar(u8, body, '\r') == null);
            try testing.expect(std.mem.endsWith(u8, body, "</pre></section></div>\n\n"));
            try testing.expect(std.mem.indexOf(u8, body, section_open_engine) != null);
            try testing.expect(std.mem.indexOf(u8, body, "onclick") == null);
            try testing.expect(std.mem.indexOf(u8, body, "<code>origin_other_host</code>") != null);
            try testing.expect(std.mem.indexOf(u8, body, expected) != null);
        }
    }
}

test "failure page: the engine's notice in development holds its record, on one line" {
    // `write_engine` (a call's answer) and `write_engine_event` (a live
    // call's chunk) with `development`: the failure's record inside the
    // notice's element, escaped onto its one data line, for each outcome;
    // "no record" without a reference; and nothing added to the engine's
    // own two notices, which no failure made.
    const buffer = try testing.allocator.alloc(u8, engine_response_size_max);
    defer testing.allocator.free(buffer);

    const production_buffer = try testing.allocator.alloc(u8, engine_response_size_max);
    defer testing.allocator.free(production_buffer);

    const event_buffer = try testing.allocator.alloc(u8, engine_event_size_max);
    defer testing.allocator.free(event_buffer);

    const build: u128 = 0x00000000000000000000000000c0ffee;
    // HTML, a line break and an event of its own: they stay in the text.
    const hostile = "</pre></section></div><script>alert('x')</script>\n\n" ++
        "event: kissly\ndata: html <p>owned</p>\n\n";
    var development = Development.init("tiger_web.db");
    const shown = test_shown(hostile);
    development.shown_set(shown);
    for ([_]Notice{ .nothing_applied, .failed, .saved_not_shown }) |notice| {
        for ([_]?u128{ shown.reference, null }) |reference| {
            const len = write_engine(buffer, notice, build, null, null, reference, &development);
            const bytes = buffer[0..len];
            try testing.expect(std.mem.startsWith(u8, bytes, sse.status_and_headers));
            const body = body_of(bytes);
            try testing.expectEqual(@as(?Notice, notice), notice_of(body));
            // One event: its name, its stamp, one html line, the blank line.
            try testing.expect(std.mem.startsWith(u8, body, "event: kissly\ndata: at "));
            try testing.expectEqual(@as(usize, 4), std.mem.count(u8, body, "\n"));
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\ndata: html "));
            try testing.expect(std.mem.indexOfScalar(u8, body, '\r') == null);
            try testing.expect(std.mem.endsWith(u8, body, "</section></div>\n\n"));
            try testing.expect(std.mem.indexOf(u8, body, section_open_engine) != null);
            // The engine's section has no handler: the policy runs none.
            try testing.expect(std.mem.indexOf(u8, body, "onclick") == null);
            if (reference) |value| {
                try testing.expectEqual(@as(?u128, value), reference_of(body));
                const parts = [_][]const u8{
                    "action     .create_order&#10;stage      handle_pending&#10;",
                    "tiger-web failures tiger_web.db 3f9a0c51d27e4b8890a1c6d2e5f70b13</pre>",
                    "tiger-web replay tiger_web.db 3f9a0c51d27e4b8890a1c6d2e5f70b13</pre>",
                    "&lt;/pre&gt;&lt;/section&gt;&lt;/div&gt;&lt;script&gt;alert(&#39;x&#39;)" ++
                        "&lt;/script&gt;&#10;&#10;event: kissly&#10;data: html &lt;p&gt;owned",
                };
                for (parts) |part| {
                    if (std.mem.indexOf(u8, body, part) == null) {
                        std.debug.print("not found: {s}\nin: {s}\n", .{ part, body });
                        return error.TestUnexpectedResult;
                    }
                }
                try testing.expect(std.mem.indexOf(u8, body, "<script") == null);
                try testing.expect(std.mem.indexOf(u8, body, "<p>owned") == null);
            } else {
                try testing.expectEqual(@as(?u128, null), reference_of(body));
                try testing.expect(std.mem.indexOf(u8, body, "<p>No record: ") != null);
            }
            // A live call's chunk is the same event.
            const event_len =
                write_engine_event(event_buffer, notice, build, reference, &development);
            try testing.expectEqualStrings(body, event_buffer[0..event_len]);
            // The production notice is these bytes, the section taken out
            // (the stamp's sum aside: it is the element's).
            const production_len =
                write_engine(production_buffer, notice, build, null, null, reference, null);
            const production = body_of(production_buffer[0..production_len]);
            try testing.expect(std.mem.indexOf(u8, production, "<section") == null);
            const element = "data: html ";
            const start = std.mem.indexOf(u8, body, element).?;
            const section_start = std.mem.indexOf(u8, body, "<section ").?;
            const production_start = std.mem.indexOf(u8, production, element).?;
            try testing.expectEqualStrings(
                production[production_start .. production.len - "</div>\n\n".len],
                body[start..section_start],
            );
        }
    }
    // The engine's own notices: no failure, no record, in development too.
    for ([_]Notice{ .out_of_date, .not_done }) |notice| {
        const len = write_engine(buffer, notice, build, null, null, null, &development);
        const production_len =
            write_engine(production_buffer, notice, build, null, null, null, null);
        try testing.expectEqualStrings(production_buffer[0..production_len], buffer[0..len]);
        try testing.expect(std.mem.indexOf(u8, buffer[0..len], "<section") == null);
    }
}
