//! What the build says when it refuses a project: one format for every
//! error of the annotation scanner and its checks
//! (`annotation_scanner.zig`, `annotation_body_checks.zig`,
//! `annotation_binding.zig`), modelled on Rust's compiler.
//!
//!     error[render_status_missing]: a render does not show a status its handle returns
//!       --> src/orders.ts:28:4
//!        |
//!     27 |
//!     28 | // [render] .place_order
//!        |    ^^^^^^^^^^^^^^^^^^^^^ no branch for `sold_out`
//!       --> src/orders.ts:19:11
//!        | ...
//!        = in: [render] .place_order
//!        = why: ...
//!        = help: ...
//!
//! A check never prints: it appends a `Diagnostic` to a bounded `List`,
//! and the list is written once, at the end, sorted by path and then by
//! place (`write`). A diagnostic holds indexes and byte offsets, never
//! slices of the source, so it cannot outlive or misname its file. What
//! each `Kind` says is one table (`text_of`): a title, the label under
//! the caret, why the rule exists and what to write instead. A kind
//! without all of them does not compile, and its wording is changed in
//! that one place. The design: `docs/plans/audit-build-1.md`, section 1.
//! Every kind, rendered, is `docs/guide/build-errors.md`, written from
//! `build_diagnostic_examples.zig`.
//!
//! Errors that are not about the developer's source (a usage mistake, a
//! file that cannot be read, a damaged registry) are not kinds: the
//! scanner prints them as one plain line.
//!
//! Every kind is an error: the build has no warnings, as Zig has none
//! (owner, 2026-12-22, `docs/plans/audit-build-1.md`, "No warnings").

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const client = @import("build_diagnostic_client.zig");
const assets = @import("build_diagnostic_assets.zig");
const schema = @import("build_diagnostic_schema.zig");

/// The most errors a list keeps. Past it the build counts the rest and
/// says how many it did not show: a developer fixes the first ones and
/// builds again, and 64 already fill several screens. A fixed array, so
/// that a project with thousands of mistakes costs no more memory than
/// one with one.
pub const errors_max = 64;

/// The most bytes of a diagnostic's one name (an operation, a status, a
/// function, a module, or what a JavaScript parser said of the client
/// file: the longest of V8's syntax errors is 126 bytes). Longer is cut
/// and shown with `...`: a name is there to be recognised, and the caret
/// shows the place in full.
pub const name_size_max = 128;

/// The most characters of a source line shown. Longer is cut and shown
/// with `...`, so that a minified or generated line cannot fill a
/// terminal. 160 is wider than any line a person writes by hand.
pub const line_columns_max = 160;

/// A file's index is a `u16`: the most files a scan may have. A project
/// with more is refused before it is read, with a plain error.
pub const files_max = std.math.maxInt(u16) + 1;

/// A part of a file's content, by byte offsets: `start <= end <=
/// content.len`.
pub const Span = struct {
    start: u32,
    end: u32,

    pub fn text(span: Span, content: []const u8) []const u8 {
        assert(span.start <= span.end);
        assert(span.end <= content.len);
        return content[span.start..span.end];
    }

    /// The span of `slice`, which is a part of `content`.
    pub fn of(content: []const u8, slice: []const u8) Span {
        const content_start = @intFromPtr(content.ptr);
        const slice_start = @intFromPtr(slice.ptr);
        assert(slice_start >= content_start);
        assert(slice_start + slice.len <= content_start + content.len);
        const start: u32 = @intCast(slice_start - content_start);
        return .{ .start = start, .end = start + @as(u32, @intCast(slice.len)) };
    }
};

/// A scanned file: its path as the build names it, and its content.
pub const File = struct { path: []const u8, content: []const u8 };

/// One other place a diagnostic points at: where a phase was first
/// written, the annotation whose function holds another, the return of
/// a status a render does not show.
pub const Related = struct { file: u16, span: Span };

/// At most one name, the one the kind's label and help are filled with.
pub const Name = struct {
    bytes: [name_size_max]u8 = undefined,
    len: u8 = 0,
    /// The name was longer than `name_size_max`: shown with `...`.
    cut: bool = false,

    pub fn from(text: []const u8) Name {
        var name: Name = .{};
        const len = @min(text.len, name_size_max);
        stdx.copy_disjoint(.exact, u8, name.bytes[0..len], text[0..len]);
        name.len = @intCast(len);
        name.cut = text.len > name_size_max;
        assert(name.len <= name_size_max);
        return name;
    }

    pub fn slice(name: *const Name) []const u8 {
        return name.bytes[0..name.len];
    }
};

pub const Diagnostic = struct {
    kind: Kind,
    /// An index into the scan's files.
    file: u16,
    /// Where in that file, by byte offsets: what the caret is under.
    span: Span,
    /// The text of the annotation it is under, `[handle] .place_order`,
    /// in the same file: its phase and operation, as the annotation
    /// writes them. Null when it is under none.
    annotation: ?Span,
    name: Name,
    related: ?Related,
    /// Lines the build wrote for this project, shown after the help: code
    /// to add, as it is to be added, only when the build has run it and
    /// found it right (`annotation_migrations.migration_written`); or the
    /// project's tables as they are, for the developer to write it.
    help_code: ?[]const u8 = null,
};

/// What a kind says. `{name}` in the label or the help is the
/// diagnostic's name. `related` labels the second place; empty for a
/// kind that has none.
pub const Text = struct {
    title: []const u8,
    label: []const u8,
    why: []const u8,
    help: []const u8,
    related: []const u8,
};

pub const name_placeholder = "{name}";

const FilesBitSet = std.bit_set.ArrayBitSet(usize, files_max);

/// The errors of one build, in the order they were found.
pub const List = struct {
    errors: [errors_max]Diagnostic = undefined,
    errors_count: u32 = 0,
    /// Every error found, kept or not.
    errors_total: u32 = 0,
    /// The files that have an error, kept or not. `stdx.BitSetType`
    /// holds at most 256; a scan holds up to `files_max` files.
    files_with_errors: FilesBitSet = FilesBitSet.initEmpty(),

    pub fn add(list: *List, diagnostic: Diagnostic) void {
        assert(diagnostic.span.start <= diagnostic.span.end);
        const text = text_of(diagnostic.kind);
        // A kind whose words take a name is given one; any other, none.
        assert(text_uses_name(text) == (diagnostic.name.len > 0));
        if (diagnostic.related != null) assert(text.related.len > 0);
        list.errors_total += 1;
        list.files_with_errors.set(diagnostic.file);
        if (list.errors_count < errors_max) {
            list.errors[list.errors_count] = diagnostic;
            list.errors_count += 1;
        }
        assert(list.errors_count <= list.errors_total);
        assert(list.errors_count <= errors_max);
    }

    /// The errors kept, in the order they were found (or sorted, after
    /// `write`).
    pub fn errors_slice(list: *const List) []const Diagnostic {
        return list.errors[0..list.errors_count];
    }
};

/// A diagnostic of `kind` at `span` of file `file`.
pub fn make(kind: Kind, file: u16, span: Span, options: struct {
    annotation: ?Span,
    name: []const u8 = "",
    related: ?Related = null,
}) Diagnostic {
    return .{
        .kind = kind,
        .file = file,
        .span = span,
        .annotation = options.annotation,
        .name = Name.from(options.name),
        .related = options.related,
    };
}

pub fn text_uses_name(text: Text) bool {
    return std.mem.indexOf(u8, text.label, name_placeholder) != null or
        std.mem.indexOf(u8, text.help, name_placeholder) != null;
}

// =====================================================================
// Where: a line and a column, counted as an editor counts them
// =====================================================================

pub const Location = struct {
    /// Counted from 1.
    line: u32,
    /// Counted from 1, in characters: a character of several bytes of
    /// UTF-8 is one column, as editors count them. A double-width
    /// character (most of CJK, many emoji) is counted as one too, though
    /// a terminal shows it in two: a caret after one on its line is a
    /// column short. Telling them apart needs Unicode's width table,
    /// which the build does not carry for a rare line.
    column: u32,
};

pub fn location(content: []const u8, offset: u32) Location {
    assert(offset <= content.len);
    const start = line_start(content, offset);
    var line: u32 = 1;
    for (content[0..start]) |byte| {
        if (byte == '\n') line += 1;
    }
    const column = characters_count(content[start..offset]) + 1;
    assert(line > 0);
    assert(column > 0);
    return .{ .line = line, .column = column };
}

fn line_start(content: []const u8, offset: u32) u32 {
    assert(offset <= content.len);
    const before = content[0..offset];
    const newline = std.mem.lastIndexOfScalar(u8, before, '\n') orelse return 0;
    return @intCast(newline + 1);
}

/// Past the line's last character: its `\n`, its `\r\n`, or the end.
fn line_end(content: []const u8, offset: u32) u32 {
    assert(offset <= content.len);
    var end: u32 = @intCast(std.mem.indexOfScalarPos(u8, content, offset, '\n') orelse
        content.len);
    if (end > offset and content[end - 1] == '\r') end -= 1;
    assert(end <= content.len);
    return end;
}

/// One character of `text` at its start: how many bytes it is, and
/// whether it is shown as itself. A byte that is not valid UTF-8 is one
/// character, shown as `?`.
const Character = struct { size: u3, printable: bool };

fn character_at(text: []const u8) Character {
    assert(text.len > 0);
    const size = std.unicode.utf8ByteSequenceLength(text[0]) catch
        return .{ .size = 1, .printable = false };
    if (size > text.len) return .{ .size = 1, .printable = false };
    const point = std.unicode.utf8Decode(text[0..size]) catch
        return .{ .size = 1, .printable = false };
    // Controls, the delete character and the C1 controls.
    const control = point < 0x20 or (point >= 0x7f and point < 0xa0);
    if (control) return .{ .size = size, .printable = point == '\t' };
    return .{ .size = size, .printable = !character_hidden(point) };
}

/// A character that a terminal does not show as itself, one column
/// wide: the bidirectional controls, which reorder the text around them
/// (so that the line shown is not the line the compiler reads), and the
/// characters of no width, which would put the caret a column off. Each
/// is written as `?`.
fn character_hidden(point: u21) bool {
    return switch (point) {
        // Zero width space, joiners, the left-to-right and
        // right-to-left marks.
        0x200b...0x200f => true,
        // Embeddings, overrides and the pop of them.
        0x202a...0x202e => true,
        // Isolates and the pop of them.
        0x2066...0x2069 => true,
        // The byte order mark, a zero width no-break space mid-file.
        0xfeff => true,
        else => false,
    };
}

fn characters_count(text: []const u8) u32 {
    var count: u32 = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        pos += character_at(text[pos..]).size;
        count += 1;
    }
    assert(pos == text.len);
    return count;
}

// =====================================================================
// Writing: the one function that renders a list
// =====================================================================

/// Sorts the list's errors by path and then by place, and writes them,
/// then the line that says the build stopped, if it did. `unreadable` is how many files the build
/// could not read (each already said in a plain line): the build stops
/// for them too, and the last line counts them. Nothing else of the
/// build writes a diagnostic.
pub fn write(writer: anytype, files: []const File, list: *List, unreadable: u32) !void {
    assert(files.len <= files_max);
    sort(files, list.errors[0..list.errors_count]);
    for (list.errors_slice()) |*diagnostic| {
        try diagnostic_write(writer, files, diagnostic);
        try writer.writeAll("\n");
    }
    if (list.errors_total == 0 and unreadable == 0) return;
    const errors_unshown = list.errors_total - list.errors_count;
    if (errors_unshown > 0) {
        try writer.print("error: {d} more {s} not shown: fix these and build again\n", .{
            errors_unshown, plural(errors_unshown, "error", "errors"),
        });
    }
    try writer.writeAll("error: the build stopped: ");
    if (list.errors_total > 0) {
        const files_count: u32 = @intCast(list.files_with_errors.count());
        assert(files_count > 0);
        assert(files_count <= list.errors_total);
        try writer.print("{d} {s} in {d} {s}", .{
            list.errors_total, plural(list.errors_total, "error", "errors"),
            files_count,       plural(files_count, "file", "files"),
        });
        if (unreadable > 0) try writer.writeAll(", and ");
    }
    if (unreadable > 0) {
        try writer.print("{d} {s} could not be read", .{
            unreadable, plural(unreadable, "file", "files"),
        });
    }
    try writer.writeAll("\n");
}

fn plural(count: u32, one: []const u8, many: []const u8) []const u8 {
    return if (count == 1) one else many;
}

/// By path, then by where in the file. Stable, so that two diagnostics
/// at one place keep the order they were found in. At most `errors_max`
/// of them: an insertion sort.
fn sort(files: []const File, diagnostics: []Diagnostic) void {
    assert(diagnostics.len <= errors_max);
    const Order = struct {
        fn less(context: []const File, a: Diagnostic, b: Diagnostic) bool {
            const order = std.mem.order(u8, context[a.file].path, context[b.file].path);
            if (order != .eq) return order == .lt;
            return a.span.start < b.span.start;
        }
    };
    std.sort.insertion(Diagnostic, diagnostics, files, Order.less);
}

/// One diagnostic, as the module comment shows it.
pub fn diagnostic_write(writer: anytype, files: []const File, diagnostic: *const Diagnostic) !void {
    assert(diagnostic.file < files.len);
    const text = text_of(diagnostic.kind);
    const file = files[diagnostic.file];
    assert(diagnostic.span.end <= file.content.len);

    var gutter = line_number_width(location(file.content, diagnostic.span.start).line);
    if (diagnostic.related) |related| {
        assert(related.file < files.len);
        const related_line = location(files[related.file].content, related.span.start).line;
        gutter = @max(gutter, line_number_width(related_line));
    }

    try writer.print("error[{s}]: {s}\n", .{ @tagName(diagnostic.kind), text.title });
    try place_write(writer, gutter, file, diagnostic.span, text.label, diagnostic.name);
    if (diagnostic.related) |related| {
        try place_write(writer, gutter, files[related.file], related.span, text.related, .{});
    }
    try gutter_write(writer, gutter);
    try writer.writeAll("\n");
    if (diagnostic.annotation) |annotation| {
        try gutter_note(writer, gutter, "in");
        try source_text_write(writer, annotation.text(file.content));
        try writer.writeAll("\n");
    }
    try gutter_note(writer, gutter, "why");
    try writer.print("{s}\n", .{text.why});
    try gutter_note(writer, gutter, "help");
    try filled_write(writer, text.help, diagnostic.name);
    try writer.writeAll("\n");
    if (diagnostic.help_code) |code| try help_code_write(writer, gutter, code);
}

/// The lines, each under the help's first word, with what is not
/// printable written as in a source line.
fn help_code_write(writer: anytype, gutter: u32, code: []const u8) !void {
    assert(code.len > 0);
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        try writer.writeByteNTimes(' ', gutter + 1 + "= help: ".len);
        try source_text_write(writer, line);
        try writer.writeAll("\n");
    }
}

fn line_number_width(line: u32) u32 {
    assert(line > 0);
    var width: u32 = 1;
    var rest = line / 10;
    while (rest > 0) : (rest /= 10) width += 1;
    return width;
}

fn gutter_write(writer: anytype, gutter: u32) !void {
    try writer.writeByteNTimes(' ', gutter + 1);
    try writer.writeAll("|");
}

fn gutter_note(writer: anytype, gutter: u32, note: []const u8) !void {
    try writer.writeByteNTimes(' ', gutter + 1);
    try writer.print("= {s}: ", .{note});
}

/// `--> path:line:column`, the line above the place and its line, and
/// the caret under the place with its label.
fn place_write(
    writer: anytype,
    gutter: u32,
    file: File,
    span: Span,
    label: []const u8,
    name: Name,
) !void {
    assert(label.len > 0);
    const content = file.content;
    const at = location(content, span.start);
    try writer.writeByteNTimes(' ', gutter);
    // A path is a name the developer's files give: written as source
    // text is, so that a control character in it reaches no terminal.
    try writer.writeAll("--> ");
    try printable_write(writer, file.path, std.math.maxInt(u32));
    try writer.print(":{d}:{d}\n", .{ at.line, at.column });
    try gutter_write(writer, gutter);
    try writer.writeAll("\n");

    const start = line_start(content, span.start);
    if (start > 0) {
        const above_start = line_start(content, start - 1);
        try source_line_write(writer, gutter, at.line - 1, content, above_start);
    }
    try source_line_write(writer, gutter, at.line, content, start);

    // The caret: under the span's characters on its first line (a span
    // that crosses lines is underlined to the end of the first), one
    // at least, and no further than the line is shown.
    const end = @min(span.end, line_end(content, start));
    const before = characters_count(content[start..span.start]);
    const under = characters_count(content[span.start..@max(span.start, end)]);
    const caret = caret_clamp(before, @max(under, 1));
    try gutter_write(writer, gutter);
    try writer.writeByte(' ');
    try writer.writeByteNTimes(' ', caret.before);
    try writer.writeByteNTimes('^', caret.width);
    try writer.writeByte(' ');
    try filled_write(writer, label, name);
    try writer.writeAll("\n");
}

const Caret = struct { before: u32, width: u32 };

/// A caret within what a line shows: its first `line_columns_max`
/// characters, then `...`. A place past them is drawn under the `...`.
fn caret_clamp(before: u32, width: u32) Caret {
    assert(width > 0);
    const shown_max = line_columns_max + "...".len;
    if (before >= line_columns_max) return .{ .before = line_columns_max, .width = 3 };
    const caret: Caret = .{ .before = before, .width = @min(width, shown_max - before) };
    assert(caret.before + caret.width <= shown_max);
    return caret;
}

/// `NN | text`: the line that starts at `start`.
fn source_line_write(
    writer: anytype,
    gutter: u32,
    line: u32,
    content: []const u8,
    start: u32,
) !void {
    assert(line > 0);
    const end = line_end(content, start);
    var number_buffer: [10]u8 = undefined;
    const number = std.fmt.bufPrint(&number_buffer, "{d}", .{line}) catch unreachable;
    assert(number.len <= gutter);
    try writer.writeByteNTimes(' ', gutter - number.len);
    try writer.print("{s} |", .{number});
    const text = content[start..end];
    if (text.len == 0) {
        try writer.writeAll("\n");
        return;
    }
    try writer.writeByte(' ');
    try source_text_write(writer, text);
    try writer.writeAll("\n");
}

/// Source text as a terminal shows it in one column per character: a
/// tab as one space, what is not printable as `?`, and no more than
/// `line_columns_max` characters, then `...`.
fn source_text_write(writer: anytype, text: []const u8) !void {
    try printable_write(writer, text, line_columns_max);
}

/// `text` one column per character, as `source_text_write` says, cut
/// after `columns_max` characters. Each character is one column
/// written, as `characters_count` counts it for the caret.
fn printable_write(writer: anytype, text: []const u8, columns_max: u32) !void {
    assert(columns_max > 0);
    var pos: usize = 0;
    var columns: u32 = 0;
    while (pos < text.len) {
        if (columns == columns_max) {
            try writer.writeAll("...");
            return;
        }
        const character = character_at(text[pos..]);
        if (text[pos] == '\t') {
            try writer.writeByte(' ');
        } else if (character.printable) {
            try writer.writeAll(text[pos..][0..character.size]);
        } else {
            try writer.writeByte('?');
        }
        pos += character.size;
        columns += 1;
    }
    assert(pos == text.len);
}

/// The most times a label or a help names `{name}`: checked for every
/// kind at compile time (`text_check`), so that `filled_write`'s bound
/// is never reached.
const filled_names_max = 3;

/// A label or a help with its `{name}` filled. The name is source text:
/// written as source text is.
fn filled_write(writer: anytype, words: []const u8, name: Name) !void {
    var rest = words;
    // A kind's words name the name at most `filled_names_max` times
    // (`text_check`): the last pass finds none.
    for (0..filled_names_max + 1) |_| {
        const at = std.mem.indexOf(u8, rest, name_placeholder) orelse break;
        assert(name.len > 0);
        try writer.writeAll(rest[0..at]);
        try source_text_write(writer, name.slice());
        if (name.cut) try writer.writeAll("...");
        rest = rest[at + name_placeholder.len ..];
    } else unreachable;
    assert(std.mem.indexOf(u8, rest, name_placeholder) == null);
    try writer.writeAll(rest);
}

// =====================================================================
// The kinds, and what each says
// =====================================================================

/// One kind per rule, named for what is wrong in the developer's terms.
/// A developer or an agent searches `docs/guide/build-errors.md` for
/// the name, and tests assert on it.
pub const Kind = enum(u16) {
    // An annotation, and the function under it.
    annotation_without_function,
    annotation_inside_function,
    comment_under_annotation,
    declaration_not_a_function,
    function_not_exported,
    function_type_parameters,
    function_without_body,
    constant_not_a_function,
    arrow_without_semicolon,
    arrow_returns_function,
    return_type_in_braces,
    phase_repeated,
    action_in_two_languages,
    action_name_uppercase,
    action_name_starts_with_digit,
    action_name_too_long,
    action_name_reserved,
    // A route's directives.
    match_without_route,
    match_malformed,
    match_repeated,
    route_pattern_trailing_slash,
    route_pattern_empty_segment,
    route_pattern_reserved,
    route_parameter_name_empty,
    route_parameter_name_invalid,
    route_shared,
    query_before_match,
    query_malformed,
    query_too_many,
    param_malformed,
    // A live page.
    live_repeated,
    live_takes_nothing,
    live_route_is_cron,
    live_route_is_worker,
    live_route_without_match,
    live_route_not_get,
    live_route_without_render,
    // The phases an operation has.
    request_phase_missing,
    worker_in_zig,
    worker_has_phase,
    cron_in_zig,
    cron_has_phase,
    cron_phase_missing,
    cron_phase_in_other_file,
    cron_handle_without_function,
    crons_too_many,
    cron_prefetch_needs_request,
    submitted_has_render,
    submitted_phase_missing,
    submitted_handle_without_function,
    // A worker's directives.
    worker_timeout_missing,
    worker_timeout_repeated,
    worker_timeout_not_a_duration,
    worker_timeout_unit,
    worker_timeout_zero,
    worker_timeout_too_long,
    worker_failed_missing,
    worker_failed_repeated,
    worker_failed_names_nothing,
    worker_failed_not_one_name,
    // A cron's directive.
    cron_every_missing,
    cron_every_repeated,
    cron_every_not_a_duration,
    cron_every_unit,
    cron_every_zero,
    cron_every_too_long,
    // Statuses.
    render_status_missing,
    render_status_unreturned,
    status_not_literal,
    status_spelling,
    handle_return_missing,
    get_writes,
    write_before_refusal,
    keep_without_write,
    write_rows_unstated,
    status_name_invalid,
    statuses_too_many,
    // Dispatching a worker, and what a worker names.
    worker_not_declared,
    worker_names_missing_action,
    worker_names_worker,
    worker_names_cron,
    worker_names_live_route,
    worker_names_handle_without_function,
    worker_names_zig_action,
    worker_calls_failure_action,
    // The SDK's names.
    sdk_imported_as_namespace,
    sdk_imported_by_default,
    sdk_required,
    sdk_imported_at_run_time,
    sdk_exported_again,
    sdk_path_imported,
    sdk_named_outside_import,
    name_imported_from_other_module,
    worker_used_outside_handle,
    worker_not_called,
    worker_call_in_template,
    action_used_outside_worker,
    action_not_called,
    action_indexed,
    action_call_in_template,
    operation_renamed,
    render_list_renamed,
    // What a worker reads.
    worker_db_not_named,
    worker_db_not_called,
    worker_sql_not_literal,
    worker_sql_not_select,
    // What a phase may be, and call.
    route_async,
    route_returns_body,
    route_params_returned,
    handle_async,
    render_async,
    render_page_not_named,
    clock_read,
    randomness_unseeded,
    outside_reached,
    handler_waits,
    templates_too_deep,
    prefetch_parameters,
    prefetch_async,
    prefetch_waits,
    prefetch_returns_no_object,
    prefetch_returns_twice,
    prefetch_value_not_query,
    prefetch_query_not_returned,
    prefetch_order_differs,
    prefetch_too_many_queries,
    // SQL.
    prefetch_sql_not_select,
    render_sql_not_select,
    handle_sql_not_write,
    sql_names_reserved_table,
    sql_not_literal,
    sql_too_long,
    write_replace,
    // SQL against the project's tables (`annotation_queries.zig`).
    sql_column_unknown,
    sql_table_unknown,
    sql_not_prepared,
    sql_clock_read,
    sql_randomness_drawn,
    sql_values_count,
    // A page's client pieces: where a literal is and what it holds.
    client_tagged_template,
    client_literal_starts_in_tag,
    client_literal_ends_in_tag,
    client_literal_ends_open,
    client_text_lt_starts_tag,
    client_nested_literal_changes_context,
    client_hole_in_script_attribute,
    client_hole_in_plain_script,
    client_hole_unquoted,
    client_hole_in_tag,
    client_hole_in_comment,
    client_marker_comment,
    client_markup_declaration,
    client_plaintext,
    client_raw_text_read_two_ways,
    client_live_in_noscript,
    client_framework_attribute,
    client_script_type_encoded,
    client_answer_script,
    client_engine_script,
    client_failure_element,
    client_inline_script,
    client_sig_in_plain_script,
    client_script_not_closed,
    client_value_outside_sig,
    client_srcdoc,
    client_script_type_not_exact,
    client_script_comment_open,
    client_import_leaves_project,
    client_import_alias,
    client_import_not_found,
    client_import_no_grammar,
    client_import_not_literal,
    client_tsconfig_paths,
    // A handler attribute and a `{{ }}`.
    client_attribute_duplicate,
    client_handler_unquoted,
    client_handler_not_closed,
    client_hole_in_handler,
    client_hole_in_binding,
    client_hole_in_script,
    client_hole_beside_binding,
    client_binding_not_closed,
    client_binding_in_tag,
    client_binding_unquoted,
    client_binding_quote_ends,
    client_binding_attribute_not_closed,
    client_binding_in_title,
    client_binding_breaks_markup,
    client_binding_not_whole,
    client_binding_not_one_expression,
    client_character_reference,
    client_backslash,
    client_mirror_not_bound,
    client_mirror_unchecked,
    client_binding_reads_no_signal,
    client_binding_text_moved,
    client_binding_in_template,
    client_handler_async_returns_false,
    // A signals script.
    client_sig_not_first,
    client_sig_not_one_name,
    client_sig_declared_twice,
    client_sig_without_value,
    client_sig_encoder_required,
    client_sig_not_a_value,
    client_sig_not_json,
    client_sig_not_finite,
    client_script_return,
    client_sig_reads_signal,
    client_name_collides,
    client_script_name_not_function,
    client_signal_redeclared,
    client_script_syntax,
    client_handler_syntax,
    client_binding_syntax,
    client_code_too_deep,
    client_literals_too_deep,
    client_file_not_parsed,
    client_literals_unreadable,
    // What client code calls and names; what a render writes on `page`;
    // `page.run(code, values)`.
    client_action_computed,
    client_action_unknown,
    client_action_in_binding,
    client_operation_renamed,
    client_document_write,
    client_document_current_script,
    client_with,
    client_same_text_two_ways,
    client_signal_sent_by_read,
    client_render_returns_value,
    client_js_code_not_literal,
    client_js_values_not_object,
    client_js_code_syntax,
    client_js_code_two_ways,
    client_selector_invalid,
    client_code_refused_by_browser,
    // A project's own files (`client_assets.zig`).
    asset_not_found,
    asset_path_query,
    asset_url_outside,
    asset_path_escaped,
    asset_path_built,
    asset_path_in_code,
    asset_path_left,
    asset_cycle,
    asset_extension_unknown,
    asset_too_large,
    assets_too_large,
    assets_too_many,
    asset_name_refused,
    asset_name_too_long,
    asset_not_file,
    asset_unreadable,
    assets_not_directory,
    asset_directory_too_deep,
    assets_too_many_directories,
    assets_too_many_entries,
    // The project's tables (`annotation_migrations.zig`).
    schema_not_migrated,
    migration_not_in_schema,
    schema_object_differs,
    schema_rows_differ,
    schema_row_from_clock,
    schema_default_changes,
    schema_missing,
    migrations_missing,
    migration_name,
    migration_number_twice,
    migration_number_missing,
    migration_empty,
    migration_refused_sql,
    migration_needs_empty_table,
    migration_failed,
    foreign_key_no_parent,
    foreign_key_deferred,
    schema_file_too_large,
    migrations_too_large,
    migrations_too_many,
    migrations_not_directory,
    schema_file_unreadable,
    // The engine's file, as joined (`client_engine_check.zig`).
    engine_file_refused,
};

pub fn text_of(kind: Kind) Text {
    return texts[@intFromEnum(kind)];
}

/// Every kind's words, gathered from the groups below by name: a group's
/// field that names no kind does not compile, nor does a kind named
/// twice or not at all, nor one whose title, label, why or help is
/// empty (`Text` has no defaults).
const texts: [kinds_count]Text = texts: {
    @setEvalBranchQuota(10_000_000);
    const groups = .{
        texts_annotation,   texts_route,         texts_live,           texts_phases,
        texts_worker,       texts_cron,          texts_status,         texts_names,
        texts_sdk,          texts_worker_reads,  texts_phase_code,     texts_sql,
        client.texts_place, client.texts_pieces, client.texts_scripts, client.texts_code,
        assets.texts,       schema.texts,        texts_queries,
    };
    var found: [kinds_count]?Text = .{null} ** kinds_count;
    for (groups) |group| {
        for (@typeInfo(@TypeOf(group)).@"struct".fields) |field| {
            const kind = @field(Kind, field.name);
            if (found[@intFromEnum(kind)] != null) @compileError("twice: " ++ field.name);
            found[@intFromEnum(kind)] = @field(group, field.name);
        }
    }
    var all: [kinds_count]Text = undefined;
    for (&all, found, 0..) |*text, text_found, index| {
        const name = @tagName(@as(Kind, @enumFromInt(index)));
        text.* = text_found orelse @compileError("a kind with no words: " ++ name);
        text_check(text.*);
    }
    break :texts all;
};

const kinds_count = std.enums.values(Kind).len;

fn text_check(comptime text: Text) void {
    assert(text.title.len > 0);
    assert(text.label.len > 0);
    assert(text.why.len > 0);
    assert(text.help.len > 0);
    // A title is one line, without the build's own vocabulary.
    assert(std.mem.indexOfScalar(u8, text.title, '\n') == null);
    for ([_][]const u8{ text.title, text.label, text.why, text.help, text.related }) |words| {
        for ([_][]const u8{ "scanner", "manifest", "registry", "token" }) |internal| {
            assert(std.mem.indexOf(u8, words, internal) == null);
        }
    }
    // The name is filled into the label and the help only, at most
    // `filled_names_max` times in each (`filled_write`).
    for ([_][]const u8{ text.label, text.help }) |words| {
        assert(std.mem.count(u8, words, name_placeholder) <= filled_names_max);
    }
    assert(std.mem.indexOf(u8, text.title, name_placeholder) == null);
    assert(std.mem.indexOf(u8, text.why, name_placeholder) == null);
    assert(std.mem.indexOf(u8, text.related, name_placeholder) == null);
}

const seconds = std.time.ms_per_s;
const minutes = std.time.ms_per_min;
const hours = std.time.ms_per_hour;

const timeout_range = std.fmt.comptimePrint("from {d}s to {d}m", .{
    protocol.worker_timeout_min_ms / seconds,
    protocol.worker_timeout_max_ms / minutes,
});
const every_range = std.fmt.comptimePrint("from {d}s to {d}h", .{
    protocol.cron_interval_min_ms / seconds,
    protocol.cron_interval_max_ms / hours,
});
const declare_function = "write an exported function on the first line under the " ++
    "annotation and its directives: `export function name(` or `export const name = (` " ++
    "in TypeScript, `pub fn name(` in Zig";

fn error_text(title: []const u8, label: []const u8, why: []const u8, help: []const u8) Text {
    return .{
        .title = title,
        .label = label,
        .why = why,
        .help = help,
        .related = "",
    };
}

fn related_text(
    title: []const u8,
    label: []const u8,
    related: []const u8,
    why: []const u8,
    help: []const u8,
) Text {
    var text = error_text(title, label, why, help);
    text.related = related;
    return text;
}

const texts_annotation = .{
    .annotation_without_function = error_text(
        "an annotation has no function under it",
        "nothing under it to bind",
        "the build checks and imports the function an annotation is written above; " ++
            "only a request's [handle] may be left out, when it has nothing to write",
        declare_function,
    ),
    .annotation_inside_function = related_text(
        "an annotation is inside another annotation's function",
        "inside the function `{name}`",
        "that function begins here",
        "an annotation binds the function at the top level of its file under it, so " ++
            "one inside a function binds nothing",
        "move the annotation and its function out, above a function of their own at the " ++
            "top level of the file",
    ),
    .comment_under_annotation = error_text(
        "a comment stands between an annotation and its function",
        "not a directive of this annotation",
        "under an annotation come only its directives and then its function, so that a " ++
            "mistyped directive is refused and not taken as a comment",
        "write the comment above the annotation; if it is a directive, check its " ++
            "spelling: `// match`, `// query`, `// live` (a [route]), `// timeout`, " ++
            "`// failed` (a [worker]), `// every` (a [cron]), `// @param` (a [prefetch])",
    ),
    .declaration_not_a_function = error_text(
        "the code under an annotation is not a function the build can name",
        "not a named function",
        "the build imports the function by the name on its first line",
        declare_function,
    ),
    .function_not_exported = error_text(
        "the function under an annotation is not exported",
        "`{name}` is not exported",
        "the framework imports the function by its name from its file",
        "export it: `export function {name}(` in TypeScript, `pub fn {name}(` in Zig",
    ),
    .function_type_parameters = error_text(
        "the function under an annotation takes type parameters",
        "`{name}` takes type parameters",
        "the framework calls a phase's function with one type of argument, which it " ++
            "chooses",
        "remove the type parameters: `export function {name}(ctx: HandleContext)`",
    ),
    .function_without_body = error_text(
        "the declaration under an annotation has no body",
        "`{name}` has no body here",
        "the build checks a phase's body, so it binds the declaration that has one, " ++
            "not an overload signature",
        "write the annotation above the declaration of `{name}` that has the body",
    ),
    .constant_not_a_function = error_text(
        "the constant under an annotation is not a function written there",
        "`{name}` is not a function written here",
        "the build checks the function's body, so the body must be in the declaration",
        "write it as a function: `export function {name}(...) { ... }` or " ++
            "`export const {name} = (...) => { ... };`",
    ),
    .arrow_without_semicolon = error_text(
        "an arrow function under an annotation does not end with `;`",
        "`{name}` has no `;` at its end",
        "an arrow's expression body ends at its `;`, and without one the build cannot " ++
            "tell where the function stops",
        "end the arrow function with `;` after its body: `export const {name} = (...) => ...;`",
    ),
    .arrow_returns_function = error_text(
        "an arrow function under an annotation returns a function",
        "`{name}` returns an arrow function",
        "the build reads the body of the function it binds, and an arrow that returns " ++
            "an arrow has two",
        "write it as a function declaration: `export function {name}(ctx) { ... }`",
    ),
    .return_type_in_braces = error_text(
        "the function under an annotation writes its return type in braces",
        "`{name}` returns a type written in braces",
        "the build finds the body as the first brace after the parameters, so a type in " ++
            "braces there reads as the body",
        "name the type in a constant and return that: " ++
            "`const Result = error{Bad};` then `pub fn {name}(...) Result!void {`",
    ),
    .phase_repeated = related_text(
        "a phase of an action is written twice",
        "a second [{name}]",
        "first written here",
        "each phase of an action runs one function, and of two the build could not " ++
            "say which runs",
        "remove one of the two, or give one of them the name of another action",
    ),
    .action_in_two_languages = related_text(
        "an action's phases are written in two languages",
        "written in {name}",
        "another phase is written here, in the other language",
        "an action runs in one place, the server for Zig or the sidecar for " ++
            "TypeScript, from its route to its render",
        "write every phase of the action in one language",
    ),
    .action_name_uppercase = error_text(
        "an action's name has an uppercase letter",
        "`{name}` has an uppercase letter",
        "an action's name is the same in every language and file the build writes, " ++
            "which take lowercase letters, digits and `_`",
        "rename the action in every annotation that names it, in snake_case: " ++
            "`.place_order`",
    ),
    .action_name_starts_with_digit = error_text(
        "an action's name begins with a digit",
        "`{name}` begins with a digit",
        "an action's name is an identifier in every language the build writes, and " ++
            "an identifier does not begin with a digit",
        "rename the action in every annotation that names it, beginning with a " ++
            "letter: `.first_order`",
    ),
    .action_name_too_long = error_text(
        "an action's name is longer than " ++ operation_name_size_text ++ " characters",
        "`{name}` is longer than " ++ operation_name_size_text ++ " characters",
        "a server checks that its sidecar was built with the same actions by a " ++
            "checksum of their names, which holds each name's length in one byte",
        "give the action a shorter name, in every annotation that names it",
    ),
    .action_name_reserved = error_text(
        "an action is named `__proto__`",
        "`{name}` is JavaScript's name for an object's prototype",
        "a TypeScript project keeps its actions in objects by name, and in an object " ++
            "`__proto__` is no name but the object's prototype; an action's name is " ++
            "kept for good in `operations.json`, so a project in Zig, which may take " ++
            "TypeScript handlers later, is held to it too",
        "give the action another name in every annotation that names it",
    ),
};

const texts_route = .{
    .match_without_route = error_text(
        "a `// match` is not under a [route]",
        "no [route] above it",
        "a match says which requests a route takes, so it is written in the route's block",
        "write it under its route's annotation: `// [route] .get_order` then " ++
            "`// match GET /orders/:id`",
    ),
    .match_malformed = error_text(
        "a `// match` is not written as the build reads it",
        "not a method and a path",
        "the server matches a request by its method and its path, both written out",
        "write a method and a path that begins with `/`: `// match GET /orders/:id`",
    ),
    .match_repeated = error_text(
        "a [route] has a second `// match`",
        "a second match",
        "a route has one method and one path; two routes that share a path are two " ++
            "actions",
        "keep one `// match`, and write the other as a route of its own action",
    ),
    .route_pattern_trailing_slash = error_text(
        "a route's path ends with `/`",
        "ends with `/`",
        "the server ignores a trailing `/` in a route's path, so this route would match " ++
            "`/orders` and never `/orders/` as written",
        "remove the trailing slash: `// match GET /orders`",
    ),
    .route_pattern_empty_segment = error_text(
        "a route's path has an empty segment, `//`",
        "an empty segment",
        "a path is matched segment by segment, and an empty one matches only a request " ++
            "whose path has `//`, which links and forms do not make",
        "write one `/` between segments: `// match GET /orders/:id`",
    ),
    .route_pattern_reserved = error_text(
        "a route's path is one of the server's own files'",
        "under `/assets/`, or beginning `/kissly-`",
        "the server answers every request under `/assets/` and every path that begins " ++
            "`/kissly-` from the files compiled into it, before it matches any route: " ++
            "this route would never be reached",
        "give the route another path: `// match GET /files/:name`",
    ),
    .route_parameter_name_empty = error_text(
        "a route's path has a `:` with no name after it",
        "a parameter with no name",
        "a parameter is read by its name (`req.params.id`)",
        "name the parameter after its `:`: `// match GET /orders/:id`",
    ),
    .route_parameter_name_invalid = error_text(
        "a route parameter's name has a character that is not a letter, a digit or `_`",
        "not a parameter name",
        "a parameter is read by its name (`req.params.order_id`), which is an identifier",
        "use letters, digits and `_`: `// match GET /orders/:order_id`",
    ),
    .route_shared = related_text(
        "two actions match the same method and path",
        "matched by `.{name}` too",
        "the other route",
        "a method and a path are one action: which of two a request is for " ++
            "would be decided by the order their routes are tried in",
        "make them one action whose [route] reads the difference (a query " ++
            "parameter or the body), or give one of them another path",
    ),
    .query_before_match = error_text(
        "a `// query` comes before its route's `// match`",
        "no `// match` above it",
        "a query parameter belongs to the path a match names, so it follows the match",
        "move the line under the route's `// match`: `// match GET /products` then " ++
            "`// query q`",
    ),
    .query_malformed = error_text(
        "a `// query` is not written as the build reads it",
        "not one parameter name",
        "the server reads a query parameter by its one name",
        "write one name of letters, digits and `_`: `// query q`",
    ),
    .query_too_many = error_text(
        "a route has more query parameters than a route may",
        std.fmt.comptimePrint("more than {d}", .{query_params_max}),
        std.fmt.comptimePrint("a request's path and query parameters are held in a " ++
            "fixed table of {d}", .{query_params_max}),
        "read the rest from the request body, or split the route",
    ),
    .param_malformed = error_text(
        "a `// @param` is not written as the build reads it",
        "not `json_array field.subfield`",
        "it tells the server which field of the request body a prefetch's query reads",
        "write the array and the field of its items: `// @param json_array items.product_id`",
    ),
};

/// The most characters of an operation's name. What it bounds: the
/// registry's checksum holds each name's length in one byte
/// (`protocol.zig`, "Operation registry checksum"), the check that a
/// server and its sidecar were built with the same operations. Longer is
/// refused when the operation is first numbered
/// (`action_name_too_long`).
pub const operation_name_size_max = std.math.maxInt(u8);
const operation_name_size_text = std.fmt.comptimePrint("{d}", .{operation_name_size_max});

/// The most `// query` parameters a route may name. What it bounds: a
/// route's parameters, path and query together, are held in the fixed
/// table of `parse.max_route_params` (4) that the server's build checks
/// again (`routes_check`). A route that needs more reads the rest from
/// its body. The scanner holds a route to it (`RouteMatch`).
pub const query_params_max = 4;

const live_help_read = "remove `// live`, or make the page a read of its own: a " ++
    "[route] with `// match GET /path` and a [render]";

const texts_live = .{
    .live_repeated = error_text(
        "a [route] has a second `// live`",
        "a second `// live`",
        "a route is live or it is not",
        "keep one `// live`",
    ),
    .live_takes_nothing = error_text(
        "a `// live` has words after it",
        "nothing goes here",
        "`// live` is the word alone: the page is sent again whenever a table it read " ++
            "is written, with no interval to give",
        "write `// live` alone on its line",
    ),
    .live_route_is_cron = error_text(
        "a cron's [route] is live",
        "a cron has no page",
        "a cron runs on its schedule, with no request and no page to send again",
        live_help_read,
    ),
    .live_route_is_worker = error_text(
        "a worker's [route] is live",
        "a worker has no page",
        "a worker runs for a dispatch, and has no page a browser holds open",
        live_help_read,
    ),
    .live_route_without_match = error_text(
        "a live [route] has no `// match`",
        "no `// match` in this route",
        "the server must know from its route table that the request is a GET",
        "write the route's match: `// match GET /orders/:id`",
    ),
    .live_route_not_get = error_text(
        "a live [route] does not match a GET",
        "not a GET",
        "a stream is opened by a GET, and sent again as one",
        "make the live page a read with `// match GET /path`, and keep the write a route " ++
            "of its own",
    ),
    .live_route_without_render = error_text(
        "a live [route]'s action has no [render]",
        "nothing to send again",
        "what is sent again when a table changes is the page the [render] writes",
        "write the action's `// [render]`",
    ),
};

const texts_phases = .{
    .request_phase_missing = error_text(
        "a request is missing a phase",
        "this request has no [{name}]",
        "a request is routed, read, written and rendered: it has a [route], a " ++
            "[prefetch], a [handle] and a [render]",
        "write the action's `// [{name}]` above an exported function that does it",
    ),
    .worker_in_zig = error_text(
        "a [worker] is written in Zig",
        "a worker in a Zig file",
        "workers run in the TypeScript sidecar's worker processes; Zig workers are not " ++
            "built yet",
        "write the worker in a `.ts` file",
    ),
    .worker_has_phase = error_text(
        "a worker has a phase a worker cannot have",
        "a worker has no [{name}]",
        "a worker is one function, run for a dispatch: the action it names has the " ++
            "[prefetch] and [handle] that record its run",
        "remove the [{name}], or give it to an action of its own that the worker " ++
            "names with `action.<name>(id, data)`",
    ),
    .cron_in_zig = error_text(
        "a [cron] is written in Zig",
        "a cron in a Zig file",
        "a cron's [handle] runs in the TypeScript sidecar; Zig crons are not built yet",
        "write the cron and its [prefetch] and [handle] in a `.ts` file",
    ),
    .cron_has_phase = error_text(
        "a cron has a phase a cron cannot have",
        "a cron has no [{name}]",
        "a cron runs on its schedule, with no request and no page: it has a [prefetch] " ++
            "and a [handle]",
        "remove the [{name}]",
    ),
    .cron_phase_missing = error_text(
        "a cron is missing a phase",
        "this cron has no [{name}]",
        "a cron reads what is due in its [prefetch] and does it in its [handle]",
        "write the cron's `// [{name}]` in its file, under the `// [cron]` and its " ++
            "`// every`",
    ),
    .cron_phase_in_other_file = related_text(
        "a cron's phase is not in the file of its [cron]",
        "not in the [cron]'s file",
        "the cron is declared here",
        "a cron and its phases are written in one file, read as one",
        "move this phase into the file of its `// [cron]`",
    ),
    .cron_handle_without_function = error_text(
        "a cron's [handle] has no function under it",
        "no function under it",
        "a cron's [handle] is what the cron does, so it cannot be left out",
        declare_function,
    ),
    .crons_too_many = error_text(
        std.fmt.comptimePrint("a project has more than {d} crons", .{protocol.crons_max}),
        std.fmt.comptimePrint("cron {d} and on", .{protocol.crons_max + 1}),
        std.fmt.comptimePrint("the server runs one cron at a time, and the last of {d} " ++
            "due together waits for the other {d}", .{
            protocol.crons_max, protocol.crons_max - 1,
        }),
        "let one cron serve several kinds of work, each its own query for what is due",
    ),
    .cron_prefetch_needs_request = error_text(
        "a cron's [prefetch] reads something only a request has",
        "the server cannot run this with no request",
        "the server runs a cron's prefetch with no request, so each query's parameters " ++
            "are the action's time or a number",
        "pass `ctx.now` or a number, and do any arithmetic in SQL: " ++
            "`WHERE created_at < ?1 - 86400000`, given `ctx.now`",
    ),
    .submitted_has_render = error_text(
        "an action a worker submits has a [render]",
        "nothing renders it",
        "an action a worker submits has no address and no request, so it has no page",
        "remove the [render]: it has a [prefetch] and a [handle]",
    ),
    .submitted_phase_missing = error_text(
        "an action a worker submits is missing a phase",
        "no [{name}], and a worker submits it",
        "the framework records a worker's run by running the action it names, which " ++
            "reads in its [prefetch] and writes in its [handle]",
        "write the action's `// [{name}]` above an exported function that does it",
    ),
    .submitted_handle_without_function = error_text(
        "the [handle] of an action a worker submits has no function under it",
        "no function under it",
        "the framework records a worker's run with what that [handle] writes",
        declare_function,
    ),
};

const texts_worker = .{
    .worker_timeout_missing = error_text(
        "a [worker] has no `// timeout`",
        "no timeout",
        "a running worker holds one of the server's places for workers until it ends, " ++
            "so how long it may run is said, with no default",
        "write its timeout on the line after the annotation, " ++ timeout_range ++
            ": `// timeout 30s`",
    ),
    .worker_timeout_repeated = error_text(
        "a [worker] has a second `// timeout`",
        "a second timeout",
        "a worker has one timeout, and of two the build could not say which holds",
        "keep one `// timeout`",
    ),
    .worker_timeout_not_a_duration = error_text(
        "a worker's timeout is not a duration",
        "not a number and a unit",
        "a timeout is a whole number and its unit with no space, so that it reads one way",
        "write a whole number and `s` or `m`, " ++ timeout_range ++
            ": `// timeout 30s`, `// timeout 2m`",
    ),
    .worker_timeout_unit = error_text(
        "a worker's timeout has a unit that is not `s` or `m`",
        "not s (seconds) or m (minutes)",
        "a timeout is " ++ timeout_range ++ ", in seconds or minutes",
        "write it in seconds or minutes: `// timeout 30s`, `// timeout 2m`",
    ),
    .worker_timeout_zero = error_text(
        "a worker's timeout is zero",
        "zero",
        "a run with no time is ended before it starts",
        "give it time, " ++ timeout_range ++ ": `// timeout 30s`",
    ),
    .worker_timeout_too_long = error_text(
        std.fmt.comptimePrint("a worker's timeout is over {d} minutes", .{
            protocol.worker_timeout_max_ms / minutes,
        }),
        "too long",
        std.fmt.comptimePrint("a running worker holds one of the server's {d} places " ++
            "for workers while it runs, and while every place is held no other worker runs", .{
            protocol.in_flight_workers_max,
        }),
        "split the job into workers that each name an action that dispatches the " ++
            "next, each " ++ timeout_range,
    ),
    .worker_failed_missing = error_text(
        "a [worker] does not say what runs when it fails",
        "no `// failed`",
        "a run that throws or passes its timeout is recorded by an action, and the " ++
            "worker names which, with no default",
        "name the action that records a failed run: `// failed .payment_failed`",
    ),
    .worker_failed_repeated = error_text(
        "a [worker] has a second `// failed`",
        "a second `// failed`",
        "a worker has one action that runs when it fails",
        "keep one `// failed .action`",
    ),
    .worker_failed_names_nothing = error_text(
        "a worker's `// failed` names no action",
        "no action named",
        "the framework submits the named action when a run of the worker fails",
        "write the action's name with its dot: `// failed .payment_failed`",
    ),
    .worker_failed_not_one_name = error_text(
        "a worker's `// failed` is not one action's name",
        "not one name",
        "a worker has one action that runs when it fails",
        "write one name with its dot and nothing after it: `// failed .payment_failed`",
    ),
};

const texts_cron = .{
    .cron_every_missing = error_text(
        "a [cron] has no `// every`",
        "no interval",
        "a cron runs on its interval, which has no default",
        "write its interval on the line after the annotation, " ++ every_range ++
            ": `// every 1m`",
    ),
    .cron_every_repeated = error_text(
        "a [cron] has a second `// every`",
        "a second `// every`",
        "a cron has one interval, and of two the build could not say which holds",
        "keep one `// every`",
    ),
    .cron_every_not_a_duration = error_text(
        "a cron's interval is not a duration",
        "not a number and a unit",
        "an interval is a whole number and its unit with no space, so that it reads one way",
        "write a whole number and `s`, `m` or `h`, " ++ every_range ++
            ": `// every 30s`, `// every 5m`, `// every 1h`",
    ),
    .cron_every_unit = error_text(
        "a cron's interval has a unit that is not `s`, `m` or `h`",
        "not s (seconds), m (minutes) or h (hours)",
        "an interval is " ++ every_range ++ ", in seconds, minutes or hours",
        "write it in seconds, minutes or hours: `// every 30s`, `// every 5m`, `// every 1h`",
    ),
    .cron_every_zero = error_text(
        "a cron's interval is zero",
        "zero",
        "a cron with no interval would run without pause",
        "give it an interval, " ++ every_range ++ ": `// every 1m`",
    ),
    .cron_every_too_long = error_text(
        std.fmt.comptimePrint("a cron's interval is over {d} hours", .{
            protocol.cron_interval_max_ms / hours,
        }),
        "too long",
        "the schedule is not kept across a restart, so a longer interval would promise " ++
            "a period the server does not keep",
        "keep what is due at a time of day in a table with a time column, read by a cron " ++
            "that runs more often: `// every 1h`",
    ),
};

const texts_status = .{
    .render_status_missing = related_text(
        "a [render] does not show a status its [handle] returns",
        "no branch for `{name}`",
        "returned here",
        "the build checks that every outcome of a handle has a branch, by the render's own " ++
            "tests of `ctx.status`; a copy of it, a `default` and another function's tests " ++
            "are not read",
        "add a branch for it: `case \"{name}\":` in a `switch (ctx.status)`, or " ++
            "`if (ctx.status === \"{name}\")`",
    ),
    .render_status_unreturned = related_text(
        "a [render] tests for a status its [handle] does not return",
        "never the status here",
        "the handle, which returns no such status",
        "a render is given only a status its handle returns (`ok` alone when no function " ++
            "is under the [handle]), so this test always comes out the same: a typo, or " ++
            "what is left of a status that is gone",
        "write {name}, or remove the test",
    ),
    .status_not_literal = error_text(
        "a [handle] returns a status the build cannot read",
        "not a status written out",
        "an action's statuses are collected from its handle's own returns, and its " ++
            "render is checked against each, so every return writes its status out",
        "return the status itself: `return \"sold_out\";`, " ++
            "`return full ? \"sold_out\" : \"ok\";` or " ++
            "`return { status: \"ok\", session: \"signOut\" };`",
    ),
    .status_spelling = error_text(
        "a [handle] returns a status that is not lowercase letters, digits and `_`",
        "not lowercase letters, digits and `_`",
        "a status crosses to every language by its name, which each writes as an " ++
            "identifier, and an empty status names none",
        "write the status in lowercase letters, digits and `_`: `return \"sold_out\";`",
    ),
    .handle_return_missing = error_text(
        "a [handle] can end without returning a status",
        "reached with no status returned",
        "the status a handle returns is its answer; without one the action fails and " ++
            "nothing it wrote is saved",
        "end it with a return: `return \"ok\";`; or return in every branch: an `if` and " ++
            "its `else`, a `switch` with a `default`, a `try` and its `catch` (a return " ++
            "inside a loop does not count: the loop may not run)",
    ),
    .get_writes = related_text(
        "a GET's [handle] writes",
        "`{name}` in a handle that a GET runs",
        "matched as a GET here",
        "a GET only reads: a browser sends one by itself (a link, a restored tab, a " ++
            "preview), another site can make it send one as the signed-in user, and a " ++
            "live page's runs again on every change; writing, dispatching a worker and " ++
            "changing the session are all writes",
        "match POST: `// match POST /...`, sent by a form or a button; when the GET is a " ++
            "page, give the write an action of its own",
    ),
    .write_before_refusal = related_text(
        "a [handle] refuses after it has written",
        "a refusal after a write",
        "the write it follows",
        "a status that is not `ok` is a refusal, and a refusal changes nothing: the " ++
            "server commits none of the writes and dispatches of an answer that refuses",
        "decide before writing: move the check above the write; if the writes are " ++
            "meant to stay, say so: `return { status: \"invalid_password\", keep: true };`",
    ),
    .keep_without_write = error_text(
        "a [handle] returns `keep: true` that keeps nothing",
        "nothing to keep",
        "`keep: true` says that a refusal's writes stay, so it is written only on a " ++
            "status that is not `ok` and that a write comes before",
        "remove it: `return { status: \"invalid_password\" };`, or `return \"ok\";`",
    ),
    .write_rows_unstated = error_text(
        "a write that can miss does not say how many rows it changes",
        "{name}: how many rows?",
        "only an INSERT of one row with no conflict clause makes exactly one row or " ++
            "fails; any other write can change no row, or more than one; the server " ++
            "compares the rows the write says with the rows SQLite changed (not those " ++
            "a trigger or a foreign key's action changed), and fails the action, " ++
            "nothing saved, when they differ; the count is a whole number written out, " ++
            "or \"any\"",
        "{name} says its rows after the call: `db.execute(\"UPDATE orders SET paid = 1 " ++
            "WHERE id = ?1\", ctx.id).expectRows(1);`, or `.expectRows(\"any\")` for a " ++
            "write that may rightly change any number",
    ),
    .status_name_invalid = error_text(
        "a [handle] returns a status whose name is not snake_case",
        "`{name}` is not snake_case (at most " ++ operation_name_size_text ++ " characters)",
        "a status crosses to every language by its name, which each writes as an " ++
            "identifier",
        "rename the status in snake_case, lowercase letters, digits and `_`, beginning " ++
            "with a letter: `return \"sold_out\";`",
    ),
    .statuses_too_many = error_text(
        "a project's handlers return more statuses than a project may have",
        "`{name}` is one past the limit",
        "the server holds an action's status in one byte, and one of its values is `ok`, " ++
            "which every project has",
        "let actions share statuses (`not_found`, `invalid`) rather than each its own",
    ),
};

const texts_names = .{
    .worker_not_declared = error_text(
        "a [handle] dispatches a worker that does not exist",
        "no `[worker] .{name}`",
        "a dispatch is committed with the handle's writes, so its worker must be one the " ++
            "build knows",
        "declare the worker: `// [worker] .{name}` above its function, with its " ++
            "`// timeout` and `// failed`",
    ),
    .worker_names_missing_action = error_text(
        "a worker names an action that does not exist",
        "no action `.{name}`",
        "the framework records a worker's run by submitting the action it names",
        "write the action `.{name}` with a `// [prefetch]` and a `// [handle]`, or " ++
            "fix the name",
    ),
    .worker_names_worker = error_text(
        "a worker names another worker as the action that records its run",
        "`.{name}` is a worker",
        "the action that records a run has a [prefetch] and a [handle], and a worker " ++
            "has neither",
        "name an action with a [prefetch] and a [handle]; to start `.{name}`, " ++
            "dispatch it from a [handle] with `worker.{name}(id, data)`",
    ),
    .worker_names_cron = error_text(
        "a worker names a cron as the action that records its run",
        "`.{name}` is a cron",
        "a cron runs on its own schedule, and is not submitted for a run",
        "name an action of its own, with a [prefetch] and a [handle]",
    ),
    .worker_names_live_route = error_text(
        "a worker names a live page's action",
        "`.{name}` is live",
        "an action a worker names writes, and a live page is a read that is rendered " ++
            "again on every change",
        "name an action of its own that writes, and keep `.{name}` a read",
    ),
    .worker_names_handle_without_function = error_text(
        "a worker names an action whose [handle] has no function",
        "`.{name}` has no [handle] function",
        "the framework records a worker's run with what the action's [handle] writes",
        "write the [handle] of `.{name}` as a function",
    ),
    .worker_names_zig_action = error_text(
        "a worker names an action written in Zig",
        "`.{name}` is written in Zig",
        "a worker's actions run in the TypeScript sidecar, as workers do; Zig ones " ++
            "are not built yet",
        "write `.{name}` in a `.ts` file",
    ),
    .worker_calls_failure_action = related_text(
        "a worker calls an action that runs when a worker fails",
        "`.{name}` runs when a worker fails",
        "named here, by a worker's `// failed`",
        "the framework submits a worker's failure action itself, when a run of that " ++
            "worker fails",
        "to fail, throw: the framework then submits the action this worker's " ++
            "`// failed` names",
    ),
};

const sdk_help = "import the SDK by name, in one statement: " ++
    "`import { worker } from \"tigerweb-node\";`";
const sdk_why = "the build reads every use of `worker` and `action` only when the SDK " ++
    "is imported by name";

const texts_sdk = .{
    .sdk_imported_as_namespace = error_text(
        "the SDK is imported as a namespace",
        "`import * as`",
        sdk_why,
        sdk_help,
    ),
    .sdk_imported_by_default = error_text(
        "the SDK is imported by default",
        "a default import",
        sdk_why,
        sdk_help,
    ),
    .sdk_required = error_text("the SDK is loaded with `require`", "required", sdk_why, sdk_help),
    .sdk_imported_at_run_time = error_text(
        "the SDK is imported at run time",
        "`import(...)`",
        sdk_why,
        sdk_help,
    ),
    .sdk_exported_again = error_text(
        "the SDK is exported again from a handler file",
        "`export ... from`",
        sdk_why ++ ", in each file that uses it",
        "import from the SDK in each file itself: `import { worker } from \"tigerweb-node\";`",
    ),
    .sdk_path_imported = error_text(
        "a path into the SDK is imported",
        "a path into the SDK",
        "the SDK exports only its root, which is what the build reads",
        sdk_help,
    ),
    .sdk_named_outside_import = error_text(
        "the SDK's name is written other than as the source of an import",
        "not an import",
        sdk_why,
        sdk_help,
    ),
    .name_imported_from_other_module = error_text(
        "`worker` or `action` is imported from a module that is not the SDK",
        "`{name}` from another module",
        "in handler files `worker` and `action` are the SDK's names, so the build can " ++
            "read every dispatch and every action a worker names",
        "import it from the SDK, or give the other module's export another name: " ++
            "`import { jobs } from \"./jobs\";`",
    ),
    .worker_used_outside_handle = error_text(
        "`worker` is used outside the body of a [handle]",
        "outside a [handle]",
        "a dispatch is committed with its handle's writes, so only a [handle] dispatches, " ++
            "itself",
        "dispatch from the [handle]'s own body: `worker.charge_payment(ctx.id, data);`",
    ),
    .worker_not_called = error_text(
        "`worker` is used other than as a call",
        "not a call",
        "the build reads every dispatch as `worker.<name>(...)` with the name written out",
        "call it where you dispatch: `worker.charge_payment(ctx.id, data);`; it cannot be " ++
            "renamed, passed on, stored or indexed",
    ),
    .worker_call_in_template = error_text(
        "`worker` is called inside a template literal",
        "inside a template",
        "the build does not read calls inside a template literal",
        "make the call a statement of its own: `worker.charge_payment(ctx.id, data);`",
    ),
    .action_used_outside_worker = error_text(
        "`action` is used outside the body of a [worker]",
        "outside a [worker]",
        "only a worker names the action that records its run, and it does so itself",
        "name it in the [worker]'s own body: `action.payment_done(ctx.id, data);`",
    ),
    .action_not_called = error_text(
        "`action` is used other than as a call",
        "not a call",
        "the build reads every action a worker names as `action.<name>(...)`",
        "call it: `action.payment_done(ctx.id, data);`; it cannot be renamed, passed " ++
            "on or stored",
    ),
    .action_indexed = error_text(
        "`action` is indexed rather than called by name",
        "a computed name",
        "the build reads every action a worker names, so each is written out",
        "write the name out: `action.payment_done(ctx.id, data);`",
    ),
    .action_call_in_template = error_text(
        "`action` is called inside a template literal",
        "inside a template",
        "the build does not read calls inside a template literal",
        "make the call a statement of its own: `action.payment_done(ctx.id, data);`",
    ),
    .operation_renamed = error_text(
        "`operation` is now called `action`",
        "the old name of `action`",
        "the SDK exports `action`, the name a worker names what records its run with; " ++
            "`operation` was its name before, and the SDK has no export of that name now",
        "import `action` instead, and write `action.payment_done(ctx.id, data);` " ++
            "where the worker wrote `operation.payment_done(ctx.id, data);`",
    ),
    .render_list_renamed = error_text(
        "`html`, `js` and `signals` are now methods of `page`",
        "`{name}` is no export now",
        "a render writes its answer on its second parameter, `page`, one piece per call, " ++
            "and the browser applies them in the order written; the SDK has no export " ++
            "`html`, `js` or `signals` now, and a render returns nothing",
        "remove the import, and write `page.html(markup)` for `html(markup)`, " ++
            "`page.sig({ ... })` for `signals({ ... })`, `page.run(code, { ... })` for " ++
            "`js(code, { ... })`, in the order the list had them",
    ),
};

const texts_worker_reads = .{
    .worker_db_not_named = error_text(
        "a worker's second parameter is not named `db`",
        "the second parameter",
        "a worker reads through `db`, so that the build reads every query it makes",
        "name it `db`: `export async function charge(ctx, db) {`",
    ),
    .worker_db_not_called = error_text(
        "a worker uses `db` other than as `db.query(...)` or `db.queryAll(...)`",
        "not a query",
        "the build reads every query a worker makes, so `db` is only called",
        "read with `db.query(\"SELECT ...\", ctx.id)`; `db` cannot be renamed, passed " ++
            "on or stored",
    ),
    .worker_sql_not_literal = error_text(
        "a worker reads with SQL that is not written out",
        "not one string literal",
        "the build reads every statement a worker can run, so its SQL is one string " ++
            "literal",
        "write the SQL out and pass values as parameters: " ++
            "`db.query(\"SELECT ... WHERE id = ?1\", ctx.id)`",
    ),
    .worker_sql_not_select = error_text(
        "a worker's SQL is not a SELECT",
        "not a SELECT",
        "a worker reads, and what it does is recorded by the action it names",
        "read with SELECT, and write in the [handle] of the action the worker names",
    ),
};

const forms_note = "`req.now` in a [route], `ctx.now` in a [prefetch], [handle] or [render]";
const random_note = "`req.random` in a [route], `ctx.random` in a [prefetch], [handle] or " ++
    "[render]";

const texts_phase_code = .{
    .route_async = error_text(
        "a [route] is async",
        "async",
        "a route reads the request and returns the id and data at once",
        "remove `async`; work that waits belongs in a [worker]",
    ),
    .route_returns_body = error_text(
        "a [route] returns `body`",
        "`data`, not `body`",
        "the later phases are given what a route returns as `data`, and a key " ++
            "named otherwise is read by nothing",
        "return `{ id, data: { ... } }`: `req.body` is the request's own",
    ),
    .route_params_returned = error_text(
        "a [route] returns `params`",
        "`params` is read by nothing",
        "a route passes on an id and `data`, and nothing else: path and query parameters " ++
            "reach only `route`, as `req.params`, so a later phase is given what it needs " ++
            "in `data`",
        "pass what a later phase needs in `data`: " ++
            "`return { id: req.params.id, data: { tab: req.params.tab } };`",
    ),
    .handle_async = error_text(
        "a [handle] is async",
        "async",
        "a handle's writes and status are taken when it returns, and what it does after " ++
            "an `await` is lost",
        "remove `async`; work that waits belongs in a [worker], dispatched with " ++
            "`worker.<name>(id, data)`",
    ),
    .render_async = error_text(
        "a [render] is async",
        "async",
        "a render's answer is what it writes on `page` before it returns; the page is " ++
            "sealed then",
        "remove `async`; read what the page needs in the [prefetch]",
    ),
    .render_page_not_named = error_text(
        "a [render]'s second parameter is not named `page`",
        "the second parameter",
        "a render writes its answer on `page`, and the build reads what it writes by " ++
            "that name: the code of `page.run` is compiled into the page's script",
        "name it `page`: `export function render(ctx: RenderContext, page: Page) {`",
    ),
    .clock_read = error_text(
        "a handler reads the machine's clock",
        "{name} reads the clock",
        "a handler run again on the same action (a live page, a replay, a test) must " ++
            "give the same answer",
        "use the action's time: " ++ forms_note,
    ),
    .randomness_unseeded = error_text(
        "a handler draws randomness that is not the action's",
        "{name} is not the action's randomness",
        "a handler run again on the same action (a live page, a replay, a test) must " ++
            "give the same answer",
        "use the action's randomness: " ++ random_note,
    ),
    .outside_reached = error_text(
        "a handler reaches outside the server",
        "{name} reaches outside",
        "a handler run again on the same action must give the same answer, and the " ++
            "outside may answer differently",
        "do it in a [worker], dispatched from the [handle] with `worker.<name>(id, data)`",
    ),
    .handler_waits = error_text(
        "a handler waits",
        "{name} waits",
        "a handler's answer is taken when it returns, and what runs after is lost",
        "do the work that waits in a [worker], dispatched from the [handle]",
    ),
    .templates_too_deep = error_text(
        "template literals are nested deeper than the build reads",
        "nested too deep",
        "the build reads the code inside template literals, to a fixed depth",
        "nest them less: build the inner part in a variable first",
    ),
    .prefetch_parameters = error_text(
        "a [prefetch]'s parameters are not named `ctx` and `db`",
        "the build reads `ctx`, then `db`",
        "the build reads a prefetch's queries by these names (`db.query`, `ctx.id`), " ++
            "and under other names reads none of them",
        "name them `ctx` and `db`: " ++
            "`export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {`",
    ),
    .prefetch_async = error_text(
        "a [prefetch] is async",
        "async",
        "a prefetch declares what to read and the server reads it: it runs no query itself",
        "remove `async` and return the queries: `return { order: db.query(...) };`",
    ),
    .prefetch_waits = error_text(
        "a [prefetch] waits",
        "waits",
        "`db.query` returns no rows in a prefetch: it declares a query, and the rows are " ++
            "in `ctx.prefetched` when the [handle] runs",
        "remove `await`, `.then` and promises: `return { order: db.query(...) };`",
    ),
    .prefetch_returns_no_object = error_text(
        "a [prefetch] does not return its queries in an object literal",
        "not an object literal",
        "the name each query is returned under is the name its rows have in " ++
            "`ctx.prefetched`",
        "return an object literal: `return { order: db.query(...) };`",
    ),
    .prefetch_returns_twice = error_text(
        "a [prefetch] has more than one `return`",
        "more than one return",
        "a prefetch's queries are read from its one return",
        "build the queries first and return them once: `return { order, lines };`",
    ),
    .prefetch_value_not_query = error_text(
        "a [prefetch] returns something that is not one of its queries",
        "not a query",
        "each name a prefetch returns is a query whose rows the [handle] reads",
        "return only queries: `db.query(...)`, `db.queryAll(...)` or a name assigned one",
    ),
    .prefetch_query_not_returned = error_text(
        "a [prefetch] makes a query it does not return",
        "a query not returned",
        "the rows of a query are given to the [handle] under the name it is returned by",
        "return every query under a name, or remove the one not needed",
    ),
    .prefetch_order_differs = error_text(
        "a [prefetch] returns its queries in another order than it makes them",
        "out of order",
        "the server matches a query to its name by position, so the order is the same " ++
            "for the build, the server and the sidecar",
        "return the queries in the order they are made, each once",
    ),
    .prefetch_too_many_queries = error_text(
        std.fmt.comptimePrint("a [prefetch] declares more than {d} queries", .{
            protocol.queries_max,
        }),
        "too many queries",
        "a page reads a few things, so a prefetch is held to 16 queries: one that needs " ++
            "more is better joined in SQL",
        "join the reads in SQL, or read the rest in a worker",
    ),
};

const sql_max_text = std.fmt.comptimePrint("{d}", .{protocol.sql_max});

const sql_preview_why = "the build holds each phase to its side of the database: a " ++
    "prefetch reads, a handle writes";

const texts_sql = .{
    .prefetch_sql_not_select = error_text(
        "a [prefetch]'s SQL is not a SELECT",
        "not a SELECT",
        sql_preview_why,
        "read with SELECT here, and write in the [handle]",
    ),
    .render_sql_not_select = error_text(
        "a [render]'s SQL is not a SELECT",
        "not a SELECT",
        "a render only shows the page: what it needs is read in the [prefetch], and " ++
            "writes are the [handle]'s",
        "read what the page needs in the [prefetch], and write in the [handle]",
    ),
    .handle_sql_not_write = error_text(
        "a [handle]'s SQL is not an INSERT, UPDATE or DELETE",
        "not a write",
        sql_preview_why,
        "read in the [prefetch]: the rows are in `ctx.prefetched` when the [handle] runs",
    ),
    .sql_names_reserved_table = error_text(
        "SQL names a table whose name begins with `" ++
            protocol.table_name_reserved_prefix ++ "`",
        "a name of the framework's own",
        "tables named `" ++ protocol.table_name_reserved_prefix ++ "...` are the " ++
            "framework's, and the server refuses a handler's SQL that names one",
        "give the table another name",
    ),
    .sql_not_literal = error_text(
        "SQL is not written out where it is run",
        "not written out here",
        "the build checks a phase's SQL, and the server runs a prefetch's queries " ++
            "itself, only by reading the SQL at the call; a constant, strings joined " ++
            "with `+` or a template with `${}` hide it from both",
        "write the SQL at the call, as one string in any quotes, in backticks when it " ++
            "spans lines; a value is a parameter: " ++
            "`db.execute(\"UPDATE orders SET paid = 1 WHERE id = ?1\", ctx.id)`",
    ),
    .sql_too_long = error_text(
        "SQL is longer than the server runs",
        "over " ++ sql_max_text ++ " bytes",
        "the server runs a statement of at most " ++ sql_max_text ++ " bytes, and " ++
            "refuses a longer one when it is run",
        "write a shorter statement: a list of values is one parameter, " ++
            "`WHERE id IN (SELECT value FROM json_each(?1))`",
    ),
    .write_replace = error_text(
        "a write replaces rows (REPLACE)",
        "deletes the rows it collides with",
        "REPLACE, INSERT OR REPLACE and UPDATE OR REPLACE delete every row the new one " ++
            "collides with, and SQLite counts none of the rows they delete, so neither " ++
            "`.expectRows` nor the server can see them",
        "write an upsert, which changes the one row it names, and say its row: " ++
            "`db.execute(\"INSERT INTO stock (id, n) VALUES (?1, ?2) ON CONFLICT (id) " ++
            "DO UPDATE SET n = excluded.n\", ctx.id, n).expectRows(1);`",
    ),
};

const queries_why = "the server runs this SQL on the tables `schema.sql` makes, where SQLite " ++
    "refuses it: whatever runs it would fail, each time";
const sql_effect_why = "a handler run again on the same action (a live page, a replay, a test) " ++
    "must give the same answer, and a write run again from the log must write the same row; " ++
    "the server refuses this SQL too";
const queries_removed = "the newest migration took it away";

const texts_queries = .{
    .sql_column_unknown = Text{
        .title = "SQL names a column that is not there",
        .label = "{name}",
        .why = queries_why,
        .help = "name a column the table has. A new column is made in `schema.sql` and in a " ++
            "migration: `docs/guide/where-a-rule-goes.md`, \"Changing the tables\"",
        .related = queries_removed,
    },
    .sql_table_unknown = Text{
        .title = "SQL names a table that is not there",
        .label = "{name}",
        .why = queries_why,
        .help = "name a table the project has. A new table is made in `schema.sql` and in " ++
            "a migration: `docs/guide/where-a-rule-goes.md`, \"Changing the tables\"",
        .related = queries_removed,
    },
    .sql_not_prepared = error_text(
        "SQL that SQLite cannot run on the project's tables",
        "SQLite's words: {name}",
        queries_why,
        "correct the statement; or, when SQLite's words are about a view or a trigger the " ++
            "statement uses, correct that in `schema.sql` and in a migration",
    ),
    .sql_clock_read = error_text(
        "a handler's SQL reads the clock",
        "{name}",
        sql_effect_why,
        "pass the action's time, `ctx.now`, as a parameter: `db.query(\"SELECT id FROM orders " ++
            "WHERE due_at < ?1\", ctx.now)`. It is in milliseconds; as SQLite writes a time it " ++
            "is `datetime(?1 / 1000, 'unixepoch')`",
    ),
    .sql_randomness_drawn = error_text(
        "a handler's SQL draws randomness",
        "{name}",
        sql_effect_why,
        "draw it with `ctx.random` and pass it as a parameter: `db.execute(\"INSERT INTO " ++
            "codes (code) VALUES (?1)\", ctx.random.int(\"code\", 1000000))`. For rows in a " ++
            "random order, read them and choose with `ctx.random` in the [handle]",
    ),
    .sql_values_count = error_text(
        "a call gives its SQL more or fewer values than the SQL has parameters",
        "{name}",
        "the server binds one value to each parameter, `?1` to the first value after the SQL, " ++
            "and refuses a statement that is given another number",
        "a statement has as many parameters as the highest number in it: `?3` alone makes " ++
            "three. Give a value for each, and none more",
    ),
};

// =====================================================================
// For the checks' tests: a diagnostic as a test names it
// =====================================================================

/// What a test asserts of a diagnostic: its kind, where it points as a
/// developer reads it, and the operation of the annotation it is under
/// ("" when it is under none).
pub const Expected = struct {
    kind: Kind,
    path: []const u8,
    line: u32,
    column: u32,
    operation: []const u8 = "",
};

/// The operation an annotation's text names: `place_order` of
/// `[handle] .place_order`.
pub fn annotation_operation(content: []const u8, annotation: ?Span) []const u8 {
    const span = annotation orelse return "";
    const text = span.text(content);
    const dot = std.mem.lastIndexOfScalar(u8, text, '.') orelse return "";
    return text[dot + 1 ..];
}

/// The list's errors are `expected`, in the order they were found, and
/// no more were counted. Every diagnostic is printed when they differ.
pub fn expect_errors(files: []const File, list: *const List, expected: []const Expected) !void {
    assert(@import("builtin").is_test);
    try expect_diagnostics(files, list.errors_slice(), list.errors_total, expected);
}

fn expect_diagnostics(
    files: []const File,
    found: []const Diagnostic,
    total: u32,
    expected: []const Expected,
) !void {
    const same = found.len == expected.len and total == found.len and
        for (found, expected) |*diagnostic, want| {
            if (!diagnostic_is(files, diagnostic, want)) break false;
        } else true;
    if (same) return;
    std.debug.print("expected {d} diagnostics:\n", .{expected.len});
    for (expected) |want| {
        std.debug.print("  {s} {s}:{d}:{d} .{s}\n", .{
            @tagName(want.kind), want.path, want.line, want.column, want.operation,
        });
    }
    std.debug.print("found {d} ({d} counted):\n", .{ found.len, total });
    for (found) |*diagnostic| {
        const file = files[diagnostic.file];
        const at = location(file.content, diagnostic.span.start);
        std.debug.print("  {s} {s}:{d}:{d} .{s}\n", .{
            @tagName(diagnostic.kind),
            file.path,
            at.line,
            at.column,
            annotation_operation(file.content, diagnostic.annotation),
        });
    }
    return error.TestExpectedEqual;
}

fn diagnostic_is(files: []const File, diagnostic: *const Diagnostic, want: Expected) bool {
    const file = files[diagnostic.file];
    const at = location(file.content, diagnostic.span.start);
    return diagnostic.kind == want.kind and
        std.mem.eql(u8, file.path, want.path) and
        at.line == want.line and
        at.column == want.column and
        std.mem.eql(u8, annotation_operation(file.content, diagnostic.annotation), want.operation);
}

// =====================================================================
// Tests: the writer's bounds. Every kind's words are rendered in
// `build_diagnostic_examples.zig`, against `testdata/build_diagnostics.txt`.
// =====================================================================

fn test_render(files: []const File, diagnostic: Diagnostic, expected: []const u8) !void {
    var output = std.ArrayList(u8).init(std.testing.allocator);
    defer output.deinit();

    try diagnostic_write(output.writer(), files, &diagnostic);
    try std.testing.expectEqualStrings(expected, output.items);
}

test "write: a line above, a caret under the span, the notes" {
    const content = "const a = 1;\nreturn status;\n";
    const files = [_]File{.{ .path = "src/a.ts", .content = content }};
    const status = std.mem.indexOf(u8, content, "status").?;
    try test_render(&files, make(
        .templates_too_deep,
        0,
        .{ .start = @intCast(status), .end = @intCast(status + 6) },
        .{ .annotation = null },
    ),
        \\error[templates_too_deep]: template literals are nested deeper than the build reads
        \\ --> src/a.ts:2:8
        \\  |
        \\1 | const a = 1;
        \\2 | return status;
        \\  |        ^^^^^^ nested too deep
        \\  |
        \\  = why: the build reads the code inside template literals, to a fixed depth
        \\  = help: nest them less: build the inner part in a variable first
        \\
    );
}

test "write: a caret after a character of two bytes lines up by characters" {
    const content = "const caf\u{e9} = Date.now();\n";
    const files = [_]File{.{ .path = "a.ts", .content = content }};
    const at = std.mem.indexOf(u8, content, "Date").?;
    const diagnostic = make(
        .clock_read,
        0,
        .{ .start = @intCast(at), .end = @intCast(at + "Date.now()".len) },
        .{ .annotation = null, .name = "`Date.now()`" },
    );
    try std.testing.expectEqual(@as(u32, 14), location(content, @intCast(at)).column);
    var output = std.ArrayList(u8).init(std.testing.allocator);
    defer output.deinit();

    try diagnostic_write(output.writer(), &files, &diagnostic);
    var lines = std.mem.splitScalar(u8, output.items, '\n');
    _ = lines.next();
    try std.testing.expectEqualStrings(" --> a.ts:1:14", lines.next().?);
    _ = lines.next();
    try std.testing.expectEqualStrings("1 | const caf\u{e9} = Date.now();", lines.next().?);
    try std.testing.expectEqualStrings(
        "  |              ^^^^^^^^^^ `Date.now()` reads the clock",
        lines.next().?,
    );
}

test "write: a tab is one space, a byte that is not printable is ?" {
    const content = "\tx\x01 = \xff1;\n";
    const files = [_]File{.{ .path = "a.ts", .content = content }};
    const at = std.mem.indexOf(u8, content, "1;").?;
    try test_render(&files, make(
        .templates_too_deep,
        0,
        .{ .start = @intCast(at), .end = @intCast(at + 1) },
        .{ .annotation = null },
    ),
        \\error[templates_too_deep]: template literals are nested deeper than the build reads
        \\ --> a.ts:1:8
        \\  |
        \\1 |  x? = ?1;
        \\  |        ^ nested too deep
        \\  |
        \\  = why: the build reads the code inside template literals, to a fixed depth
        \\  = help: nest them less: build the inner part in a variable first
        \\
    );
}

test "write: a long line is cut at 160 columns, and a place past them is under the cut" {
    const long = "x" ** 200;
    const content = "a\n" ++ long ++ "\n";
    const files = [_]File{.{ .path = "a.ts", .content = content }};
    const at: u32 = 2 + 180;
    const diagnostic = make(.templates_too_deep, 0, .{ .start = at, .end = at + 4 }, .{
        .annotation = null,
    });
    var output = std.ArrayList(u8).init(std.testing.allocator);
    defer output.deinit();

    try diagnostic_write(output.writer(), &files, &diagnostic);
    var lines = std.mem.splitScalar(u8, output.items, '\n');
    _ = lines.next();
    try std.testing.expectEqualStrings(" --> a.ts:2:181", lines.next().?);
    _ = lines.next();
    _ = lines.next();
    try std.testing.expectEqualStrings("2 | " ++ "x" ** 160 ++ "...", lines.next().?);
    try std.testing.expectEqualStrings(
        "  | " ++ " " ** 160 ++ "^^^ nested too deep",
        lines.next().?,
    );
}

test "write: a span at the end of the file, and one that crosses lines" {
    const content = "first line\nsecond";
    const files = [_]File{.{ .path = "a.ts", .content = content }};
    const end: u32 = @intCast(content.len);
    try test_render(&files, make(.templates_too_deep, 0, .{ .start = end, .end = end }, .{
        .annotation = null,
    }),
        \\error[templates_too_deep]: template literals are nested deeper than the build reads
        \\ --> a.ts:2:7
        \\  |
        \\1 | first line
        \\2 | second
        \\  |       ^ nested too deep
        \\  |
        \\  = why: the build reads the code inside template literals, to a fixed depth
        \\  = help: nest them less: build the inner part in a variable first
        \\
    );
    // From "line" on the first line into the second: underlined to the
    // end of the first.
    try test_render(&files, make(.templates_too_deep, 0, .{ .start = 6, .end = 14 }, .{
        .annotation = null,
    }),
        \\error[templates_too_deep]: template literals are nested deeper than the build reads
        \\ --> a.ts:1:7
        \\  |
        \\1 | first line
        \\  |       ^^^^ nested too deep
        \\  |
        \\  = why: the build reads the code inside template literals, to a fixed depth
        \\  = help: nest them less: build the inner part in a variable first
        \\
    );
}

test "write: a related place is a second block with its own label" {
    const first = "// [handle] .save\nexport function a() {}\n";
    const second = "\n\n\n\n\n\n\n\n\n// [handle] .save\nexport function b() {}\n";
    const files = [_]File{
        .{ .path = "src/a.ts", .content = first },
        .{ .path = "src/b.ts", .content = second },
    };
    const at: u32 = @intCast(std.mem.indexOf(u8, second, "[handle]").?);
    const annotation: Span = .{ .start = at, .end = at + @as(u32, "[handle] .save".len) };
    try test_render(&files, make(.phase_repeated, 1, annotation, .{
        .annotation = annotation,
        .name = "handle",
        .related = .{ .file = 0, .span = .{ .start = 3, .end = 17 } },
    }),
        \\error[phase_repeated]: a phase of an action is written twice
        \\  --> src/b.ts:10:4
        \\   |
        \\ 9 |
        \\10 | // [handle] .save
        \\   |    ^^^^^^^^^^^^^^ a second [handle]
        \\  --> src/a.ts:1:4
        \\   |
        \\ 1 | // [handle] .save
        \\   |    ^^^^^^^^^^^^^^ first written here
        \\   |
        \\   = in: [handle] .save
        \\
    ++ "   = why: " ++ (comptime text_of(.phase_repeated).why) ++ "\n" ++
        \\   = help: remove one of the two, or give one of them the name of another action
        \\
    );
}

test "list: the 65th error is counted, not kept, and the summary says so" {
    const content = "x\n";
    const files = [_]File{.{ .path = "a.ts", .content = content }};
    var list: List = .{};
    for (0..errors_max + 1) |_| {
        list.add(make(.templates_too_deep, 0, .{ .start = 0, .end = 1 }, .{
            .annotation = null,
        }));
    }
    try std.testing.expectEqual(@as(u32, errors_max), list.errors_count);
    try std.testing.expectEqual(@as(u32, errors_max + 1), list.errors_total);

    var output = std.ArrayList(u8).init(std.testing.allocator);
    defer output.deinit();

    try write(output.writer(), &files, &list, 0);
    try std.testing.expect(std.mem.startsWith(u8, output.items, "error[templates_too_deep]"));
    try std.testing.expect(std.mem.endsWith(
        u8,
        output.items,
        "error: 1 more error not shown: fix these and build again\n" ++
            "error: the build stopped: 65 errors in 1 file\n",
    ));
}

test "list: sorted by path, then by place" {
    const files = [_]File{
        .{ .path = "src/b.ts", .content = "xxxx" },
        .{ .path = "src/a.ts", .content = "xxxx" },
    };
    var list: List = .{};
    const places = [_]struct { file: u16, start: u32 }{
        .{ .file = 0, .start = 3 }, .{ .file = 1, .start = 2 },
        .{ .file = 0, .start = 1 }, .{ .file = 1, .start = 0 },
    };
    for (places) |place| {
        list.add(make(.templates_too_deep, place.file, .{
            .start = place.start,
            .end = place.start + 1,
        }, .{ .annotation = null }));
    }
    var output = std.ArrayList(u8).init(std.testing.allocator);
    defer output.deinit();

    try write(output.writer(), &files, &list, 0);
    const sorted = list.errors_slice();
    try std.testing.expectEqual(@as(u16, 1), sorted[0].file);
    try std.testing.expectEqual(@as(u32, 0), sorted[0].span.start);
    try std.testing.expectEqual(@as(u16, 1), sorted[1].file);
    try std.testing.expectEqual(@as(u16, 0), sorted[2].file);
    try std.testing.expectEqual(@as(u32, 1), sorted[2].span.start);
    try std.testing.expect(std.mem.endsWith(
        u8,
        output.items,
        "error: the build stopped: 4 errors in 2 files\n",
    ));
}

test "list: files that could not be read are counted in the summary with the errors" {
    const files = [_]File{.{ .path = "src/a.ts", .content = "xxxx" }};
    var list: List = .{};
    list.add(make(.templates_too_deep, 0, .{ .start = 0, .end = 1 }, .{ .annotation = null }));
    var output = std.ArrayList(u8).init(std.testing.allocator);
    defer output.deinit();

    try write(output.writer(), &files, &list, 2);
    try std.testing.expect(std.mem.endsWith(
        u8,
        output.items,
        "error: the build stopped: 1 error in 1 file, and 2 files could not be read\n",
    ));

    // Only files that could not be read: the summary alone.
    var empty: List = .{};
    output.clearRetainingCapacity();
    try write(output.writer(), &files, &empty, 1);
    try std.testing.expectEqualStrings(
        "error: the build stopped: 1 file could not be read\n",
        output.items,
    );

    // Neither: nothing.
    output.clearRetainingCapacity();
    try write(output.writer(), &files, &empty, 0);
    try std.testing.expectEqualStrings("", output.items);
}

test "write: a bidirectional control or a character of no width is ?, in a line and a path" {
    // U+202E (right-to-left override) and U+200B (zero width space): a
    // terminal would reorder the line, or show no column for it.
    const content = "a\u{202e}b\u{200b} = x;\n";
    const files = [_]File{.{ .path = "src/\u{2066}a\x1b.ts", .content = content }};
    const at: u32 = @intCast(std.mem.indexOf(u8, content, "x;").?);
    try std.testing.expectEqual(@as(u32, 8), location(content, at).column);
    try test_render(&files, make(.templates_too_deep, 0, .{ .start = at, .end = at + 1 }, .{
        .annotation = null,
    }),
        \\error[templates_too_deep]: template literals are nested deeper than the build reads
        \\ --> src/?a?.ts:1:8
        \\  |
        \\1 | a?b? = x;
        \\  |        ^ nested too deep
        \\  |
        \\  = why: the build reads the code inside template literals, to a fixed depth
        \\  = help: nest them less: build the inner part in a variable first
        \\
    );
}
