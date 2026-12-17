//! One binding: the function under an annotation, read once.
//!
//! The scanner's walk (`annotation_scanner.zig`, `file_scan`) reads an
//! annotation's directives and then the declaration under it, with
//! `declaration_parse`: the function's name, and where its header and
//! its body are in the file (`Span`s). Every check of a phase's code
//! reads those spans, so every check reads the one function the adapter
//! imports by that name. What the build cannot bind is refused, saying
//! why (`Refusal`, `refusal_print`), as are a comment between an
//! annotation and its function (`comment_refused`), an annotation with
//! no function where its phase needs one (`missing_refused`), and an
//! annotation inside a bound function (`nested_refused`). The phases an
//! operation needs are one table (`phase_need`), by the kind of the
//! operation (`operation_kind`), checked by one loop (`phases_check`);
//! what a worker names is checked against what can be submitted for
//! it (`worker_targets_check`).
//!
//! In a file of its own because the scanner is near the 256 KiB a file
//! may have (tidy, "tidy no large blobs").

const std = @import("std");
const assert = std.debug.assert;
const scanner = @import("annotation_scanner.zig");
const body_checks = @import("annotation_body_checks.zig");

const Phase = scanner.Phase;
const Annotation = scanner.Annotation;
const LanguageAdapter = scanner.LanguageAdapter;
const find_adapter = scanner.find_adapter;
const function_declared = scanner.function_declared;
const parse_annotation = scanner.parse_annotation;
const user_phase_name = scanner.user_phase_name;
const WorkerTarget = scanner.WorkerTarget;
const is_identifier_char = body_checks.is_identifier_char;
const skip_balanced = body_checks.skip_balanced;
const skip_string_literal = body_checks.skip_string_literal;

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
};

pub const BodyKind = enum { block, expression };

/// The function an annotation binds, as its declaration writes it.
pub const Function = struct {
    /// What the adapter imports it by: a slice of the content.
    name: []const u8,
    /// The line of the declaration's first byte, counted from 1.
    line: u32,
    /// From the declaration's first byte to the end of its body, and the
    /// `;` that follows it, when one does.
    declaration: Span,
    /// From the declaration's first byte to where its body begins: its
    /// name, parameters and return type (an arrow's `=>` too).
    header: Span,
    /// A block: past its `{`, through the `}` that closes it. An
    /// expression: from its first byte after the `=>` to the `;` that
    /// ends it.
    body: Span,
    body_kind: BodyKind,
};

/// What an annotation binds.
pub const Binding = union(enum) {
    /// A `[cron]`: it annotates no function of its own.
    none,
    /// A request's `[handle]` with no function: nothing to write.
    skipped,
    function: Function,
};

/// Why the declaration under an annotation is not a function the build
/// can bind.
pub const Refusal = enum {
    not_function,
    not_exported,
    type_parameters,
    body_absent,
    value_not_function,
    arrow_unterminated,
    arrow_nested,
    return_type_braces,
};

pub const Parsed = union(enum) { function: Function, refused: Refusal };

/// The function declared at `start`, the first byte of the first line
/// of code under an annotation (`line`), as `adapter` writes one: its
/// name read as `function_declared` reads it, and then its spans.
///
/// A function (`export function name(`, `pub fn name(`) has its
/// parameters and then its body: the first brace past them that is not
/// a type's (`body_open`). A constant (`export const name =`) is bound
/// when its value is a function written there: a function expression,
/// or an arrow, whose body is a block or an expression that ends at the
/// first `;` outside brackets (`arrow_tail`). Anything else is refused,
/// with what to write instead.
pub fn declaration_parse(
    content: []const u8,
    start: u32,
    line: u32,
    adapter: LanguageAdapter,
) Parsed {
    assert(content.len <= std.math.maxInt(u32));
    assert(start < content.len);
    assert(line > 0);
    assert(!std.ascii.isWhitespace(content[start]));

    const line_end = std.mem.indexOfScalarPos(u8, content, start, '\n') orelse content.len;
    const line_text = content[start..line_end];
    const declared = function_declared(line_text, adapter) catch {
        if (constant_name(line_text, adapter) != null) return .{ .refused = .value_not_function };
        return .{ .refused = .not_function };
    };
    if (!declared.exported) return .{ .refused = .not_exported };

    // `function_declared` read a `(` or `<` after a function's name, a
    // `=` or `:` after a constant's, on the line.
    const name_start = @intFromPtr(declared.name.ptr) - @intFromPtr(content.ptr);
    const follows = space_skip(content, name_start + declared.name.len);
    assert(follows < line_end);
    const tail: Tail = switch (content[follows]) {
        '<' => return .{ .refused = .type_parameters },
        '(' => function_tail(content, follows, adapter),
        '=', ':' => constant_tail(content, follows, adapter),
        else => unreachable,
    };
    const ends = switch (tail) {
        .ends => |ends| ends,
        .refused => |refusal| return .{ .refused = refusal },
    };
    const function: Function = .{
        .name = declared.name,
        .line = line,
        .declaration = .{ .start = start, .end = @intCast(ends.declaration_end) },
        .header = .{ .start = start, .end = @intCast(ends.header_end) },
        .body = .{ .start = @intCast(ends.body_start), .end = @intCast(ends.body_end) },
        .body_kind = ends.body_kind,
    };
    function_assert(content, function);
    return .{ .function = function };
}

fn function_assert(content: []const u8, function: Function) void {
    assert(function.name.len > 0);
    assert(function.line > 0);
    assert(function.declaration.start == function.header.start);
    assert(function.header.start < function.header.end);
    assert(function.body.start <= function.body.end);
    assert(function.body.end <= function.declaration.end);
    assert(function.declaration.end <= content.len);
    const name_start = @intFromPtr(function.name.ptr) - @intFromPtr(content.ptr);
    assert(name_start >= function.header.start);
    assert(name_start + function.name.len <= function.header.end);
    switch (function.body_kind) {
        .block => {
            assert(content[function.header.end] == '{');
            assert(function.header.end + 1 == function.body.start);
            assert(content[function.body.end - 1] == '}');
        },
        .expression => {
            assert(function.header.end == function.body.start);
            assert(function.body.start < function.body.end);
            assert(content[function.body.end] == ';');
            assert(function.body.end + 1 == function.declaration.end);
        },
    }
}

/// Where a declaration's parts end, past its name.
const Ends = struct {
    header_end: usize,
    body_start: usize,
    body_end: usize,
    declaration_end: usize,
    body_kind: BodyKind,
};

const Tail = union(enum) { ends: Ends, refused: Refusal };

/// A function's parameters, from `open`, their `(`, and then its body.
fn function_tail(content: []const u8, open: usize, adapter: LanguageAdapter) Tail {
    assert(content[open] == '(');
    const parameters_end = skip_balanced(content, open, '(', ')') orelse
        return .{ .refused = .body_absent };
    const brace = switch (body_open(content, parameters_end, adapter)) {
        .brace => |brace| brace,
        .refused => |refusal| return .{ .refused = refusal },
    };
    const ends = block_ends(content, brace) orelse return .{ .refused = .body_absent };
    return .{ .ends = ends };
}

/// A block body from its `{` at `brace` to the `}` that closes it, and
/// the `;` after it on its line, if any. Null when it does not close.
fn block_ends(content: []const u8, brace: usize) ?Ends {
    assert(content[brace] == '{');
    const body_end = skip_balanced(content, brace, '{', '}') orelse return null;
    assert(body_end > brace + 1);
    assert(content[body_end - 1] == '}');
    const after = space_skip(content, body_end);
    const semicolon = after < content.len and content[after] == ';';
    return .{
        .header_end = brace,
        .body_start = brace + 1,
        .body_end = body_end,
        .declaration_end = if (semicolon) after + 1 else body_end,
        .body_kind = .block,
    };
}

const Open = union(enum) { brace: usize, refused: Refusal };

/// The brace that opens a function's body, past its parameters, which
/// end at `from`: the first that is not a type's. A declaration that
/// ends first (a `;`, the next annotation or declaration, the end of
/// the file) has no body: an overload signature.
fn body_open(content: []const u8, from: usize, adapter: LanguageAdapter) Open {
    assert(from <= content.len);
    var pos = from;
    while (pos < content.len) {
        if (text_skip(content, pos, adapter.comment_prefix)) |end| {
            assert(end > pos);
            pos = end;
            continue;
        }
        const char = content[pos];
        switch (char) {
            '\n' => {
                if (declaration_begins(content, pos + 1, adapter, true)) {
                    return .{ .refused = .body_absent };
                }
            },
            ';' => return .{ .refused = .body_absent },
            '(', '[' => {
                pos = skip_balanced(content, pos, char, closer(char)) orelse
                    return .{ .refused = .body_absent };
                continue;
            },
            '{' => switch (adapter.type_braces) {
                .after_type_keyword => return brace_after_keyword(content, from, pos),
                .after_type_punctuation => {
                    if (!brace_of_type(content, from, pos)) return .{ .brace = pos };
                    pos = skip_balanced(content, pos, '{', '}') orelse
                        return .{ .refused = .body_absent };
                    continue;
                },
            },
            else => {},
        }
        pos += 1;
    }
    return .{ .refused = .body_absent };
}

/// Whether the brace at `brace`, past parameters that end at `from`,
/// opens a type: the last character before it that is not a space is a
/// type's punctuation (`:`, `<`, `,`, `|`, `&`, `(` or `[`), as
/// TypeScript writes an object type.
fn brace_of_type(content: []const u8, from: usize, brace: usize) bool {
    assert(from <= brace);
    assert(content[brace] == '{');
    const before = std.mem.trimRight(u8, content[from..brace], " \t\r\n");
    if (before.len == 0) return false;
    return std.mem.indexOfScalar(u8, ":<,|&([", before[before.len - 1]) != null;
}

/// The first brace past a function's parameters (which end at `from`)
/// is its body's, in a language that writes types in braces after a
/// keyword (Zig: `error{`, `struct {`, `union(enum) {`). Unless the
/// return type ends with such a keyword: then the brace is the type's,
/// which the build refuses.
fn brace_after_keyword(content: []const u8, from: usize, brace: usize) Open {
    assert(from <= brace);
    assert(content[brace] == '{');
    var before = std.mem.trimRight(u8, content[from..brace], " \t\r\n");
    // `union(enum) {`, `enum(u8) {`: the keyword's argument.
    if (std.mem.endsWith(u8, before, ")")) {
        const open = std.mem.lastIndexOfScalar(u8, before, '(') orelse 0;
        before = std.mem.trimRight(u8, before[0..open], " \t\r\n");
    }
    for ([_][]const u8{ "error", "struct", "enum", "union", "opaque" }) |keyword| {
        if (!std.mem.endsWith(u8, before, keyword)) continue;
        const at = before.len - keyword.len;
        if (at > 0 and is_identifier_char(before[at - 1])) continue;
        return .{ .refused = .return_type_braces };
    }
    return .{ .brace = brace };
}

/// A constant's value, from `at` past its name (its `=`, or the `:` of
/// its type), when the value is a function written there: a function
/// expression, or an arrow.
fn constant_tail(content: []const u8, at: usize, adapter: LanguageAdapter) Tail {
    assert(content[at] == '=' or content[at] == ':');
    assert(adapter.constant_keyword.len > 0);
    const equals = switch (content[at]) {
        '=' => at,
        ':' => type_end(content, at, adapter, .assignment) orelse
            return .{ .refused = .value_not_function },
        else => unreachable,
    };
    assert(content[equals] == '=');
    const operator = equals + 1 < content.len and
        (content[equals + 1] == '=' or content[equals + 1] == '>');
    if (operator) return .{ .refused = .value_not_function };

    var pos = blank_skip(content, equals + 1);
    if (word_at(content, pos, adapter.modifier_keyword)) {
        pos = blank_skip(content, pos + adapter.modifier_keyword.len);
    }
    if (pos == content.len) return .{ .refused = .value_not_function };
    if (word_at(content, pos, adapter.function_keyword)) {
        pos = blank_skip(content, pos + adapter.function_keyword.len);
        // A name of its own: `= function save(`.
        while (pos < content.len and is_identifier_char(content[pos])) pos += 1;
        pos = blank_skip(content, pos);
        if (pos == content.len) return .{ .refused = .value_not_function };
        if (content[pos] == '<') return .{ .refused = .type_parameters };
        // `function*`, a generator, is not.
        if (content[pos] != '(') return .{ .refused = .value_not_function };
        return function_tail(content, pos, adapter);
    }
    if (content[pos] == '<') return .{ .refused = .type_parameters };
    const arrow = arrow_find(content, pos, adapter) orelse
        return .{ .refused = .value_not_function };
    return arrow_tail(content, arrow, adapter);
}

/// The `=>` of an arrow whose parameters begin at `pos`: in parentheses
/// (and its return type after them), or one name. Null when the value
/// at `pos` is not an arrow (`other`, `wrap(...)`, `5`).
fn arrow_find(content: []const u8, pos: usize, adapter: LanguageAdapter) ?usize {
    assert(pos < content.len);
    var at = pos;
    if (content[at] == '(') {
        at = skip_balanced(content, at, '(', ')') orelse return null;
        at = blank_skip(content, at);
        if (at < content.len and content[at] == ':') {
            return type_end(content, at, adapter, .arrow);
        }
    } else {
        if (!is_identifier_char(content[at]) or std.ascii.isDigit(content[at])) return null;
        while (at < content.len and is_identifier_char(content[at])) at += 1;
        at = blank_skip(content, at);
    }
    if (!std.mem.startsWith(u8, content[at..], "=>")) return null;
    return at;
}

/// An arrow's body, past its `=>` at `arrow`: a block, or an expression
/// that ends at its `;`. Another `=>` in the expression, outside its
/// brackets, is an arrow it returns.
fn arrow_tail(content: []const u8, arrow: usize, adapter: LanguageAdapter) Tail {
    assert(std.mem.startsWith(u8, content[arrow..], "=>"));
    const body_start = blank_skip(content, arrow + 2);
    if (body_start == content.len) return .{ .refused = .arrow_unterminated };
    if (content[body_start] == '{') {
        const ends = block_ends(content, body_start) orelse
            return .{ .refused = .arrow_unterminated };
        return .{ .ends = ends };
    }
    const semicolon = switch (expression_end(content, body_start, adapter)) {
        .semicolon => |semicolon| semicolon,
        .refused => |refusal| return .{ .refused = refusal },
    };
    assert(semicolon >= body_start);
    if (semicolon == body_start) return .{ .refused = .value_not_function };
    return .{ .ends = .{
        .header_end = body_start,
        .body_start = body_start,
        .body_end = semicolon,
        .declaration_end = semicolon + 1,
        .body_kind = .expression,
    } };
}

const ExpressionEnd = union(enum) { semicolon: usize, refused: Refusal };

/// The `;` that ends an expression body beginning at `start`: the
/// first outside its brackets, strings and comments. One not reached
/// before the next annotation or declaration, or the end of the file,
/// is not there.
fn expression_end(content: []const u8, start: usize, adapter: LanguageAdapter) ExpressionEnd {
    assert(start < content.len);
    var depth: u32 = 0;
    var pos = start;
    while (pos < content.len) {
        if (text_skip(content, pos, adapter.comment_prefix)) |end| {
            assert(end > pos);
            pos = end;
            continue;
        }
        switch (content[pos]) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth == 0) return .{ .refused = .arrow_unterminated };
                depth -= 1;
            },
            ';' => {
                if (depth == 0) return .{ .semicolon = pos };
            },
            '=' => {
                const arrow = pos + 1 < content.len and content[pos + 1] == '>';
                if (depth == 0 and arrow) return .{ .refused = .arrow_nested };
            },
            '\n' => {
                const begins = declaration_begins(content, pos + 1, adapter, false);
                if (depth == 0 and begins) return .{ .refused = .arrow_unterminated };
            },
            else => {},
        }
        pos += 1;
    }
    return .{ .refused = .arrow_unterminated };
}

const TypeEnd = enum { assignment, arrow };

/// Past a type that begins after the `:` at `colon`: the `=` that gives
/// the constant its value (`.assignment`), or the `=>` of the arrow
/// whose return type it is (`.arrow`). Null when there is none before
/// the declaration ends. Its brackets and `<>` hold no end of it.
fn type_end(content: []const u8, colon: usize, adapter: LanguageAdapter, end: TypeEnd) ?usize {
    assert(content[colon] == ':');
    var angles: u32 = 0;
    var pos = colon + 1;
    while (pos < content.len) {
        if (text_skip(content, pos, adapter.comment_prefix)) |skipped| {
            assert(skipped > pos);
            pos = skipped;
            continue;
        }
        const char = content[pos];
        switch (char) {
            '\n' => {
                if (declaration_begins(content, pos + 1, adapter, false)) return null;
            },
            ';' => return null,
            '(', '[', '{' => {
                pos = skip_balanced(content, pos, char, closer(char)) orelse return null;
                continue;
            },
            '<' => angles += 1,
            // A type has no `>=`: `Handler<X>= f` closes its arguments.
            '>' => {
                if (angles > 0) angles -= 1;
            },
            '=' => {
                const next: u8 = if (pos + 1 < content.len) content[pos + 1] else 0;
                if (next == '>') {
                    if (end == .arrow and angles == 0) return pos;
                    pos += 2;
                    continue;
                }
                const operator = next == '=' or
                    std.mem.indexOfScalar(u8, "!<=", content[pos - 1]) != null;
                if (end == .assignment and angles == 0 and !operator) return pos;
            },
            else => {},
        }
        pos += 1;
    }
    return null;
}

/// Whether the line at `line_start` begins what follows a declaration:
/// an annotation, or a declaration of its own (its first word the
/// adapter's export keyword, or, with `function_word`, its function
/// keyword).
fn declaration_begins(
    content: []const u8,
    line_start: usize,
    adapter: LanguageAdapter,
    function_word: bool,
) bool {
    assert(line_start <= content.len);
    const line_end = std.mem.indexOfScalarPos(u8, content, line_start, '\n') orelse content.len;
    const line = content[line_start..line_end];
    if (parse_annotation(line, adapter.comment_prefix) != null) return true;
    var pos: usize = 0;
    const word = line_word(line, &pos);
    if (std.mem.eql(u8, word, adapter.export_keyword)) return true;
    return function_word and std.mem.eql(u8, word, adapter.function_keyword);
}

/// Past the comment or the string literal at `pos`, or null when none
/// begins there. As `skip_balanced` reads them: a line comment, or a
/// Zig multiline string line, to the end of its line (not its line
/// break), a block comment through its `*/` (an unclosed one to the end
/// of the content), a string (`skip_string_literal`).
fn text_skip(content: []const u8, pos: usize, line_comment: []const u8) ?usize {
    assert(pos < content.len);
    assert(line_comment.len > 0);
    const rest = content[pos..];
    if (std.mem.startsWith(u8, rest, line_comment) or std.mem.startsWith(u8, rest, "\\\\")) {
        return std.mem.indexOfScalarPos(u8, content, pos, '\n') orelse content.len;
    }
    if (std.mem.startsWith(u8, rest, "/*")) {
        const close = std.mem.indexOfPos(u8, content, pos + 2, "*/") orelse return content.len;
        return close + 2;
    }
    const char = content[pos];
    if (char == '"' or char == '\'' or char == '`') return skip_string_literal(content, pos);
    return null;
}

fn closer(open: u8) u8 {
    return switch (open) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        else => unreachable,
    };
}

/// Past the spaces and tabs at `pos`.
fn space_skip(content: []const u8, pos: usize) usize {
    assert(pos <= content.len);
    var at = pos;
    while (at < content.len and (content[at] == ' ' or content[at] == '\t')) at += 1;
    return at;
}

/// Past the spaces, tabs and line breaks at `pos`.
fn blank_skip(content: []const u8, pos: usize) usize {
    assert(pos <= content.len);
    var at = pos;
    while (at < content.len and std.ascii.isWhitespace(content[at])) at += 1;
    return at;
}

/// Whether `word`, a whole word, is at `pos`. An empty word never is.
fn word_at(content: []const u8, pos: usize, word: []const u8) bool {
    assert(pos <= content.len);
    if (word.len == 0) return false;
    if (!std.mem.startsWith(u8, content[pos..], word)) return false;
    const after = pos + word.len;
    return after == content.len or !is_identifier_char(content[after]);
}

/// The word at `pos.*` in a line, past the spaces and tabs before it:
/// its identifier characters, empty where there are none. `pos.*` is
/// left past the word.
fn line_word(line: []const u8, pos: *usize) []const u8 {
    assert(pos.* <= line.len);
    while (pos.* < line.len and (line[pos.*] == ' ' or line[pos.*] == '\t')) pos.* += 1;
    const begin = pos.*;
    while (pos.* < line.len and is_identifier_char(line[pos.*])) pos.* += 1;
    return line[begin..pos.*];
}

/// The name of a constant declared on `line` in a language that does
/// not declare a function as a constant (Zig, whose word for one is
/// `const`): `[export] const name =`. Null for anything else.
fn constant_name(line: []const u8, adapter: LanguageAdapter) ?[]const u8 {
    if (adapter.constant_keyword.len > 0) return null;
    var pos: usize = 0;
    var word = line_word(line, &pos);
    if (std.mem.eql(u8, word, adapter.export_keyword)) word = line_word(line, &pos);
    if (!std.mem.eql(u8, word, "const")) return null;
    const name = line_word(line, &pos);
    if (name.len == 0) return null;
    pos = space_skip(line, pos);
    if (pos == line.len) return null;
    if (line[pos] != '=' and line[pos] != ':') return null;
    return name;
}

/// The name a refused declaration line declares, as the refusal names
/// it. Empty when it names none (`not_function`).
fn refused_name(line: []const u8, adapter: LanguageAdapter) []const u8 {
    const declared = function_declared(line, adapter) catch
        return constant_name(line, adapter) orelse "";
    return declared.name;
}

/// A prefetch's header and body as its checks read them
/// (`prefetch_declared`, `prefetch_plan`): an arrow whose body is the
/// object it returns, `=> ({ ... })`, is read as that object's inside,
/// past its `{` and through its `}`, after a header that ends `=> (`.
/// Every other function, as it is.
pub const PrefetchReading = struct {
    header: []const u8,
    body: []const u8,
    /// The body is the inside of the object the arrow returns.
    literal: bool,
};

pub fn prefetch_reading(function: Function, content: []const u8) PrefetchReading {
    const as_written: PrefetchReading = .{
        .header = function.header.text(content),
        .body = function.body.text(content),
        .literal = false,
    };
    if (function.body_kind == .block) return as_written;
    const body = function.body.text(content);
    assert(body.len > 0);
    if (body[0] != '(') return as_written;
    const brace = blank_skip(content, function.body.start + 1);
    if (brace == content.len or content[brace] != '{') return as_written;
    const close = skip_balanced(content, brace, '{', '}') orelse return as_written;
    if (close > function.body.end) return as_written;
    return .{
        .header = content[function.header.start..brace],
        .body = content[brace + 1 .. close],
        .literal = true,
    };
}

// =====================================================================
// Directives: what may stand between an annotation and its function
// =====================================================================

pub const Directive = enum { match, query, live, param, timeout, failed, every };

/// The word a directive's comment begins with: `// match GET /a`.
pub fn directive_word(directive: Directive) []const u8 {
    return switch (directive) {
        .match => "match",
        .query => "query",
        .live => "live",
        .param => "@param",
        .timeout => "timeout",
        .failed => "failed",
        .every => "every",
    };
}

/// The directives a phase's annotation may have under it. Any other
/// comment there is refused (`comment_refused`).
pub fn phase_directives(phase: Phase) []const Directive {
    return switch (phase) {
        .translate => &.{ .match, .query, .live },
        .prefetch => &.{.param},
        .worker => &.{ .timeout, .failed },
        .cron => &.{.every},
        .execute, .render => &.{},
    };
}

/// The first word of a comment line, past its prefix: what names a
/// directive (`@param` with its `@`).
pub fn directive_first_word(line: []const u8, prefix: []const u8) []const u8 {
    const trimmed = std.mem.trimLeft(u8, line, " \t");
    assert(std.mem.startsWith(u8, trimmed, prefix));
    const rest = std.mem.trimLeft(u8, trimmed[prefix.len..], " \t");
    var end: usize = 0;
    if (end < rest.len and rest[end] == '@') end += 1;
    while (end < rest.len and is_identifier_char(rest[end])) end += 1;
    return rest[0..end];
}

// =====================================================================
// What the walk refuses, and what it says
// =====================================================================

/// A comment, at `comment_line`, between an annotation and its
/// function, that is none of the annotation's directives.
pub fn comment_refused(
    writer: anytype,
    path: []const u8,
    comment_line: u32,
    phase: Phase,
    operation: []const u8,
    annotation_line: u32,
) !void {
    assert(comment_line > annotation_line);
    try writer.print("error: {s}:{d}: a comment between [{s}] .{s} (line {d}) and its " ++
        "function. ", .{ path, comment_line, user_phase_name(phase), operation, annotation_line });
    const directives = phase_directives(phase);
    if (directives.len == 0) {
        try writer.print("Under [{s}] comes only its function", .{user_phase_name(phase)});
    } else {
        try writer.writeAll("Under an annotation come only its directives (");
        for (directives, 0..) |directive, index| {
            if (index > 0) try writer.writeAll(", ");
            try writer.print("`// {s}`", .{directive_word(directive)});
        }
        try writer.writeAll(") and then its function");
    }
    try writer.writeAll(": write the comment above the annotation\n");
}

/// An annotation with no function under it (the next annotation, or
/// the end of the file, follows it), of a phase that needs one.
pub fn missing_refused(
    writer: anytype,
    path: []const u8,
    line: u32,
    phase: Phase,
    operation: []const u8,
) !void {
    assert(phase != .cron and phase != .execute);
    try writer.print("error: {s}:{d}: [{s}] .{s} has no function under it. Only a " ++
        "request's [handle] may be written without one\n", .{
        path, line, user_phase_name(phase), operation,
    });
}

/// An annotation inside the function that `bound` binds.
pub fn nested_refused(
    writer: anytype,
    path: []const u8,
    line: u32,
    phase: Phase,
    operation: []const u8,
    bound: Annotation,
) !void {
    assert(line > bound.line);
    const function = bound.binding.function;
    try writer.print("error: {s}:{d}: [{s}] .{s} is inside the function `{s}` that [{s}] " ++
        ".{s} (line {d}) binds. An annotation is written above a function at the top " ++
        "level of its file\n", .{
        path,
        line,
        user_phase_name(phase),
        operation,
        function.name,
        user_phase_name(bound.phase),
        bound.operation,
        bound.line,
    });
}

/// A malformed directive: its word, and not the rest of it as the build
/// reads it.
pub fn directive_refused(
    writer: anytype,
    path: []const u8,
    line: u32,
    directive: Directive,
    phase: Phase,
    operation: []const u8,
) !void {
    try writer.print("error: {s}:{d}: `// {s}` under [{s}] .{s} is not written as the build " ++
        "reads it\n", .{
        path,
        line,
        directive_word(directive),
        user_phase_name(phase),
        operation,
    });
}

/// Why the declaration on `declaration` (its line) under the annotation
/// at `line` is not bound, and what to write instead.
pub fn refusal_print(
    writer: anytype,
    path: []const u8,
    line: u32,
    phase: Phase,
    operation: []const u8,
    refusal: Refusal,
    declaration: []const u8,
    adapter: LanguageAdapter,
) !void {
    try writer.print("error: {s}:{d}: [{s}] .{s} is above ", .{
        path, line, user_phase_name(phase), operation,
    });
    const name = refused_name(declaration, adapter);
    if (refusal != .not_function) assert(name.len > 0);
    switch (refusal) {
        .not_function => try writer.print("code that is not a function the build can name. " ++
            "Write the function on the first line under the annotation and its directives, " ++
            "as {s}\n", .{adapter.declaration_forms}),
        .not_exported => try writer.print("`{s}`, which is not exported: the build imports " ++
            "the function by its name. Write `{s}` before it\n", .{ name, adapter.export_keyword }),
        .type_parameters => try writer.print("`{s}`, which takes type parameters: a phase " ++
            "function is called by the framework with one type. Remove the type " ++
            "parameters\n", .{name}),
        .body_absent => try writer.print("a declaration of `{s}` that has no body (an " ++
            "overload signature). Write the annotation above the function that has the " ++
            "body\n", .{name}),
        .value_not_function => try writer.print("`{s}`, whose value is not a function " ++
            "written there. The build checks the function's body: write it as a function " ++
            "declaration or as an arrow function\n", .{name}),
        .arrow_unterminated => try writer.print("`{s}`, an arrow function with no `;` at its " ++
            "end: the build cannot tell where it stops. End it with `;`\n", .{name}),
        .arrow_nested => try writer.print("`{s}`, an arrow function that returns an arrow " ++
            "function or whose return type is a function type. Write it as a function " ++
            "declaration\n", .{name}),
        .return_type_braces => try writer.print("`{s}`, whose return type is written in " ++
            "braces. Name the type in a constant and return that\n", .{name}),
    }
}

// =====================================================================
// The phases an operation needs
// =====================================================================

/// What an operation is, by its annotations and the workers that name
/// it: a request is routed, read, written and rendered; a worker is one
/// function, run for a dispatch; a cron runs on its schedule, reads and
/// writes; a submitted operation is read and written for a worker's run
/// (the one the worker names, or its `// failed` one), which the
/// framework submits, and nothing routes or renders it.
pub const OperationKind = enum { request, worker, cron, submitted };

pub const PhaseNeed = enum {
    /// An annotation, and the function under it.
    function,
    /// An annotation, with a function under it or none (a request's
    /// `[handle]`: none when it has nothing to write).
    function_or_skipped,
    /// An annotation, which annotates no function (`[cron]`).
    annotation_only,
    /// No annotation.
    forbidden,
};

/// An operation with a `[cron]` is a cron; one with a `[worker]` (and
/// no `[cron]`) a worker. Any other is a request when it has a
/// `[route]`, and submitted when it has none and a worker names it
/// (`targets`). A request a worker names stays a request: it is routed
/// and rendered for its own requests, and also submitted for a run.
pub fn operation_kind(
    annotations: []const Annotation,
    targets: []const WorkerTarget,
    operation: []const u8,
) OperationKind {
    assert(operation.len > 0);
    var worker = false;
    var routed = false;
    for (annotations) |ann| {
        if (!std.mem.eql(u8, ann.operation, operation)) continue;
        switch (ann.phase) {
            .cron => return .cron,
            .worker => worker = true,
            .translate => routed = true,
            .prefetch, .execute, .render => {},
        }
    }
    if (worker) return .worker;
    if (routed) return .request;
    if (worker_target_find(targets, operation) != null) return .submitted;
    return .request;
}

/// The first of `targets` that names `operation`, as a call or as a
/// `// failed`: the worker an error about the operation names.
pub fn worker_target_find(targets: []const WorkerTarget, operation: []const u8) ?WorkerTarget {
    assert(operation.len > 0);
    for (targets) |target| {
        assert(target.worker.len > 0);
        if (std.mem.eql(u8, target.operation, operation)) return target;
    }
    return null;
}

/// What a phase of an operation of `kind` must be (`OperationKind`
/// says what each kind is).
pub fn phase_need(kind: OperationKind, phase: Phase) PhaseNeed {
    return switch (kind) {
        .request => switch (phase) {
            .translate, .prefetch, .render => .function,
            .execute => .function_or_skipped,
            .worker, .cron => .forbidden,
        },
        .worker => switch (phase) {
            .worker => .function,
            .translate, .prefetch, .execute, .render, .cron => .forbidden,
        },
        .cron => switch (phase) {
            .prefetch, .execute => .function,
            .cron => .annotation_only,
            .translate, .render, .worker => .forbidden,
        },
        .submitted => switch (phase) {
            .prefetch, .execute => .function,
            .translate, .render, .worker, .cron => .forbidden,
        },
    };
}

/// Every operation's phases against what its kind needs (`phase_need`):
/// each it may not have, each it must have and has not, a cron's or a
/// submitted operation's `[handle]` with no function, and a `[worker]`
/// in a Zig file. `targets` are the operations the workers name
/// (`worker_targets`), which make an operation with no route a
/// submitted one. Returns the errors found, each reported to `writer`.
/// Where a cron's phases are written, its language, and how many crons
/// there are is `cron_check`'s; what a worker may name is
/// `worker_targets_check`'s.
pub fn phases_check(
    writer: anytype,
    annotations: []const Annotation,
    targets: []const WorkerTarget,
) !u32 {
    var errors: u32 = 0;
    for (annotations, 0..) |ann, index| {
        if (ann.phase == .worker) {
            // Every annotation came through the walk, from a file an
            // adapter claims.
            const adapter = find_adapter(ann.file) orelse unreachable;
            if (adapter.runtime == .native) {
                try writer.print("error: {s}:{d}: [worker] .{s} is in a Zig file: workers " ++
                    "are written in TypeScript for now\n", .{ ann.file, ann.line, ann.operation });
                errors += 1;
            }
        }
        // Each operation once, at its first annotation.
        const checked = for (annotations[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.operation, ann.operation)) break true;
        } else false;
        if (checked) continue;
        errors += try operation_phases_check(writer, annotations, targets, ann.operation);
    }
    return errors;
}

fn operation_phases_check(
    writer: anytype,
    annotations: []const Annotation,
    targets: []const WorkerTarget,
    operation: []const u8,
) !u32 {
    const kind = operation_kind(annotations, targets, operation);
    var errors: u32 = 0;
    // What it may not have, in the order it is written.
    for (annotations) |ann| {
        if (!std.mem.eql(u8, ann.operation, operation)) continue;
        if (phase_need(kind, ann.phase) != .forbidden) continue;
        try forbidden_print(writer, kind, targets, ann);
        errors += 1;
    }
    // What it must have. A second of a phase is a duplicate handler
    // (`duplicate_check`): the first is the one checked.
    for (std.enums.values(Phase)) |phase| {
        const need = phase_need(kind, phase);
        if (need == .forbidden) continue;
        const found: ?Annotation = for (annotations) |ann| {
            if (ann.phase == phase and std.mem.eql(u8, ann.operation, operation)) break ann;
        } else null;
        if (found) |ann| {
            errors += try binding_need_check(writer, kind, need, ann);
        } else {
            try missing_print(writer, kind, annotations, targets, operation, phase);
            errors += 1;
        }
    }
    return errors;
}

fn forbidden_print(
    writer: anytype,
    kind: OperationKind,
    targets: []const WorkerTarget,
    ann: Annotation,
) !void {
    assert(phase_need(kind, ann.phase) == .forbidden);
    switch (kind) {
        // A request's forbidden phases make it a worker or a cron.
        .request => unreachable,
        .worker => {
            // A [cron] makes the operation a cron.
            assert(ann.phase != .cron);
            try writer.print("error: {s}:{d}: .{s} is a worker: it cannot have a [{s}]. A " ++
                "worker is one function: the operation it names has the [handle]\n", .{
                ann.file, ann.line, ann.operation, user_phase_name(ann.phase),
            });
        },
        .cron => try writer.print("error: {s}:{d}: .{s} is a cron: it cannot have a [{s}]. " ++
            "A cron has no request and no page: it has a [prefetch] and a [handle]\n", .{
            ann.file, ann.line, ann.operation, user_phase_name(ann.phase),
        }),
        .submitted => {
            // A [route] makes it a request, a [worker] a worker, a
            // [cron] a cron: what is left is its page.
            assert(ann.phase == .render);
            const target = worker_target_find(targets, ann.operation).?;
            try writer.print("error: {s}:{d}: .{s} is submitted by worker .{s} and has no " ++
                "address, so nothing renders it: it has a [prefetch] and a [handle]\n", .{
                ann.file, ann.line, ann.operation, target.worker,
            });
        },
    }
}

fn missing_print(
    writer: anytype,
    kind: OperationKind,
    annotations: []const Annotation,
    targets: []const WorkerTarget,
    operation: []const u8,
    phase: Phase,
) !void {
    assert(phase_need(kind, phase) != .forbidden);
    switch (kind) {
        .request => try writer.print("error: missing handler for [{s}] .{s}\n", .{
            user_phase_name(phase), operation,
        }),
        // What it needs is its [worker], which made it one.
        .worker => unreachable,
        .cron => {
            // Its [cron], which made it one, is there.
            const anchor = for (annotations) |ann| {
                if (ann.phase == .cron and std.mem.eql(u8, ann.operation, operation)) break ann;
            } else unreachable;
            try writer.print("error: {s}:{d}: cron .{s} missing [{s}] phase: a cron " ++
                "has a [prefetch] and a [handle]\n", .{
                anchor.file, anchor.line, operation, user_phase_name(phase),
            });
        },
        .submitted => {
            // Checked at its first annotation (`phases_check`), so it
            // has one.
            const anchor = for (annotations) |ann| {
                if (std.mem.eql(u8, ann.operation, operation)) break ann;
            } else unreachable;
            const target = worker_target_find(targets, operation).?;
            try writer.print("error: {s}:{d}: .{s} is submitted by worker .{s}, and has no " ++
                "[{s}]: an operation a worker submits has a [prefetch] and a [handle]\n", .{
                anchor.file, anchor.line, operation, target.worker, user_phase_name(phase),
            });
        },
    }
}

/// An annotation a phase needs, against what it binds: only a
/// request's `[handle]` may bind none.
fn binding_need_check(writer: anytype, kind: OperationKind, need: PhaseNeed, ann: Annotation) !u32 {
    switch (need) {
        .forbidden => unreachable,
        .annotation_only => {
            assert(ann.phase == .cron);
            assert(ann.binding == .none);
            return 0;
        },
        .function_or_skipped => {
            assert(ann.phase == .execute);
            assert(ann.binding != .none);
            return 0;
        },
        .function => switch (ann.binding) {
            .function => return 0,
            // Only a [cron] binds none, and its need is its own.
            .none => unreachable,
            .skipped => {
                // Only a [handle] is registered without a function.
                assert(ann.phase == .execute);
                const why: []const u8 = switch (kind) {
                    // A request's [handle] may be skipped; a worker has
                    // none.
                    .request, .worker => unreachable,
                    .cron => "a cron's [handle] is what the cron does, so it cannot be " ++
                        "skipped",
                    .submitted => "an operation a worker submits has a [handle] with a " ++
                        "function",
                };
                try writer.print("error: {s}:{d}: [handle] .{s} has no function under it: " ++
                    "{s}\n", .{ ann.file, ann.line, ann.operation, why });
                return 1;
            },
        },
    }
}

// =====================================================================
// What a worker may name
// =====================================================================

/// Every operation a worker names (`targets`: each `operation.x(` of
/// its body, and its `// failed`) against what the framework can submit
/// for a run of it: an operation of the scan, not a worker and not a
/// cron, not live (what is submitted writes, and a live page is a
/// read), with a `[handle]` that has a function (a submitted
/// operation's is `phases_check`'s; a request's is checked here), in
/// TypeScript (as its workers are). A worker's body does not name an
/// operation that is a worker's `// failed`: to fail, it throws. One
/// error per target, at its worker's annotation. Returns the errors
/// found, each reported to `writer`.
pub fn worker_targets_check(
    writer: anytype,
    annotations: []const Annotation,
    targets: []const WorkerTarget,
) !u32 {
    var errors: u32 = 0;
    for (targets) |target| {
        assert(target.worker.len > 0);
        assert(target.operation.len > 0);
        const worker = for (annotations) |ann| {
            if (ann.phase == .worker and std.mem.eql(u8, ann.operation, target.worker)) break ann;
        } else unreachable; // `worker_targets` read it from this [worker].
        const reason = worker_target_refusal(annotations, targets, target);
        const said = reason orelse continue;
        if (target.failure) {
            try writer.print("error: {s}:{d}: [worker] .{s} says `// failed .{s}`, and ", .{
                worker.file, worker.line, worker.operation, target.operation,
            });
        } else {
            try writer.print("error: {s}:{d}: [worker] .{s} calls operation.{s}, and ", .{
                worker.file, worker.line, worker.operation, target.operation,
            });
        }
        try said.print(writer, target.operation);
        errors += 1;
    }
    return errors;
}

/// Why the framework cannot submit `target.operation` for a run of
/// `target.worker`, or null when it can (`worker_targets_check`).
const WorkerTargetRefusal = union(enum) {
    absent,
    worker,
    cron,
    live,
    handle_skipped,
    native,
    /// A call that names a worker's `// failed` operation: that worker.
    failure_of: []const u8,

    fn print(refusal: WorkerTargetRefusal, writer: anytype, operation: []const u8) !void {
        switch (refusal) {
            .absent => try writer.print("no operation .{s} exists\n", .{operation}),
            .worker, .cron => try writer.print(".{s} is a {s}: a worker names an operation " ++
                "that has a [prefetch] and a [handle]\n", .{ operation, @tagName(refusal) }),
            .live => try writer.print("[route] .{s} is live: an operation a worker names " ++
                "writes, and a page sent again would run it again\n", .{operation}),
            .handle_skipped => try writer.print("[handle] .{s} has no function under it: an " ++
                "operation a worker names has a [handle] with a function\n", .{operation}),
            .native => try writer.print(".{s} is written in Zig: an operation a worker " ++
                "names is written in TypeScript, as workers are, for now\n", .{operation}),
            .failure_of => |failing| try writer.print(".{s} is what runs when [worker] .{s} " ++
                "fails. To fail, throw: the framework submits .{s}\n", .{
                operation, failing, operation,
            }),
        }
    }
};

fn worker_target_refusal(
    annotations: []const Annotation,
    targets: []const WorkerTarget,
    target: WorkerTarget,
) ?WorkerTargetRefusal {
    const operation = target.operation;
    const first = for (annotations) |ann| {
        if (std.mem.eql(u8, ann.operation, operation)) break ann;
    } else return .absent;
    switch (operation_kind(annotations, targets, operation)) {
        .worker => return .worker,
        .cron => return .cron,
        .submitted => {},
        .request => {
            // A target with no [route] is submitted, so a request one
            // has a [route]: its own requests may skip nothing it needs.
            for (annotations) |ann| {
                if (!std.mem.eql(u8, ann.operation, operation)) continue;
                if (ann.phase == .translate and ann.live) return .live;
                if (ann.phase == .execute and ann.binding == .skipped) return .handle_skipped;
            }
        },
    }
    // Every annotation came through the walk, from a file an adapter
    // claims; an operation's phases share a runtime (`scan`).
    const adapter = find_adapter(first.file) orelse unreachable;
    if (adapter.runtime == .native) return .native;
    if (target.failure) return null;
    for (targets) |other| {
        if (other.failure and std.mem.eql(u8, other.operation, operation)) {
            return .{ .failure_of = other.worker };
        }
    }
    return null;
}
