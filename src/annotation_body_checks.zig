//! The annotation scanner's checks that read a handler function's body
//! as code (`annotation_scanner.zig` reads the annotations; this file
//! reads what they annotate): the token reader they share
//! (`CodeTokenIterator`) and the body and header it is given
//! (`function_body`, `function_header`); a worker's `[handle]` against
//! the outcomes (`worker_outcome_check`) and every use of `worker`
//! (`worker_uses_check`); whether a `[handle]` may write
//! (`handle_may_write`); what a sidecar handler may not be or call
//! (`declaration_async`, `nondeterminism_check`); and what a sidecar's
//! `prefetch` may be (`prefetch_declared`). Its own file because the
//! scanner was near the 256 KiB a file may have (tidy, "tidy no large
//! blobs"). It takes from the scanner only the types of what it reads
//! (`Phase`, `Annotation`, `FileRecord`, `PrefetchQuery`), the body
//! reader of SQL (`SqlStringIterator`), the language adapters
//! (`find_adapter`) and a phase's name (`user_phase_name`).

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const scanner = @import("annotation_scanner.zig");
const Phase = scanner.Phase;
const Annotation = scanner.Annotation;
const FileRecord = scanner.FileRecord;
const PrefetchQuery = scanner.PrefetchQuery;
const SqlStringIterator = scanner.SqlStringIterator;
const find_adapter = scanner.find_adapter;
const user_phase_name = scanner.user_phase_name;

/// The values of `ctx.outcome`, as a completion handler is given them:
/// `protocol.WorkerOutcome`'s names, the same on the wire and in the
/// SDK.
pub const worker_outcomes = std.meta.fieldNames(protocol.WorkerOutcome);

/// A worker's `[handle]` (`handle`, its `body`) against the ways its
/// worker can end: it tests each value of `ctx.outcome` as a string
/// literal of its code (`body_tests_string`: a `case`, or a comparison),
/// and does not read `worker_failed`, the flag the outcome replaced.
/// Returns the errors found, each reported to `writer`.
///
/// Like `body_uses_identifier`, this proves the handler tests every
/// outcome, not that it does the right thing for each: a `switch` with
/// a `case` for each is what the guide shows. A literal returned as a
/// status (`return "failed"`) is not a test, and the error says so.
pub fn worker_outcome_check(
    writer: anytype,
    handle: Annotation,
    body: []const u8,
    line_comment: []const u8,
) !u32 {
    assert(handle.phase == .execute);
    assert(line_comment.len > 0);
    var errors: u32 = 0;
    if (body_uses_identifier(body, "worker_failed", line_comment)) {
        try writer.print("error: {s}:{d}: [handle] .{s} reads ctx.worker_failed, which is " ++
            "gone: switch on ctx.outcome, with a case for \"returned\", \"failed\" and " ++
            "\"no_answer\"\n", .{ handle.file, handle.line, handle.operation });
        errors += 1;
    }
    inline for (worker_outcomes) |outcome| {
        if (!body_tests_string(body, outcome, line_comment)) {
            const named = body_names_string(body, outcome, line_comment);
            const said: []const u8 = if (named)
                " (\"" ++ outcome ++ "\" appears, but not as a test of ctx.outcome: " ++
                    "a returned status is not a test of the outcome)"
            else
                "";
            try writer.print("error: {s}:{d}: [handle] .{s} does not handle the outcome " ++
                "\"" ++ outcome ++ "\"{s}: a worker's [handle] tests each value of " ++
                "ctx.outcome (\"returned\", \"failed\", \"no_answer\"), with " ++
                "case \"x\": or a comparison\n", .{
                handle.file, handle.line, handle.operation, said,
            });
            errors += 1;
        }
    }
    return errors;
}

/// True when `body` tests the string `value`, a literal of its code
/// (`body_names_string`'s rules), where it stands: `case "value":`, or a
/// comparison with `===`, `==`, `!==` or `!=` with it on either side
/// (`ctx.outcome === "value"`, `"value" !== ctx.outcome`), whitespace
/// between them allowed. A literal anywhere else (returned, an argument,
/// a value) tests nothing. Errs towards rejecting: an operator or `case`
/// whose line holds a comment opener before it is not counted, so a
/// comment cannot pass for a test.
pub fn body_tests_string(
    body: []const u8,
    value: []const u8,
    line_comment: []const u8,
) bool {
    assert(value.len > 0);
    assert(line_comment.len > 0);

    var tokens = CodeTokenIterator{ .body = body, .line_comment = line_comment, .strings = true };
    while (tokens.next()) |token| {
        if (!string_token_is(body, token, value)) continue;
        if (string_token_tested(body, token, line_comment)) return true;
    }
    return false;
}

/// The string literal `token` is closed, in single or double quotes,
/// and its text is `value` exactly.
fn string_token_is(body: []const u8, token: CodeTokenIterator.Token, value: []const u8) bool {
    assert(token.start < token.end);
    assert(token.end <= body.len);
    const quote = body[token.start];
    if (quote != '"' and quote != '\'') return false;
    // An unclosed string runs to the end of its line: no value.
    if (token.end - token.start < 2 or body[token.end - 1] != quote) return false;
    return std.mem.eql(u8, body[token.start + 1 .. token.end - 1], value);
}

/// The string literal `token` stands where it is tested: after `case`
/// and before `:`, or beside an equality operator.
fn string_token_tested(
    body: []const u8,
    token: CodeTokenIterator.Token,
    line_comment: []const u8,
) bool {
    assert(token.start < token.end);
    assert(token.end <= body.len);
    const whitespace = " \t\r\n";
    const after = std.mem.trimLeft(u8, body[token.end..], whitespace);
    if (std.mem.startsWith(u8, after, "==")) return true; // `==` and `===`.
    if (std.mem.startsWith(u8, after, "!=")) return true; // `!=` and `!==`.

    const before = std.mem.trimRight(u8, body[0..token.start], whitespace);
    // What precedes is code only when its line opens no comment before it.
    const line_start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |n| n + 1 else 0;
    const line = before[line_start..];
    if (std.mem.indexOf(u8, line, line_comment) != null) return false;
    if (std.mem.indexOf(u8, line, "/*") != null) return false;

    if (std.mem.endsWith(u8, before, "==")) return true; // `==`, `===`, `!==`.
    if (std.mem.endsWith(u8, before, "!=")) return true;
    if (!std.mem.endsWith(u8, before, "case")) return false;
    // `case` alone, not the tail of `lowercase` or a field `.case`.
    const keyword_start = before.len - "case".len;
    if (keyword_start > 0) {
        const previous = before[keyword_start - 1];
        if (is_identifier_char(previous) or previous == '.') return false;
    }
    return std.mem.startsWith(u8, after, ":");
}

/// True when `body` holds a string literal of code, in single or
/// double quotes, whose text is `value` exactly: not in a comment, not
/// a part of a longer string, and not in a template literal (which
/// can hold `${...}`, and so is not one value).
pub fn body_names_string(
    body: []const u8,
    value: []const u8,
    line_comment: []const u8,
) bool {
    assert(value.len > 0);
    for (value) |char| assert(char != '"' and char != '\'' and char != '\\');

    var tokens = CodeTokenIterator{ .body = body, .line_comment = line_comment, .strings = true };
    while (tokens.next()) |token| {
        if (string_token_is(body, token, value)) return true;
    }
    return false;
}

/// True when `identifier` appears in `body` as a whole token of code:
/// not in a comment, not in a string literal, and not as part of a
/// longer identifier (`worker_failed_count`).
///
/// What this proves is that the handler reads the name. It does not
/// prove the handler branches on it correctly; a text scanner that
/// serves every language cannot, and the type checker and the handler's
/// own tests do that. It only errs towards rejecting:
/// - Template literals (backticks) are skipped whole, so a name used
///   only inside `${...}` is not seen.
/// - A JS regex literal holding a quote is read as the start of a
///   string and may hide code after it on the same line.
/// Both produce a build error naming the handler, never a false pass.
pub fn body_uses_identifier(
    body: []const u8,
    identifier: []const u8,
    line_comment: []const u8,
) bool {
    assert(identifier.len > 0);
    for (identifier) |char| assert(is_identifier_char(char));

    var tokens = CodeTokenIterator{ .body = body, .line_comment = line_comment };
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, body[token.start..token.end], identifier)) return true;
    }
    return false;
}

/// The identifiers of a function body, in order: comments and string
/// literals are skipped. One pass, no nesting, so it is the same for
/// every handler language.
pub const CodeTokenIterator = struct {
    body: []const u8,
    line_comment: []const u8,
    pos: usize = 0,
    /// A template literal is skipped like any string, unless this is
    /// set: then it is returned whole, quotes included, for the one
    /// check that has to look inside (`worker_uses_check`).
    templates: bool = false,
    /// A string literal in single or double quotes is skipped, unless
    /// this is set: then it is returned whole, quotes included, for the
    /// check that reads its text (`body_names_string`).
    strings: bool = false,
    /// A template literal's text is skipped and its `${...}` parts are
    /// read as code, when this is set, for the check that refuses a
    /// call wherever code makes it (`NondeterminismIterator`). Not with
    /// `templates`, which returns the literal whole.
    template_parts: bool = false,
    /// While `template_parts`: whether `pos` is in a template's text,
    /// and the brace depth inside each `${...}` that is open, innermost
    /// last.
    template_text: bool = false,
    template_depths: [template_nesting_max]u32 = undefined,
    template_count: u8 = 0,
    /// Where a `${` opened past `template_nesting_max`: the iterator
    /// stops there, and the check that asked refuses the body.
    template_overflow: ?usize = null,

    const Token = struct { start: usize, end: usize };

    /// The most `${...}` parts open inside one another, each in a
    /// template of the part before. Handlers nest two or three (a page,
    /// a list in it, an attribute of an item); eight leaves room, and a
    /// body nested deeper is refused as not read, never passed.
    const template_nesting_max = 8;

    pub fn next(self: *CodeTokenIterator) ?Token {
        assert(self.line_comment.len > 0);
        if (self.template_parts) assert(!self.templates);
        const body = self.body;
        while (self.pos < body.len) {
            const pos_before = self.pos;
            defer assert(self.pos > pos_before);

            const rest = body[self.pos..];
            if (self.template_text) {
                if (!self.template_text_skip()) return null;
            } else if (self.template_parts and body[self.pos] == '`') {
                self.pos += 1;
                self.template_text = true;
            } else if (std.mem.startsWith(u8, rest, self.line_comment) or
                std.mem.startsWith(u8, rest, "\\\\"))
            {
                // Line comment, or a Zig multiline string line (two
                // backslashes): both run to the end of the line.
                self.pos = std.mem.indexOfScalarPos(u8, body, self.pos, '\n') orelse body.len;
            } else if (std.mem.startsWith(u8, rest, "/*")) {
                // An unclosed block comment hides the rest of the body.
                const close = std.mem.indexOfPos(u8, body, self.pos + 2, "*/") orelse {
                    self.pos = body.len;
                    return null;
                };
                self.pos = close + 2;
            } else if (body[self.pos] == '"' or body[self.pos] == '\'' or body[self.pos] == '`') {
                self.pos = skip_string_literal(body, self.pos);
                if (self.templates and body[pos_before] == '`') {
                    return .{ .start = pos_before, .end = self.pos };
                }
                if (self.strings and body[pos_before] != '`') {
                    return .{ .start = pos_before, .end = self.pos };
                }
            } else if (is_identifier_char(body[self.pos])) {
                while (self.pos < body.len and is_identifier_char(body[self.pos])) self.pos += 1;
                return .{ .start = pos_before, .end = self.pos };
            } else {
                if (self.template_parts) self.template_brace(body[self.pos]);
                self.pos += 1;
            }
        }
        return null;
    }

    /// Past a template's text, up to the `${` that opens a part (the
    /// part is then code) or past the closing backtick (the code around
    /// the template goes on). False when parts nest too deep to read.
    fn template_text_skip(self: *CodeTokenIterator) bool {
        assert(self.template_parts);
        assert(self.template_text);
        const body = self.body;
        while (self.pos < body.len) {
            if (body[self.pos] == '\\') {
                self.pos = @min(self.pos + 2, body.len); // The escaped character too.
            } else if (body[self.pos] == '`') {
                self.pos += 1;
                self.template_text = false;
                return true;
            } else if (std.mem.startsWith(u8, body[self.pos..], "${")) {
                if (self.template_count == template_nesting_max) {
                    self.template_overflow = self.pos;
                    self.pos = body.len;
                    return false;
                }
                self.template_depths[self.template_count] = 0;
                self.template_count += 1;
                self.pos += 2;
                self.template_text = false;
                return true;
            } else {
                self.pos += 1;
            }
        }
        return true; // An unclosed template runs to the end of the body.
    }

    /// A brace of code: in a `${...}` part, the one that closes the
    /// part returns to its template's text.
    fn template_brace(self: *CodeTokenIterator, char: u8) void {
        assert(!self.template_text);
        if (self.template_count == 0) return; // Code outside every template.
        const depth = &self.template_depths[self.template_count - 1];
        if (char == '{') depth.* += 1;
        if (char != '}') return;
        if (depth.* > 0) {
            depth.* -= 1;
        } else {
            self.template_count -= 1;
            self.template_text = true;
        }
    }
};

/// The workers a `[handle]` body dispatches: each `worker.<name>(`
/// that is code, in order.
///
/// What this finds is the call as it is written in every handler: the
/// SDK's `worker`, a dot, a name, a parenthesis. That is the only form
/// a dispatch can take: `worker_uses_check` refuses every other use of
/// the name in a sidecar's files, so what this iterator does not see
/// does not build.
pub const WorkerCallIterator = struct {
    tokens: CodeTokenIterator,

    pub fn next(self: *WorkerCallIterator) ?[]const u8 {
        const body = self.tokens.body;
        while (self.tokens.next()) |token| {
            assert(token.end <= body.len);
            if (!std.mem.eql(u8, body[token.start..token.end], "worker")) continue;
            // `ctx.worker`: a field of something else.
            if (token.start > 0 and body[token.start - 1] == '.') continue;
            if (token.end == body.len or body[token.end] != '.') continue;

            const name_start = token.end + 1;
            var name_end = name_start;
            while (name_end < body.len and is_identifier_char(body[name_end])) name_end += 1;
            if (name_end == name_start) continue;

            var after = name_end;
            while (after < body.len and (body[after] == ' ' or body[after] == '\t')) after += 1;
            if (after == body.len or body[after] != '(') continue;

            self.tokens.pos = name_end;
            return body[name_start..name_end];
        }
        return null;
    }
};

/// What one appearance of the name `worker` in a handler file is.
const WorkerUse = enum {
    /// `import { worker } from ...`: the SDK's primitive, by its name.
    import,
    /// `worker.<name>(` in the body of a `[handle]`.
    dispatch,
    /// Anywhere else: a helper, another phase, the top of the file.
    outside_handle,
    /// In a `[handle]`, but not as a call: given another name, passed
    /// on, stored, reached through something else.
    not_a_call,
    /// `worker.<name>(` inside a template literal, which no check
    /// reads.
    in_template,
};

/// Classifies every appearance of `worker` in a file of a sidecar
/// language, and reports each one that is not the SDK import or a
/// dispatch written in a `[handle]`. Returns the number reported.
///
/// This is what makes a dispatch something the build can see: the only
/// way to write one is `worker.<name>(...)` in the body of the
/// `[handle]` that makes it. A helper cannot dispatch, and neither can
/// a handle hand `worker` to one, because either would be a dispatch
/// with no `[handle]` and no checked target. The price is that the
/// name `worker` is taken in these files: a variable, a parameter or a
/// field of that name is refused too.
///
/// The files are the ones under the scanned directory. A module
/// outside it is not read; a dispatch from there is still only
/// possible while a handle runs (the SDK refuses any other), and the
/// server refuses a target that is not a worker.
pub fn worker_uses_check(file: FileRecord, annotations: []const Annotation, writer: anytype) !u32 {
    const adapter = find_adapter(file.path) orelse return 0;

    var errors: u32 = 0;
    var tokens = CodeTokenIterator{
        .body = file.content,
        .line_comment = adapter.comment_prefix,
        .templates = true,
    };
    var previous: []const u8 = "";
    while (tokens.next()) |token| {
        const text = file.content[token.start..token.end];
        defer previous = text;

        const use: WorkerUse = if (text[0] == '`') use: {
            if (!template_calls_worker(text)) continue;
            break :use .in_template;
        } else use: {
            if (!std.mem.eql(u8, text, "worker")) continue;
            break :use worker_use(file, annotations, token, previous);
        };
        const reason = switch (use) {
            .import, .dispatch => continue,
            .outside_handle => "is used outside the body of a [handle]: only a [handle] can " ++
                "dispatch, and it does so itself, as worker.<name>(id, body). A helper cannot",
            .not_a_call => "can only be called, as worker.<name>(id, body): it cannot be " ++
                "renamed, passed on, stored or reached through something else",
            .in_template => "is called inside a template literal, where the build does not " ++
                "read it: make the call a statement of its own",
        };
        try writer.print("error: {s}:{d}: `worker` {s}\n", .{
            file.path,
            line_of(file.content, token.start),
            reason,
        });
        errors += 1;
    }
    return errors;
}

fn worker_use(
    file: FileRecord,
    annotations: []const Annotation,
    token: CodeTokenIterator.Token,
    previous: []const u8,
) WorkerUse {
    const content = file.content;
    assert(std.mem.eql(u8, content[token.start..token.end], "worker"));

    // A Zig handler has no named import: it takes the project's
    // `worker` by that name, `const worker = t.worker;`.
    if (in_zig_worker_binding(content, token.start)) return .import;
    if (in_named_import(content, token.start)) {
        // `worker as w`, `w as worker`: the name stands for the SDK's
        // primitive and for nothing else.
        if (std.mem.eql(u8, previous, "as")) return .not_a_call;
        var rest = CodeTokenIterator{ .body = content, .line_comment = "//", .pos = token.end };
        const next = rest.next() orelse return .import;
        if (std.mem.eql(u8, content[next.start..next.end], "as")) return .not_a_call;
        return .import;
    }
    if (!in_handle_body(file, annotations, token.start)) return .outside_handle;

    if (token.start > 0 and content[token.start - 1] == '.') return .not_a_call;
    if (token.end == content.len or content[token.end] != '.') return .not_a_call;
    var pos = token.end + 1;
    const name_start = pos;
    while (pos < content.len and is_identifier_char(content[pos])) pos += 1;
    if (pos == name_start) return .not_a_call;
    while (pos < content.len and (content[pos] == ' ' or content[pos] == '\t')) pos += 1;
    if (pos == content.len or content[pos] != '(') return .not_a_call;
    return .dispatch;
}

/// Whether `at` is in a line that is `const worker = <path>.worker;`
/// and nothing else: the name bound to the thing of that name.
fn in_zig_worker_binding(content: []const u8, at: usize) bool {
    assert(at <= content.len);
    const line_start = if (std.mem.lastIndexOfScalar(u8, content[0..at], '\n')) |i| i + 1 else 0;
    const line_end = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
    const line = std.mem.trim(u8, content[line_start..line_end], " \t\r");
    const head = "const worker = ";
    const tail = ".worker;";
    if (!std.mem.startsWith(u8, line, head)) return false;
    if (!std.mem.endsWith(u8, line, tail)) return false;
    if (line.len <= head.len + tail.len) return false;
    for (line[head.len .. line.len - tail.len]) |char| {
        if (!is_identifier_char(char) and char != '.') return false;
    }
    return true;
}

/// Whether `at` is among the names of an `import { ... }`: nothing
/// stands between the last `import` and it but names, commas and the
/// opening brace.
fn in_named_import(content: []const u8, at: usize) bool {
    assert(at <= content.len);
    const before = content[0..at];
    const import_at = std.mem.lastIndexOf(u8, before, "import") orelse return false;
    if (import_at > 0 and is_identifier_char(before[import_at - 1])) return false;
    var braces: u32 = 0;
    for (before[import_at + "import".len ..]) |char| {
        if (char == '{') {
            braces += 1;
        } else if (!is_identifier_char(char) and
            char != ',' and char != ' ' and char != '\t' and char != '\n' and char != '\r')
        {
            return false;
        }
    }
    return braces == 1;
}

/// Whether `at` is in the body of one of this file's `[handle]`s.
fn in_handle_body(file: FileRecord, annotations: []const Annotation, at: usize) bool {
    assert(at < file.content.len);
    for (annotations) |ann| {
        if (ann.phase != .execute) continue;
        if (!ann.has_body) continue;
        if (!std.mem.eql(u8, ann.file, file.path)) continue;
        const body = SqlStringIterator.init(file.content, ann.line, '`').body;
        if (body.len == 0) continue;
        // The body is a part of the content: its place in it.
        const start = @intFromPtr(body.ptr) - @intFromPtr(file.content.ptr);
        assert(start + body.len <= file.content.len);
        if (at >= start and at < start + body.len) return true;
    }
    return false;
}

/// Whether a template literal holds `worker.<name>(`: text, so one
/// pass over it, with the same shape `WorkerCallIterator` finds in
/// code.
fn template_calls_worker(literal: []const u8) bool {
    assert(literal.len > 0);
    assert(literal[0] == '`');
    const needle = "worker.";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, literal, from, needle)) |at| {
        from = at + needle.len;
        if (is_identifier_char(literal[at - 1])) continue;
        var pos = from;
        while (pos < literal.len and is_identifier_char(literal[pos])) pos += 1;
        if (pos == from) continue;
        while (pos < literal.len and (literal[pos] == ' ' or literal[pos] == '\t')) pos += 1;
        if (pos < literal.len and literal[pos] == '(') return true;
    }
    return false;
}

/// The line `offset` is on, counted from 1.
fn line_of(content: []const u8, offset: usize) u32 {
    assert(offset <= content.len);
    return @intCast(1 + std.mem.count(u8, content[0..offset], "\n"));
}

/// The body of the function whose annotation is on `start_line`
/// (1-based): from past its `{` (`function_body_open`) to past the `}`
/// that closes it (`skip_balanced`, which steps over strings and
/// comments). Empty when there is no body; an unclosed body runs to
/// the end of the file. Every phase's body is read through here.
pub fn function_body(content: []const u8, start_line: u32) []const u8 {
    assert(start_line > 0);
    var pos: usize = 0;
    var line: u32 = 1;
    while (pos < content.len and line < start_line) : (pos += 1) {
        if (content[pos] == '\n') line += 1;
    }
    const brace_start = function_body_open(content, pos) orelse return "";
    assert(content[brace_start] == '{');
    const body_end = skip_balanced(content, brace_start, '{', '}') orelse content.len;
    assert(body_end > brace_start);
    return content[brace_start + 1 .. body_end];
}

/// Where the body of the function that follows `start` opens: the
/// position of its `{`.
///
/// Not the first brace. A signature has braces of its own (an object
/// type among the parameters, a destructured parameter, an object as
/// the return type), and so can a comment between the annotation and
/// the function. So: past the comment lines, past the parameter list,
/// and past each brace that opens a type, which is one that follows
/// `:`, `<`, `,`, `|`, `&`, `(` or `[`.
///
/// One pass over text, for every handler language, so it has limits: a
/// generic parameter list with a brace in it before the parameters, or
/// a Zig return type written out as a struct, is read as the body, as
/// every signature brace was before. What follows from a misread is
/// mostly a build error that names the handler (a check finds nothing
/// where it requires something). Not for a handle's statuses: read from
/// the type, a handle returns only `ok`, and its render is not checked.
fn function_body_open(content: []const u8, start: usize) ?usize {
    assert(start <= content.len);
    var pos = start;
    while (pos < content.len) {
        const line_end = std.mem.indexOfScalarPos(u8, content, pos, '\n') orelse content.len;
        const line = std.mem.trim(u8, content[pos..line_end], " \t\r");
        const skip = line.len == 0 or std.mem.startsWith(u8, line, "//") or line[0] == '#';
        if (!skip) break;
        pos = @min(line_end + 1, content.len);
    }

    const brace_first = std.mem.indexOfScalarPos(u8, content, pos, '{') orelse return null;
    const paren = std.mem.indexOfScalarPos(u8, content, pos, '(') orelse return brace_first;
    // No parameter list before the brace: not a function as we know
    // one. The first brace, as before.
    if (paren > brace_first) return brace_first;
    pos = skip_balanced(content, paren, '(', ')') orelse return null;

    while (std.mem.indexOfScalarPos(u8, content, pos, '{')) |brace| {
        const before = std.mem.trimRight(u8, content[pos..brace], " \t\r\n");
        // `=> ({`: an arrow whose body is the object it returns. The
        // body is that literal.
        if (arrow_returns_literal(content[start..brace])) return brace;
        const opens_type = before.len > 0 and
            std.mem.indexOfScalar(u8, ":<,|&([", before[before.len - 1]) != null;
        if (!opens_type) return brace;
        pos = skip_balanced(content, brace, '{', '}') orelse return null;
    }
    return null;
}

/// A header that ends `=> (`: the function is an arrow whose body is
/// the object literal that follows.
pub fn arrow_returns_literal(header: []const u8) bool {
    const trimmed = std.mem.trimRight(u8, header, " \t\r\n");
    if (trimmed.len == 0 or trimmed[trimmed.len - 1] != '(') return false;
    const before = std.mem.trimRight(u8, trimmed[0 .. trimmed.len - 1], " \t\r\n");
    return std.mem.endsWith(u8, before, "=>");
}

/// `start` is at `open`. Returns the position after the `close` that
/// matches it, or null if there is none. Brackets in string literals
/// and comments (`//` to the end of the line, `/* */`, and a Zig
/// multiline string line) are text, not brackets.
fn skip_balanced(content: []const u8, start: usize, open: u8, close: u8) ?usize {
    assert(start < content.len);
    assert(content[start] == open);
    assert(open != close);

    var depth: u32 = 0;
    var pos = start;
    while (pos < content.len) {
        const rest = content[pos..];
        if (std.mem.startsWith(u8, rest, "//") or std.mem.startsWith(u8, rest, "\\\\")) {
            pos = std.mem.indexOfScalarPos(u8, content, pos, '\n') orelse content.len;
        } else if (std.mem.startsWith(u8, rest, "/*")) {
            const end = std.mem.indexOfPos(u8, content, pos + 2, "*/") orelse return null;
            pos = end + 2;
        } else if (content[pos] == '"' or content[pos] == '\'' or content[pos] == '`') {
            pos = skip_string_literal(content, pos);
        } else {
            if (content[pos] == open) depth += 1;
            if (content[pos] == close) depth -= 1;
            pos += 1;
            if (depth == 0) return pos;
        }
    }
    return null;
}

/// True unless a `[handle]` body provably cannot write.
///
/// A handler writes through `db` and dispatches through `worker`, and
/// has no other way to do either, so a body that names neither cannot.
/// A revoke writes too (`tiger_web_revoked`, and a log entry): a body
/// that names `revoke` (TypeScript's `{ revoke: id }` and
/// `{ signIn: id, revoke: true }`, Zig's `.revoke`) or `revoke_sign_in`
/// (Zig's) may revoke. Without this a handle that only revokes is a
/// read, and the server refuses its revoke.
/// Naming one counts even when it is only passed to a helper: the
/// answer errs towards "writes", which costs a transaction and a WAL
/// entry. The other error would apply writes outside both, and the
/// server refuses those at run time.
///
/// Zig handlers take `db` whether they use it or not, and discard it
/// with `_ = db;`. That one statement does not count.
pub fn handle_may_write(body: []const u8, line_comment: []const u8) bool {
    var tokens = CodeTokenIterator{ .body = body, .line_comment = line_comment };
    while (tokens.next()) |token| {
        const name = body[token.start..token.end];
        if (std.mem.eql(u8, name, "worker")) return true;
        if (std.mem.eql(u8, name, "revoke")) return true;
        if (std.mem.eql(u8, name, "revoke_sign_in")) return true;
        if (!std.mem.eql(u8, name, "db")) continue;
        if (token_is_discarded(body, token)) continue;
        return true;
    }
    return false;
}

/// `_ = <token>;`
fn token_is_discarded(body: []const u8, token: CodeTokenIterator.Token) bool {
    assert(token.start < token.end);
    assert(token.end <= body.len);
    const before = std.mem.trimRight(u8, body[0..token.start], " \t");
    if (!std.mem.endsWith(u8, before, "=")) return false;
    const target = std.mem.trimRight(u8, before[0 .. before.len - 1], " \t");
    if (!std.mem.endsWith(u8, target, "_")) return false;
    // `_` alone, not the tail of `value_`.
    if (target.len > 1 and is_identifier_char(target[target.len - 2])) return false;
    const after = std.mem.trimLeft(u8, body[token.end..], " \t");
    return std.mem.startsWith(u8, after, ";");
}

/// Characters of an identifier in the handler languages. `$` is one in
/// JS; counting it everywhere only makes the token match stricter.
pub fn is_identifier_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '$';
}

/// `start` is at an opening quote. Returns the position after the
/// closing quote. A `"` or `'` string that reaches the end of its line
/// unclosed ends there, so one stray quote cannot hide the rest of the
/// body; a backtick string may span lines.
pub fn skip_string_literal(body: []const u8, start: usize) usize {
    assert(start < body.len);
    const quote = body[start];
    assert(quote == '"' or quote == '\'' or quote == '`');

    var pos = start + 1;
    while (pos < body.len) : (pos += 1) {
        if (body[pos] == '\\') {
            pos += 1; // The escaped character, whatever it is.
        } else if (body[pos] == quote) {
            return pos + 1;
        } else if (body[pos] == '\n' and quote != '`') {
            return pos;
        }
    }
    return body.len;
}

// =====================================================================
// What a sidecar handler's `route`, `handle` and `render` may be
//
// The sidecar calls each and takes what it returns when it returns: the
// id and body, the status and the writes, the page. An `async` one
// returns a promise, which is none of these, and what it does after
// its first `await` runs when the request has been answered: its
// writes are lost. So none of them is `async` or returns a promise.
// Work that waits belongs in a worker, which is `async`. The sidecar
// refuses what the build cannot see, when it loads the handlers or
// when a promise is returned (packages/ts/src/synchronous.ts).
// =====================================================================

/// Whether a function's declaration says it is `async` or returns a
/// promise. `header` is `function_header`'s, read up to an arrow
/// function's `=>`: an arrow whose body is an expression has no brace,
/// and its header runs on into the code that follows. A prefetch is
/// read the same way (`prefetch_declared`).
pub fn declaration_async(header: []const u8, line_comment: []const u8) bool {
    const declaration = header[0 .. std.mem.indexOf(u8, header, "=>") orelse header.len];
    if (body_uses_identifier(declaration, "async", line_comment)) return true;
    return body_uses_identifier(declaration, "Promise", line_comment);
}

pub fn synchronous_message(phase: Phase) []const u8 {
    return switch (phase) {
        .translate => "must not be async and returns no promise. It reads the request " ++
            "and returns the id and body at once: remove `async`",
        .execute => "must not be async and returns no promise. Its writes and status " ++
            "are taken when it returns, and what it does after an `await` is lost: " ++
            "remove `async`. Work that waits belongs in a worker",
        .render => "must not be async and returns no promise. The page is what it " ++
            "returns, when it returns: remove `async`",
        .prefetch, .worker, .cron => unreachable,
    };
}

// =====================================================================
// What a sidecar handler may not call
//
// A handler is a function of what it is given: the request, its rows,
// the operation's time (`now`) and randomness (`random`). Run again on
// the same operation (a stream's re-render, a replay of the log, a
// test), it gives the same answer. What reads the machine's clock,
// draws from an unseeded generator, reaches outside the server or runs
// after the handler has returned breaks that, so the build refuses each
// in the body of a route, prefetch, handle and render:
//
//     await                                   (wait)
//     Date.now(  new Date()  new Date  Date(  performance.now(   (time)
//     Math.random(  crypto.randomUUID(  crypto.getRandomValues(  (random)
//     fetch(                                  (outside)
//     setTimeout(  setInterval(  setImmediate(  queueMicrotask(   (wait)
//     .then(  new Promise                     (wait)
//
// A prefetch is not told about `await`, `.then(` and `new Promise` here:
// its own contract refuses them (`prefetch_declared`). A worker is exempt: it is `async` and is
// where the outside is reached.
//
// The reading is of code: comments, string literals and a template's
// text are not code, a template's `${...}` parts are. The parts of a
// form may have whitespace between them, and a global is a global only
// when no `.` precedes it (`order.fetch(` is a method). What it does not
// read: the body of a helper the handler calls, and state of the module
// (a counter at the top of the file); a regex literal holding `//` or a
// quote may hide what follows it on its line. A global reached another
// way (`globalThis.fetch(`, a renamed copy) is not seen.
// =====================================================================

pub const Nondeterministic = enum {
    @"await",
    date_now,
    date_new,
    date_call,
    performance_now,
    math_random,
    crypto_random_uuid,
    crypto_get_random_values,
    fetch,
    set_timeout,
    set_interval,
    set_immediate,
    queue_microtask,
    then,
    promise_new,
    /// Template parts nested past what the build reads.
    templates_deep,

    pub const Kind = enum { time, random, outside, wait, unread };

    pub fn kind(form: Nondeterministic) Kind {
        return switch (form) {
            .date_now, .date_new, .date_call, .performance_now => .time,
            .math_random, .crypto_random_uuid, .crypto_get_random_values => .random,
            .fetch => .outside,
            .@"await", .set_timeout, .set_interval, .set_immediate => .wait,
            .queue_microtask, .then, .promise_new => .wait,
            .templates_deep => .unread,
        };
    }

    pub fn text(form: Nondeterministic) []const u8 {
        return switch (form) {
            .@"await" => "`await`",
            .date_now => "`Date.now()`",
            .date_new => "`new Date()`",
            .date_call => "`Date()`",
            .performance_now => "`performance.now()`",
            .math_random => "`Math.random()`",
            .crypto_random_uuid => "`crypto.randomUUID()`",
            .crypto_get_random_values => "`crypto.getRandomValues()`",
            .fetch => "`fetch()`",
            .set_timeout => "`setTimeout()`",
            .set_interval => "`setInterval()`",
            .set_immediate => "`setImmediate()`",
            .queue_microtask => "`queueMicrotask()`",
            .then => "`.then()`",
            .promise_new => "`new Promise`",
            .templates_deep => std.fmt.comptimePrint(
                "template literals nested more than {d} deep",
                .{CodeTokenIterator.template_nesting_max},
            ),
        };
    }
};

/// A global called by its name: `object(` or `object.member(`. Order
/// matters only for `Date`: `Date.now(` is read before `Date(`.
const nondeterministic_calls = [_]struct {
    object: []const u8,
    member: ?[]const u8,
    form: Nondeterministic,
}{
    .{ .object = "Date", .member = "now", .form = .date_now },
    .{ .object = "Date", .member = null, .form = .date_call },
    .{ .object = "performance", .member = "now", .form = .performance_now },
    .{ .object = "Math", .member = "random", .form = .math_random },
    .{ .object = "crypto", .member = "randomUUID", .form = .crypto_random_uuid },
    .{ .object = "crypto", .member = "getRandomValues", .form = .crypto_get_random_values },
    .{ .object = "fetch", .member = null, .form = .fetch },
    .{ .object = "setTimeout", .member = null, .form = .set_timeout },
    .{ .object = "setInterval", .member = null, .form = .set_interval },
    .{ .object = "setImmediate", .member = null, .form = .set_immediate },
    .{ .object = "queueMicrotask", .member = null, .form = .queue_microtask },
};

/// Each form of `Nondeterministic` in a body, in order, with where it
/// starts in the body.
pub const NondeterminismIterator = struct {
    tokens: CodeTokenIterator,

    pub const Found = struct { pos: usize, form: Nondeterministic };

    pub fn init(body: []const u8, line_comment: []const u8) NondeterminismIterator {
        assert(line_comment.len > 0);
        return .{ .tokens = .{
            .body = body,
            .line_comment = line_comment,
            .template_parts = true,
        } };
    }

    pub fn next(self: *NondeterminismIterator) ?Found {
        const body = self.tokens.body;
        while (self.tokens.next()) |token| {
            assert(token.end <= body.len);
            if (nondeterministic_form(body, token)) |form| {
                return .{ .pos = token.start, .form = form };
            }
        }
        const overflow = self.tokens.template_overflow orelse return null;
        self.tokens.template_overflow = null;
        assert(self.tokens.pos == body.len);
        return .{ .pos = overflow, .form = .templates_deep };
    }
};

fn nondeterministic_form(body: []const u8, token: CodeTokenIterator.Token) ?Nondeterministic {
    assert(token.start < token.end);
    const word = body[token.start..token.end];
    if (code_member(body, token.start)) {
        if (std.mem.eql(u8, word, "then") and code_call_follows(body, token.end)) return .then;
        return null;
    }
    if (std.mem.eql(u8, word, "await")) return .@"await";
    if (std.mem.eql(u8, word, "new")) return nondeterministic_new(body, token.end);
    // `new Date(x)`: read at its `new`.
    if (code_word_precedes(body, token.start, "new")) return null;
    for (nondeterministic_calls) |call| {
        if (!std.mem.eql(u8, word, call.object)) continue;
        var end = token.end;
        if (call.member) |member| end = code_member_follows(body, end, member) orelse continue;
        if (code_call_follows(body, end)) return call.form;
    }
    return null;
}

/// `new Date` with no argument (`new Date()`, or no parentheses at
/// all), or `new Promise` in any form. `new Date(ctx.now)` is the
/// operation's time.
fn nondeterministic_new(body: []const u8, new_end: usize) ?Nondeterministic {
    assert(new_end <= body.len);
    const start = code_skip_whitespace(body, new_end);
    var end = start;
    while (end < body.len and is_identifier_char(body[end])) end += 1;
    const word = body[start..end];
    if (std.mem.eql(u8, word, "Promise")) return .promise_new;
    if (!std.mem.eql(u8, word, "Date")) return null;

    const open = code_skip_whitespace(body, end);
    if (open == body.len or body[open] != '(') return .date_new;
    const argument = code_skip_whitespace(body, open + 1);
    if (argument < body.len and body[argument] == ')') return .date_new;
    return null;
}

fn code_skip_whitespace(body: []const u8, start: usize) usize {
    var pos = start;
    while (pos < body.len and std.ascii.isWhitespace(body[pos])) pos += 1;
    return pos;
}

/// The identifier at `start` follows a `.` (`order.fetch`, `p?.then`),
/// not a spread (`...fetch`).
fn code_member(body: []const u8, start: usize) bool {
    var pos = start;
    while (pos > 0 and std.ascii.isWhitespace(body[pos - 1])) pos -= 1;
    if (pos == 0 or body[pos - 1] != '.') return false;
    return !(pos >= 3 and body[pos - 2] == '.' and body[pos - 3] == '.');
}

/// The identifier that ends just before `start`, whitespace between, is
/// `word`.
fn code_word_precedes(body: []const u8, start: usize, word: []const u8) bool {
    var end = start;
    while (end > 0 and std.ascii.isWhitespace(body[end - 1])) end -= 1;
    var begin = end;
    while (begin > 0 and is_identifier_char(body[begin - 1])) begin -= 1;
    return std.mem.eql(u8, body[begin..end], word);
}

/// `.member` follows `end`, whitespace allowed around the dot: the
/// position past the member.
fn code_member_follows(body: []const u8, end: usize, member: []const u8) ?usize {
    const dot = code_skip_whitespace(body, end);
    if (dot == body.len or body[dot] != '.') return null;
    const start = code_skip_whitespace(body, dot + 1);
    var member_end = start;
    while (member_end < body.len and is_identifier_char(body[member_end])) member_end += 1;
    if (!std.mem.eql(u8, body[start..member_end], member)) return null;
    return member_end;
}

fn code_call_follows(body: []const u8, end: usize) bool {
    const open = code_skip_whitespace(body, end);
    return open < body.len and body[open] == '(';
}

/// The forms of `Nondeterministic` in the bodies of a sidecar file's
/// route, prefetch, handle and render, one error each. A worker is
/// exempt; a prefetch's `await`, `.then(` and promise are refused by its
/// contract (`prefetch_declared`), not again here.
pub fn nondeterminism_check(
    file: FileRecord,
    annotations: []const Annotation,
    writer: anytype,
) !u32 {
    const adapter = find_adapter(file.path) orelse return 0;
    if (adapter.runtime != .sidecar) return 0;

    var errors: u32 = 0;
    for (annotations) |ann| {
        if (!ann.has_body) continue;
        if (!std.mem.eql(u8, ann.file, file.path)) continue;
        switch (ann.phase) {
            .translate, .prefetch, .execute, .render => {},
            .worker, .cron => continue,
        }

        const body = function_body(file.content, ann.line);
        if (body.len == 0) continue;
        const body_offset = @intFromPtr(body.ptr) - @intFromPtr(file.content.ptr);
        assert(body_offset + body.len <= file.content.len);
        var found = NondeterminismIterator.init(body, adapter.comment_prefix);
        while (found.next()) |use| {
            const prefetch_refuses = switch (use.form) {
                .@"await", .then, .promise_new => true,
                else => false,
            };
            if (ann.phase == .prefetch and prefetch_refuses) continue;
            try writer.print("error: {s}:{d}: [{s}] .{s} uses {s}, which {s}\n", .{
                file.path,
                line_of(file.content, body_offset + use.pos),
                user_phase_name(ann.phase),
                ann.operation,
                use.form.text(),
                nondeterministic_message(ann.phase, use.form),
            });
            errors += 1;
        }
    }
    return errors;
}

/// Why the form is refused and what to use instead, in the words of the
/// phase's own parameter: the end of "uses <form>, which ...".
pub fn nondeterministic_message(phase: Phase, form: Nondeterministic) []const u8 {
    assert(phase != .worker);
    assert(phase != .cron);
    return switch (form.kind()) {
        .time => switch (phase) {
            .translate => "reads the machine's clock: use `req.now`, the operation's time",
            .prefetch => "reads the machine's clock: use `msg.now`, the operation's time",
            else => "reads the machine's clock: use `ctx.now`, the operation's time",
        },
        .random => switch (phase) {
            .translate => "is not the operation's randomness: use `req.random`",
            .prefetch => "is not the operation's randomness: use `msg.random`",
            else => "is not the operation's randomness: use `ctx.random`",
        },
        .outside => "reaches outside the server: do it in a [worker]",
        .wait => "waits: work that waits belongs in a [worker]",
        .unread => "the build does not read: nest them less",
    };
}

// =====================================================================
// What a sidecar handler's `prefetch` may be
//
// A `prefetch` declares what to read; it reads nothing. `db.query`
// returns no rows there: the server runs the queries, and the rows are
// in `ctx.prefetched` when `handle` runs. So a prefetch is a plain
// function that returns its queries by name:
//
//     return { order: db.query("SELECT ...", msg.id) };
//
// It is not `async` and waits for nothing: an `await` on a query reads
// as "run this, then go on with its rows", which is not what happens
// (docs/internal/decision-multi-language-sidecar.md, "Prefetch
// declaration"). The names are returned in the order the queries are
// made, each once, so that the i-th name is the i-th query for the
// build, the server and the sidecar alike.
// =====================================================================

/// The most queries one prefetch may declare: the protocol's limit,
/// which the server and the SDK hold too (`protocol.queries_max` says
/// why 16). A prefetch the build reads with more is a build error.
pub const prefetch_declared_max = protocol.queries_max;

pub const PrefetchMode = @TypeOf(@as(PrefetchQuery, undefined).mode);

/// The name a prefetch returns a query under, and how the query reads.
pub const PrefetchKey = struct { key: []const u8, mode: PrefetchMode };

const PrefetchDeclared = struct {
    keys: [prefetch_declared_max]PrefetchKey = undefined,
    count: u8 = 0,
};

const PrefetchCallSite = struct { pos: usize, mode: PrefetchMode };

pub const PrefetchContractError = error{
    Async,
    Waits,
    ReturnsNoLiteral,
    ReturnsMore,
    ValueNotAQuery,
    QueryNotReturned,
    OrderDiffers,
    TooManyQueries,
};

pub fn prefetch_contract_message(err: PrefetchContractError) []const u8 {
    return switch (err) {
        error.Async => "must not be async and returns no promise. It declares what to " ++
            "read (`return { order: db.query(...) }`) and the server reads it: remove `async`",
        error.Waits => "must not wait (`await`, `async`, a promise, `.then`). db.query " ++
            "returns no rows here: it declares a query, and the rows are in " ++
            "ctx.prefetched when `handle` runs. Work that waits belongs in a worker",
        error.ReturnsNoLiteral => "must return its queries in an object literal: " ++
            "`return { order: db.query(...) }`",
        error.ReturnsMore => "must have one `return`",
        error.ValueNotAQuery => "returns something that is not one of its queries. Each " ++
            "value is `db.query(...)`, `db.queryAll(...)` or a name that was assigned one",
        error.QueryNotReturned => "makes a query it does not return. Every query is " ++
            "returned under a name",
        error.OrderDiffers => "must return its queries in the order it makes them, each once",
        error.TooManyQueries => std.fmt.comptimePrint(
            "declares more queries than one prefetch may ({d})",
            .{prefetch_declared_max},
        ),
    };
}

/// The names a prefetch returns its queries under, or how it departs
/// from what a prefetch may be. `header` is the source from the
/// annotation to the body's opening brace.
pub fn prefetch_declared(
    header: []const u8,
    body: []const u8,
    line_comment: []const u8,
) PrefetchContractError!PrefetchDeclared {
    if (declaration_async(header, line_comment)) return error.Async;
    for ([_][]const u8{ "await", "async", "Promise", "then" }) |waits| {
        if (body_uses_identifier(body, waits, line_comment)) return error.Waits;
    }

    var sites: [prefetch_declared_max]PrefetchCallSite = undefined;
    var sites_count: u8 = 0;
    var tokens = CodeTokenIterator{ .body = body, .line_comment = line_comment };
    while (tokens.next()) |token| {
        const site = prefetch_call_site(body, token.start) orelse continue;
        if (sites_count == prefetch_declared_max) return error.TooManyQueries;
        sites[sites_count] = site;
        sites_count += 1;
    }
    // Nothing to read: whatever it returns names no query.
    if (sites_count == 0) return .{};

    // An arrow that is the object it returns has no `return`: its
    // body is the literal's inside, up to and with its closing brace.
    var declared: PrefetchDeclared = .{};
    var pos = if (arrow_returns_literal(header))
        0
    else
        try prefetch_return_open(body, line_comment) + 1;
    while (true) {
        pos = skip_space_and_comments(body, pos, line_comment);
        if (pos >= body.len) return error.ReturnsNoLiteral;
        if (body[pos] == '}') break;

        const entry = try prefetch_return_entry(body, pos, line_comment);
        pos = entry.end;
        if (declared.count == sites_count) return error.OrderDiffers;
        const site = sites[declared.count];
        if (site.pos != entry.site_pos) return error.OrderDiffers;
        declared.keys[declared.count] = .{ .key = entry.key, .mode = site.mode };
        declared.count += 1;
    }
    if (declared.count < sites_count) return error.QueryNotReturned;
    assert(declared.count == sites_count);
    return declared;
}

/// The queries read for the server carry the names read for the
/// sidecar, in the same order.
pub fn prefetch_keys_agree(queries: []const PrefetchQuery, keys: []const PrefetchKey) bool {
    if (queries.len != keys.len) return false;
    for (queries, keys) |query, key| {
        if (query.mode != key.mode) return false;
        if (!std.mem.eql(u8, query.key, key.key)) return false;
    }
    return true;
}

/// A `db.query(` or `db.queryAll(` that starts at `pos`.
fn prefetch_call_site(body: []const u8, pos: usize) ?PrefetchCallSite {
    assert(pos <= body.len);
    const rest = body[pos..];
    if (pos > 0 and (is_identifier_char(body[pos - 1]) or body[pos - 1] == '.')) return null;
    if (std.mem.startsWith(u8, rest, "db.queryAll(")) return .{ .pos = pos, .mode = .query_all };
    if (std.mem.startsWith(u8, rest, "db.query(")) return .{ .pos = pos, .mode = .query };
    return null;
}

/// The opening brace of the object literal a prefetch returns.
fn prefetch_return_open(
    body: []const u8,
    line_comment: []const u8,
) error{ ReturnsNoLiteral, ReturnsMore }!usize {
    var return_end: ?usize = null;
    var tokens = CodeTokenIterator{ .body = body, .line_comment = line_comment };
    while (tokens.next()) |token| {
        if (!std.mem.eql(u8, body[token.start..token.end], "return")) continue;
        if (return_end != null) return error.ReturnsMore;
        return_end = token.end;
    }
    var pos = return_end orelse return error.ReturnsNoLiteral;
    while (true) {
        pos = skip_space_and_comments(body, pos, line_comment);
        if (pos < body.len and body[pos] == '(') pos += 1 else break;
    }
    if (pos >= body.len or body[pos] != '{') return error.ReturnsNoLiteral;
    return pos;
}

const PrefetchReturnEntry = struct {
    key: []const u8,
    /// Where the query it names is made.
    site_pos: usize,
    /// Past the entry and its comma.
    end: usize,
};

/// One `key: db.query(...)`, `key: name` or `key` of a returned literal,
/// at `start`.
fn prefetch_return_entry(
    body: []const u8,
    start: usize,
    line_comment: []const u8,
) error{ ReturnsNoLiteral, ValueNotAQuery }!PrefetchReturnEntry {
    assert(start < body.len);
    var pos = start;
    while (pos < body.len and is_identifier_char(body[pos])) pos += 1;
    if (pos == start) return error.ValueNotAQuery;
    const key = body[start..pos];

    var site_pos: usize = undefined;
    pos = skip_space_and_comments(body, pos, line_comment);
    if (pos < body.len and body[pos] == ':') {
        pos = skip_space_and_comments(body, pos + 1, line_comment);
        if (pos >= body.len) return error.ReturnsNoLiteral;
        if (prefetch_call_site(body, pos)) |site| {
            site_pos = site.pos;
            const paren = std.mem.indexOfScalarPos(u8, body, pos, '(').?;
            pos = skip_balanced(body, paren, '(', ')') orelse return error.ReturnsNoLiteral;
        } else {
            const name_start = pos;
            while (pos < body.len and is_identifier_char(body[pos])) pos += 1;
            if (pos == name_start) return error.ValueNotAQuery;
            site_pos = prefetch_assigned_site(body, body[name_start..pos], line_comment) orelse
                return error.ValueNotAQuery;
        }
    } else {
        site_pos = prefetch_assigned_site(body, key, line_comment) orelse
            return error.ValueNotAQuery;
    }

    pos = skip_space_and_comments(body, pos, line_comment);
    if (pos >= body.len) return error.ReturnsNoLiteral;
    if (body[pos] == ',') return .{ .key = key, .site_pos = site_pos, .end = pos + 1 };
    if (body[pos] == '}') return .{ .key = key, .site_pos = site_pos, .end = pos };
    return error.ValueNotAQuery;
}

/// Where `name = db.query(...)` makes the query a prefetch returns as
/// `name`.
fn prefetch_assigned_site(body: []const u8, name: []const u8, line_comment: []const u8) ?usize {
    assert(name.len > 0);
    var tokens = CodeTokenIterator{ .body = body, .line_comment = line_comment };
    while (tokens.next()) |token| {
        if (!std.mem.eql(u8, body[token.start..token.end], name)) continue;
        var pos = skip_space_and_comments(body, token.end, line_comment);
        if (pos + 1 >= body.len or body[pos] != '=' or body[pos + 1] == '=') continue;
        pos = skip_space_and_comments(body, pos + 1, line_comment);
        if (pos >= body.len) continue;
        if (prefetch_call_site(body, pos)) |site| return site.pos;
    }
    return null;
}

/// The first position at or after `start` that is neither whitespace
/// nor in a comment.
fn skip_space_and_comments(body: []const u8, start: usize, line_comment: []const u8) usize {
    assert(start <= body.len);
    assert(line_comment.len > 0);
    var pos = start;
    while (pos < body.len) {
        const rest = body[pos..];
        if (std.ascii.isWhitespace(body[pos])) {
            pos += 1;
        } else if (std.mem.startsWith(u8, rest, line_comment)) {
            pos = std.mem.indexOfScalarPos(u8, body, pos, '\n') orelse body.len;
        } else if (std.mem.startsWith(u8, rest, "/*")) {
            const close = std.mem.indexOfPos(u8, body, pos + 2, "*/") orelse return body.len;
            pos = close + 2;
        } else {
            break;
        }
    }
    return pos;
}

/// The source of a function from its annotation's line to the opening
/// brace of its body: its name, parameters and return type.
pub fn function_header(content: []const u8, start_line: u32) []const u8 {
    var pos: usize = 0;
    var line: u32 = 1;
    while (pos < content.len and line < start_line) : (pos += 1) {
        if (content[pos] == '\n') line += 1;
    }
    const brace = function_body_open(content, pos) orelse return content[pos..];
    assert(brace >= pos);
    return content[pos..brace];
}
