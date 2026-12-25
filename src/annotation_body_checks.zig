//! The annotation scanner's checks that read a handler function's body
//! as code (`annotation_scanner.zig` reads the annotations, and
//! `annotation_binding.zig` the function each binds; this file reads
//! that function's body and header): the token reader they share
//! (`CodeTokenIterator`); where the SDK's module may be named
//! (`sdk_imports_check`); every use of `worker` (`worker_uses_check`)
//! and of `action` (`operation_uses_check`), the names a body calls
//! either with (`PrimitiveCallIterator`), a worker's reads
//! (`worker_reads_check`) and the operations it names
//! (`worker_targets`); whether a `[handle]` may write
//! (`handle_may_write`); what a sidecar handler may not be or call
//! (`declaration_async`, `nondeterminism_check`); and what a sidecar's
//! `prefetch` may be (`prefetch_declared`) and what it names its
//! parameters (`prefetch_parameter_misnamed`). Its own file because the
//! scanner was near the 256 KiB a file may have (tidy, "tidy no large
//! blobs"). It takes from the scanner only the types of what it reads
//! (`Phase`, `Annotation`, `FileRecord`, `PrefetchQuery`,
//! `WorkerTarget`), the language adapters (`LanguageAdapter`,
//! `find_adapter`) and what a SELECT is (`sql_starts_with_select`).
//! What each check refuses is a diagnostic (`build_diagnostic.zig`).

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const scanner = @import("annotation_scanner.zig");
const Phase = scanner.Phase;
const Annotation = scanner.Annotation;
const FileRecord = scanner.FileRecord;
const LanguageAdapter = scanner.LanguageAdapter;
const PrefetchQuery = scanner.PrefetchQuery;
const find_adapter = scanner.find_adapter;
const diagnostic = @import("build_diagnostic.zig");
const sql = @import("annotation_sql.zig");
const Diagnostics = diagnostic.List;
const Span = diagnostic.Span;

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
    /// set: then it is returned whole, quotes included, for the checks
    /// that have to look inside (`worker_uses_check`,
    /// `operation_uses_check`).
    templates: bool = false,
    /// Every string literal is returned whole, quotes included, when
    /// this is set, for the check that reads the SDK's module where it
    /// is named (`sdk_imports_check`).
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
    /// The dots in a row in the code since the last token, comments and
    /// white space between them not counted: one makes the next word a
    /// member (`Token.member`).
    dots: u8 = 0,

    const Token = struct {
        start: usize,
        end: usize,
        /// A word after one dot in code, `<x>.<word>` or `<x>?.<word>`
        /// (white space, line breaks and comments may stand between):
        /// a field of something else, never the SDK's binding. A
        /// spread, `...<word>`, is the word itself. Read from the code
        /// and not from the text before the word, where a comment that
        /// ends in a full stop would make the next line's first word a
        /// member.
        member: bool = false,
    };

    /// The most `${...}` parts open inside one another, each in a
    /// template of the part before. Handlers nest two or three (a page,
    /// a list in it, an attribute of an item); eight leaves room, and a
    /// body nested deeper is refused as not read, never passed.
    const template_nesting_max = 8;

    pub fn next(self: *CodeTokenIterator) ?Token {
        assert(self.line_comment.len > 0);
        if (self.template_parts) assert(!self.templates and !self.strings);
        const body = self.body;
        while (self.pos < body.len) {
            const pos_before = self.pos;
            defer assert(self.pos > pos_before);

            const rest = body[self.pos..];
            if (self.template_text) {
                self.dots = 0;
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
                self.dots = 0;
                if (self.strings or (self.templates and body[pos_before] == '`')) {
                    return .{ .start = pos_before, .end = self.pos };
                }
            } else if (is_identifier_char(body[self.pos])) {
                while (self.pos < body.len and is_identifier_char(body[self.pos])) self.pos += 1;
                const member = self.dots == 1;
                self.dots = 0;
                return .{ .start = pos_before, .end = self.pos, .member = member };
            } else {
                const char = body[self.pos];
                if (char == '.') {
                    self.dots +|= 1;
                } else if (!std.ascii.isWhitespace(char)) {
                    self.dots = 0;
                }
                if (self.template_parts) self.template_brace(char);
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

/// The two primitives a handler names by calling them, `primitive.<name>(`:
/// `worker`, which a `[handle]` dispatches with, and `action`, which
/// a `[worker]` names the operation that records its run with.
pub const primitive_worker = "worker";
pub const primitive_operation = "action";
/// The name `primitive_operation` had before the rename at the edge: an
/// import of it from the SDK is refused with the new name
/// (`operation_renamed`).
pub const primitive_operation_before = "operation";

/// The names a body calls a primitive with (`primitive_worker` or
/// `primitive_operation`): each `<word>.<name>(` that is code, in order.
///
/// What this finds is the call as it is written in every handler: the
/// SDK's primitive, a dot, a name, a parenthesis. That is the only form
/// a call can take: the SDK is reached only through its named import
/// (`sdk_imports_check`), and `worker_uses_check` and
/// `operation_uses_check` refuse every other use of the bare word in a
/// sidecar's files, so what this iterator does not see does not build.
/// A member, `<x>.<word>`, is a field of something else
/// (`CodeTokenIterator.Token.member`).
pub const PrimitiveCallIterator = struct {
    tokens: CodeTokenIterator,
    word: []const u8,

    pub fn next(self: *PrimitiveCallIterator) ?[]const u8 {
        assert(self.word.len > 0);
        const body = self.tokens.body;
        while (self.tokens.next()) |token| {
            assert(token.end <= body.len);
            if (!std.mem.eql(u8, body[token.start..token.end], self.word)) continue;
            if (token.member) continue;
            const name = call_name(body, token.end) orelse continue;
            self.tokens.pos = token.end + 1 + name.len;
            assert(self.tokens.pos <= body.len);
            return name;
        }
        return null;
    }
};

/// The name of `.<name>(` at `end`, spaces or tabs allowed before the
/// parenthesis; null when what follows is not that.
fn call_name(content: []const u8, end: usize) ?[]const u8 {
    assert(end <= content.len);
    if (end == content.len or content[end] != '.') return null;
    const name_start = end + 1;
    var pos = name_start;
    while (pos < content.len and is_identifier_char(content[pos])) pos += 1;
    if (pos == name_start) return null;
    const name = content[name_start..pos];
    while (pos < content.len and (content[pos] == ' ' or content[pos] == '\t')) pos += 1;
    if (pos == content.len or content[pos] != '(') return null;
    return name;
}

/// Whether the word at `start` of a template literal's text is a member,
/// `<x>.<word>` or `<x>?.<word>` (spaces and line breaks may stand
/// before the word), read back from the word. Text holds no comment, so
/// the character before is the code's; in code a token says it
/// (`CodeTokenIterator.Token.member`).
fn text_member(content: []const u8, start: usize) bool {
    assert(start <= content.len);
    var pos = start;
    while (pos > 0 and std.ascii.isWhitespace(content[pos - 1])) pos -= 1;
    if (pos == 0 or content[pos - 1] != '.') return false;
    return pos < 2 or content[pos - 2] != '.';
}

/// What a check that reads a file's tokens in order has passed: the
/// token before the one it is at, and the last `import` and `export`
/// that are keywords (not a member, `x.import`).
const CodeSeen = struct {
    previous: ?CodeTokenIterator.Token = null,
    import: ?CodeTokenIterator.Token = null,
    @"export": ?CodeTokenIterator.Token = null,

    fn read(seen: *CodeSeen, content: []const u8, token: CodeTokenIterator.Token) void {
        assert(token.start < token.end);
        assert(token.end <= content.len);
        seen.previous = token;
        if (token.member) return;
        const text = content[token.start..token.end];
        if (std.mem.eql(u8, text, "import")) seen.import = token;
        if (std.mem.eql(u8, text, "export")) seen.@"export" = token;
    }

    fn previous_is(seen: CodeSeen, content: []const u8, word: []const u8) bool {
        const previous = seen.previous orelse return false;
        return std.mem.eql(u8, content[previous.start..previous.end], word);
    }
};

// =====================================================================
// The SDK's one door
//
// In a sidecar's files the SDK's module (`LanguageAdapter.sdk_specifier`,
// "tigerweb-node" for TypeScript) is reached only by a static named
// import: `import { worker, operation } from "tigerweb-node"`, or
// `import type { ... }`. So `worker` and `action` are the SDK's
// exactly where they are bare words, and a member, `<x>.worker`, is a
// field of something else (`failure.worker`). The two checks of the
// words (`worker_uses_check`, `operation_uses_check`) read a binding
// that way, and hold because of this one.
//
// What a token scanner cannot see is held by the run time, the other
// half of each pair: a module named by a string built at run time, or a
// file outside the scanned directory. There the SDK refuses an
// operation its worker's body does not name (`scope.operations.has` in
// `packages/ts/src/action.ts`) and a dispatch while no handle runs
// (`packages/ts/src/worker.ts`); the server refuses an operation a
// worker names that the build did not read (`App.worker_names`, in
// `named_take`), and a dispatch whose target is not a worker.
// =====================================================================

/// How a file reaches the SDK's module (`sdk_imports_check`).
pub const SdkImport = enum {
    /// `import { ... } from` or `import type { ... } from`: the door.
    named,
    /// `import * as sdk from`.
    namespace,
    /// `import sdk from`, `import sdk, { ... } from`.
    default,
    /// `require(...)`, `import sdk = require(...)`.
    require,
    /// `import(...)`: at run time.
    dynamic,
    /// `export ... from`: another module hands it on.
    reexport,
    /// The module's name, a slash and a path into it.
    subpath,
    /// Anything else: the name compared, held in a variable, logged.
    other,
};

/// Refuses each appearance of the SDK's module, as a string literal in
/// code, that is not the source of a static named import (`SdkImport`).
/// A file of a native language is not read: its handlers are given the
/// project's `worker` by name.
pub fn sdk_imports_check(diagnostics: *Diagnostics, file_index: u16, file: FileRecord) void {
    const adapter = find_adapter(file.path) orelse return;
    const specifier = adapter.sdk_specifier;
    if (specifier.len == 0) return;
    assert(adapter.runtime == .sidecar);
    const content = file.content;

    var tokens = CodeTokenIterator{
        .body = content,
        .line_comment = adapter.comment_prefix,
        .strings = true,
    };
    var seen: CodeSeen = .{};
    while (tokens.next()) |token| {
        defer seen.read(content, token);

        const text = content[token.start..token.end];
        if (text[0] != '"' and text[0] != '\'' and text[0] != '`') continue;
        const module = string_literal_text(text);
        const subpath = module.len > specifier.len and
            std.mem.startsWith(u8, module, specifier) and module[specifier.len] == '/';
        if (!subpath and !std.mem.eql(u8, module, specifier)) continue;

        const shape: SdkImport = if (subpath)
            .subpath
        else
            sdk_import_shape(content, adapter.comment_prefix, token, seen);
        if (shape == .named) continue;
        diagnostics.add(diagnostic.make(sdk_import_kind(shape), file_index, token_span(token), .{
            .annotation = null,
        }));
    }
}

pub fn sdk_import_kind(shape: SdkImport) diagnostic.Kind {
    return switch (shape) {
        .named => unreachable,
        .namespace => .sdk_imported_as_namespace,
        .default => .sdk_imported_by_default,
        .require => .sdk_required,
        .dynamic => .sdk_imported_at_run_time,
        .reexport => .sdk_exported_again,
        .subpath => .sdk_path_imported,
        .other => .sdk_named_outside_import,
    };
}

fn token_span(token: CodeTokenIterator.Token) Span {
    assert(token.start < token.end);
    return .{ .start = @intCast(token.start), .end = @intCast(token.end) };
}

/// What a string literal holds between its quotes; an unclosed one runs
/// to its end.
fn string_literal_text(literal: []const u8) []const u8 {
    assert(literal.len > 0);
    const quote = literal[0];
    assert(quote == '"' or quote == '\'' or quote == '`');
    if (literal.len >= 2 and literal[literal.len - 1] == quote) {
        return literal[1 .. literal.len - 1];
    }
    return literal[1..];
}

/// The statement the SDK's module at `source` is the source of, read
/// from the code before it.
fn sdk_import_shape(
    content: []const u8,
    line_comment: []const u8,
    source: CodeTokenIterator.Token,
    seen: CodeSeen,
) SdkImport {
    const previous = seen.previous orelse return .other;
    const gap_end = skip_space_and_comments(content, previous.end, line_comment);
    if (gap_end == source.start and seen.previous_is(content, "from")) {
        // `... from "<module>"`: the statement the last `import` or
        // `export` starts.
        if (seen.@"export") |exported| {
            if (seen.import == null or exported.start > seen.import.?.start) return .reexport;
        }
        const import = seen.import orelse return .other;
        if (named_import(content, import.end, line_comment)) |named| {
            if (named.source_start == source.start) return .named;
        }
        var pos = skip_space_and_comments(content, import.end, line_comment);
        if (word_at(content, pos, "type")) {
            pos = skip_space_and_comments(content, pos + "type".len, line_comment);
        }
        if (pos < content.len and content[pos] == '*') return .namespace;
        if (pos < content.len and is_identifier_char(content[pos])) return .default;
        return .other;
    }
    // `require("<module>")`, `import("<module>")`.
    if (gap_end < content.len and content[gap_end] == '(' and
        skip_space_and_comments(content, gap_end + 1, line_comment) == source.start)
    {
        if (seen.previous_is(content, "require")) return .require;
        if (seen.previous_is(content, "import")) return .dynamic;
    }
    return .other;
}

/// An `import { ... } from "<module>"` or `import type { ... } from`:
/// where its names are, between the braces, and its module.
const NamedImport = struct {
    /// Past the `{`.
    names_start: usize,
    /// At the `}`.
    names_end: usize,
    /// At the module's opening quote.
    source_start: usize,
    source: []const u8,
};

/// The named import whose `import` keyword ends at `after_import`, or
/// null when what follows the keyword is not one: names and commas
/// (`as` and `type` are names here) in one pair of braces, then `from`
/// and one string literal. Comments may stand between any two of them.
fn named_import(
    content: []const u8,
    after_import: usize,
    line_comment: []const u8,
) ?NamedImport {
    assert(after_import <= content.len);
    var pos = skip_space_and_comments(content, after_import, line_comment);
    if (word_at(content, pos, "type")) {
        pos = skip_space_and_comments(content, pos + "type".len, line_comment);
    }
    if (pos == content.len or content[pos] != '{') return null;
    const names_start = pos + 1;
    pos = names_start;
    while (true) {
        pos = skip_space_and_comments(content, pos, line_comment);
        if (pos == content.len) return null;
        if (content[pos] == '}') break;
        if (content[pos] == ',') {
            pos += 1;
        } else if (is_identifier_char(content[pos])) {
            while (pos < content.len and is_identifier_char(content[pos])) pos += 1;
        } else {
            return null;
        }
    }
    const names_end = pos;
    pos = skip_space_and_comments(content, names_end + 1, line_comment);
    if (!word_at(content, pos, "from")) return null;
    pos = skip_space_and_comments(content, pos + "from".len, line_comment);
    if (pos == content.len or (content[pos] != '"' and content[pos] != '\'')) return null;
    const source_end = skip_string_literal(content, pos);
    // An unclosed string runs to the end of its line.
    if (source_end - pos < 2 or content[source_end - 1] != content[pos]) return null;
    return .{
        .names_start = names_start,
        .names_end = names_end,
        .source_start = pos,
        .source = content[pos + 1 .. source_end - 1],
    };
}

/// Whether `word` is at `pos`, whole: not the start of a longer name.
fn word_at(content: []const u8, pos: usize, word: []const u8) bool {
    assert(pos <= content.len);
    assert(word.len > 0);
    if (!std.mem.startsWith(u8, content[pos..], word)) return false;
    const end = pos + word.len;
    return end == content.len or !is_identifier_char(content[end]);
}

/// What one appearance of a primitive's word in a handler file is.
const PrimitiveUse = enum {
    /// `import { worker } from` the SDK: its primitive, by its name.
    import,
    /// Among the names an import takes from another module.
    import_other,
    /// `<word>.<name>(` in the body of the phase that calls it.
    call,
    /// Anywhere else: a helper, another phase, the top of the file.
    outside_phase,
    /// In the phase, but not as a call: given another name, passed
    /// on, stored, reached through something else.
    not_a_call,
    /// `<word>[`: the name computed, not written out.
    indexed,
    /// `<word>.<name>(` inside a template literal, which no check
    /// reads.
    in_template,
};

/// Classifies every appearance of `worker` in a file of a handler
/// language, and reports each one that is not the SDK import or a
/// dispatch written in a `[handle]`. Returns the number reported.
///
/// This is what makes a dispatch something the build can see: the only
/// way to write one is `worker.<name>(...)` in the body of the
/// `[handle]` that makes it. A helper cannot dispatch, and neither can
/// a handle hand `worker` to one, because either would be a dispatch
/// with no `[handle]` and no checked target. The price is that the
/// name `worker` is taken in these files: a variable, a parameter or an
/// object's key of that name is refused too. A member, `failure.worker`, is
/// something else's (`sdk_imports_check`): the SDK's `worker` is never
/// one, because its module is imported only by name. In Zig the
/// project's `worker` is bound from a member, `const worker =
/// t.worker;`, so there every other member is refused.
///
/// The files are the ones under the scanned directory. What this
/// cannot see is held at run time, as "The SDK's one door" says: the
/// SDK refuses a dispatch while no handle runs, and the server refuses
/// a dispatch whose target is not a worker.
pub fn worker_uses_check(
    diagnostics: *Diagnostics,
    file_index: u16,
    file: FileRecord,
    annotations: []const Annotation,
) void {
    const adapter = find_adapter(file.path) orelse return;
    const content = file.content;

    var tokens = CodeTokenIterator{
        .body = content,
        .line_comment = adapter.comment_prefix,
        .templates = true,
    };
    var seen: CodeSeen = .{};
    while (tokens.next()) |token| {
        defer seen.read(content, token);

        const text = content[token.start..token.end];
        const use: PrimitiveUse = if (text[0] == '`') use: {
            if (!template_calls(text, primitive_worker)) continue;
            break :use .in_template;
        } else use: {
            if (!std.mem.eql(u8, text, primitive_worker)) continue;
            const imports = adapter.sdk_specifier.len > 0;
            if (imports and token.member) continue;
            break :use worker_use(file, annotations, adapter, token, seen);
        };
        const kind: diagnostic.Kind = switch (use) {
            .import, .call => continue,
            .import_other => .name_imported_from_other_module,
            .outside_phase => .worker_used_outside_handle,
            .not_a_call, .indexed => .worker_not_called,
            .in_template => .worker_call_in_template,
        };
        diagnostics.add(diagnostic.make(kind, file_index, token_span(token), .{
            .annotation = annotation_around(file, annotations, token.start),
            .name = if (use == .import_other) primitive_worker else "",
        }));
    }
}

fn worker_use(
    file: FileRecord,
    annotations: []const Annotation,
    adapter: LanguageAdapter,
    token: CodeTokenIterator.Token,
    seen: CodeSeen,
) PrimitiveUse {
    const content = file.content;
    assert(std.mem.eql(u8, content[token.start..token.end], primitive_worker));

    if (adapter.sdk_specifier.len == 0) {
        // A Zig handler has no named import: it takes the project's
        // `worker` by that name, `const worker = t.worker;`.
        if (in_zig_worker_binding(content, token.start)) return .import;
    } else {
        assert(!token.member);
        if (import_names_use(content, adapter, token, seen)) |use| return use;
    }
    if (!in_phase_body(file, annotations, .execute, token.start)) return .outside_phase;

    if (token.member) return .not_a_call;
    if (call_name(content, token.end) == null) return .not_a_call;
    return .call;
}

/// The use of a primitive's word that is among the names of an
/// `import { ... } from "<module>"`: the SDK's primitive, unless it is
/// renamed there (`worker as w`, `w as worker`), where the name stands
/// for the SDK's primitive and for nothing else; or another module's
/// name. Null when the word is not among an import's names.
fn import_names_use(
    content: []const u8,
    adapter: LanguageAdapter,
    token: CodeTokenIterator.Token,
    seen: CodeSeen,
) ?PrimitiveUse {
    assert(token.start < token.end);
    assert(token.end <= content.len);
    assert(adapter.sdk_specifier.len > 0);
    const import = seen.import orelse return null;
    const named = named_import(content, import.end, adapter.comment_prefix) orelse return null;
    if (token.start < named.names_start or token.end > named.names_end) return null;

    if (!std.mem.eql(u8, named.source, adapter.sdk_specifier)) return .import_other;
    if (seen.previous_is(content, "as")) return .not_a_call;
    var rest = CodeTokenIterator{
        .body = content,
        .line_comment = adapter.comment_prefix,
        .pos = token.end,
    };
    const next = rest.next() orelse return .import;
    if (std.mem.eql(u8, content[next.start..next.end], "as")) return .not_a_call;
    return .import;
}

/// Classifies every appearance of `action` in a file of a sidecar
/// language, and reports each one that is not the SDK import or a call
/// `action.<name>(` written in the body of a `[worker]`. Returns the
/// number reported.
///
/// This is what makes the operation a worker names something the build
/// can see (`worker_targets`), as `worker_uses_check` does for a
/// dispatch: a helper cannot name one, a worker cannot hand `action`
/// on, and `action["x"]` is not a name written out. A member,
/// `ctx.operation`, is something else's (`sdk_imports_check`); a string
/// is not code. Any other bare `action`, a variable or a parameter
/// of that name included, is refused: the name is taken in these files,
/// as `worker` is. A Zig file is not read: workers are written in
/// TypeScript (`phases_check`).
///
/// What this cannot see is held at run time, as "The SDK's one door"
/// says: the SDK refuses an operation the worker's body does not name
/// (`scope.operations.has`), and the server one the build did not read
/// (`App.worker_names`, in `named_take`).
pub fn operation_uses_check(
    diagnostics: *Diagnostics,
    file_index: u16,
    file: FileRecord,
    annotations: []const Annotation,
) void {
    const adapter = find_adapter(file.path) orelse return;
    if (adapter.runtime != .sidecar) return;
    const content = file.content;

    var tokens = CodeTokenIterator{
        .body = content,
        .line_comment = adapter.comment_prefix,
        .templates = true,
    };
    var seen: CodeSeen = .{};
    while (tokens.next()) |token| {
        defer seen.read(content, token);

        const text = content[token.start..token.end];
        const use: PrimitiveUse = if (text[0] == '`') use: {
            // A call in a `${}` is code, and runs on the server where
            // the template is made, wherever that is.
            if (template_hole_calls(text, primitive_operation)) break :use .in_template;
            // The template's own text names the call. In a worker's
            // body the build cannot tell what the text is for; anywhere
            // else it is a page's, whose script and handlers call the
            // browser's `action` (`client_build.zig` reads those).
            if (!template_calls(text, primitive_operation)) continue;
            if (!in_phase_body(file, annotations, .worker, token.start)) continue;
            break :use .in_template;
        } else use: {
            if (!token.member and std.mem.eql(u8, text, primitive_operation_before)) {
                // The SDK's name before the owner's rename at the edge
                // (docs/internal/decision-action-at-the-edge.md): an
                // import of it from the SDK is a worker written against
                // the old name, which the SDK no longer exports.
                const imported = import_names_use(content, adapter, token, seen) orelse continue;
                if (imported == .import_other) continue;
                const span = token_span(token);
                diagnostics.add(diagnostic.make(.operation_renamed, file_index, span, .{
                    .annotation = annotation_around(file, annotations, token.start),
                }));
                continue;
            }
            if (!std.mem.eql(u8, text, primitive_operation)) continue;
            if (token.member) continue;
            break :use operation_use(file, annotations, adapter, token, seen);
        };
        const kind: diagnostic.Kind = switch (use) {
            .import, .call => continue,
            .import_other => .name_imported_from_other_module,
            .outside_phase => .action_used_outside_worker,
            .not_a_call => .action_not_called,
            .indexed => .action_indexed,
            .in_template => .action_call_in_template,
        };
        diagnostics.add(diagnostic.make(kind, file_index, token_span(token), .{
            .annotation = annotation_around(file, annotations, token.start),
            .name = if (use == .import_other) primitive_operation else "",
        }));
    }
}

fn operation_use(
    file: FileRecord,
    annotations: []const Annotation,
    adapter: LanguageAdapter,
    token: CodeTokenIterator.Token,
    seen: CodeSeen,
) PrimitiveUse {
    const content = file.content;
    assert(std.mem.eql(u8, content[token.start..token.end], primitive_operation));
    assert(!token.member);

    if (import_names_use(content, adapter, token, seen)) |use| return use;
    var after = token.end;
    while (after < content.len and (content[after] == ' ' or content[after] == '\t')) after += 1;
    if (after < content.len and content[after] == '[') return .indexed;
    if (!in_phase_body(file, annotations, .worker, token.start)) return .outside_phase;
    if (call_name(content, token.end) == null) return .not_a_call;
    return .call;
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

/// Whether `at` is in the body of one of this file's annotations of
/// `phase` (a `[handle]` for `worker`, a `[worker]` for `action`).
fn in_phase_body(file: FileRecord, annotations: []const Annotation, phase: Phase, at: usize) bool {
    assert(at < file.content.len);
    assert(phase == .execute or phase == .worker);
    for (annotations) |ann| {
        if (ann.phase != phase) continue;
        const body = switch (ann.binding) {
            .function => |function| function.body,
            .none, .skipped, .refused => continue,
        };
        if (!std.mem.eql(u8, ann.file, file.path)) continue;
        assert(body.end <= file.content.len);
        if (at >= body.start and at < body.end) return true;
    }
    return false;
}

/// Whether a template literal holds `<word>.<name>(`: text, so one pass
/// over it, with the same shape `PrimitiveCallIterator` finds in code.
fn template_calls(literal: []const u8, word: []const u8) bool {
    assert(literal.len > 0);
    assert(literal[0] == '`');
    assert(word.len > 0);
    var from: usize = 1;
    while (std.mem.indexOfPos(u8, literal, from, word)) |at| {
        from = at + word.len;
        if (is_identifier_char(literal[at - 1]) or text_member(literal, at)) continue;
        if (call_name(literal, from) != null) return true;
    }
    return false;
}

/// Whether a template literal calls `<word>.<name>(` in the code of a
/// `${}`, at any depth: its own text is passed over, and so are the
/// strings and comments of the code.
fn template_hole_calls(literal: []const u8, word: []const u8) bool {
    assert(literal.len > 0);
    assert(literal[0] == '`');
    assert(word.len > 0);
    var found = false;
    _ = template_scan(literal, 0, word, &found, 0);
    return found;
}

/// The most templates in holes of templates that are read; the code of
/// a deeper one is not, as `client_literals.zig` refuses it.
const template_depth_max = 16;

/// From the backtick at `start`, past the template's closing backtick
/// (or to the text's end).
fn template_scan(text: []const u8, start: usize, word: []const u8, found: *bool, depth: u32) usize {
    assert(text[start] == '`');
    var at = start + 1;
    while (at < text.len) {
        if (text[at] == '\\') {
            at += 2;
        } else if (text[at] == '`') {
            return at + 1;
        } else if (text[at] == '$' and at + 1 < text.len and text[at + 1] == '{') {
            at = hole_scan(text, at + 2, word, found, depth);
        } else {
            at += 1;
        }
    }
    return text.len;
}

/// The code of a hole, from past its `${`: past its `}`.
fn hole_scan(text: []const u8, start: usize, word: []const u8, found: *bool, depth: u32) usize {
    var braces: u32 = 0;
    var at = start;
    while (at < text.len) {
        const char = text[at];
        if (char == '"' or char == '\'') {
            at = skip_string_literal(text, at);
        } else if (char == '`') {
            if (depth == template_depth_max) return text.len;
            at = template_scan(text, at, word, found, depth + 1);
        } else if (char == '/' and at + 1 < text.len and text[at + 1] == '/') {
            at = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
        } else if (char == '/' and at + 1 < text.len and text[at + 1] == '*') {
            at = if (std.mem.indexOfPos(u8, text, at + 2, "*/")) |end| end + 2 else text.len;
        } else if (char == '{') {
            braces += 1;
            at += 1;
        } else if (char == '}') {
            if (braces == 0) return at + 1;
            braces -= 1;
            at += 1;
        } else if (std.mem.startsWith(u8, text[at..], word)) {
            const end = at + word.len;
            const whole = !is_identifier_char(text[at - 1]) and !text_member(text, at) and
                (end == text.len or !is_identifier_char(text[end]));
            if (whole and call_name(text, end) != null) found.* = true;
            at = end;
        } else {
            at += 1;
        }
    }
    return text.len;
}

/// The line `offset` is on, counted from 1.
/// The annotation whose function in `file` holds `at`: what a
/// diagnostic there is under. Null at the top of the file, or in a
/// helper.
fn annotation_around(file: FileRecord, annotations: []const Annotation, at: usize) ?Span {
    assert(at < file.content.len);
    for (annotations) |ann| {
        const declaration = switch (ann.binding) {
            .function => |function| function.declaration,
            .none, .skipped, .refused => continue,
        };
        if (!std.mem.eql(u8, ann.file, file.path)) continue;
        assert(declaration.end <= file.content.len);
        if (at >= declaration.start and at < declaration.end) return ann.span;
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
pub fn skip_balanced(content: []const u8, start: usize, open: u8, close: u8) ?usize {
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
    return handle_write_word(body, line_comment) != null;
}

/// The first word of `body` for which it may write (`handle_may_write`).
pub fn handle_write_word(
    body: []const u8,
    line_comment: []const u8,
) ?CodeTokenIterator.Token {
    var tokens = CodeTokenIterator{ .body = body, .line_comment = line_comment };
    while (tokens.next()) |token| {
        const name = body[token.start..token.end];
        if (std.mem.eql(u8, name, "worker")) return token;
        if (std.mem.eql(u8, name, "revoke")) return token;
        if (std.mem.eql(u8, name, "revoke_sign_in")) return token;
        if (!std.mem.eql(u8, name, "db")) continue;
        if (token_is_discarded(body, token)) continue;
        return token;
    }
    return null;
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
/// promise. `header` is the bound function's (`annotation_binding.zig`),
/// read up to an arrow's `=>`, where an arrow's header ends. A prefetch
/// is read the same way (`prefetch_declared`).
pub fn declaration_async(header: []const u8, line_comment: []const u8) bool {
    const declaration = header[0 .. std.mem.indexOf(u8, header, "=>") orelse header.len];
    if (body_uses_identifier(declaration, "async", line_comment)) return true;
    return body_uses_identifier(declaration, "Promise", line_comment);
}

/// The error of a route, handle or render that is async.
pub fn synchronous_kind(phase: Phase) diagnostic.Kind {
    return switch (phase) {
        .translate => .route_async,
        .execute => .handle_async,
        .render => .render_async,
        .prefetch, .worker, .cron => unreachable,
    };
}

/// Where a header says it is async: its `async`, or the `Promise` of
/// its return type (`declaration_async`).
pub fn declaration_async_span(content: []const u8, header: Span, line_comment: []const u8) Span {
    const text = header.text(content);
    const declaration = text[0 .. std.mem.indexOf(u8, text, "=>") orelse text.len];
    for ([_][]const u8{ "async", "Promise" }) |word| {
        var tokens = CodeTokenIterator{ .body = declaration, .line_comment = line_comment };
        while (tokens.next()) |token| {
            if (!std.mem.eql(u8, declaration[token.start..token.end], word)) continue;
            return .{
                .start = header.start + @as(u32, @intCast(token.start)),
                .end = header.start + @as(u32, @intCast(token.end)),
            };
        }
    }
    unreachable; // `declaration_async` found one.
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
    diagnostics: *Diagnostics,
    file_index: u16,
    file: FileRecord,
    annotations: []const Annotation,
) void {
    const adapter = find_adapter(file.path) orelse return;
    if (adapter.runtime != .sidecar) return;

    for (annotations) |ann| {
        const function = switch (ann.binding) {
            .function => |function| function,
            .none, .skipped, .refused => continue,
        };
        if (!std.mem.eql(u8, ann.file, file.path)) continue;
        switch (ann.phase) {
            .translate, .prefetch, .execute, .render => {},
            .worker, .cron => continue,
        }

        const body = function.body.text(file.content);
        if (body.len == 0) continue;
        const body_offset: usize = function.body.start;
        assert(body_offset + body.len <= file.content.len);
        var found = NondeterminismIterator.init(body, adapter.comment_prefix);
        while (found.next()) |use| {
            const prefetch_refuses = switch (use.form) {
                .@"await", .then, .promise_new => true,
                else => false,
            };
            if (ann.phase == .prefetch and prefetch_refuses) continue;
            const kind: diagnostic.Kind = switch (use.form.kind()) {
                .time => .clock_read,
                .random => .randomness_unseeded,
                .outside => .outside_reached,
                .wait => .handler_waits,
                .unread => .templates_too_deep,
            };
            const start = body_offset + use.pos;
            const end = body_offset + nondeterministic_end(body, use.pos);
            diagnostics.add(diagnostic.make(kind, file_index, .{
                .start = @intCast(start),
                .end = @intCast(end),
            }, .{
                .annotation = ann.span,
                .name = if (kind == .templates_too_deep) "" else use.form.text(),
            }));
        }
    }
}

/// Past a form found at `pos` in `body`: its words and the dots between
/// them (`Date.now`, `new Date`, `.then`), as far as its `(` when it is
/// a call. At least one byte.
fn nondeterministic_end(body: []const u8, pos: usize) usize {
    assert(pos < body.len);
    var end = pos;
    while (end < body.len) {
        const char = body[end];
        if (is_identifier_char(char) or char == '.') {
            end += 1;
        } else if (char == ' ' and std.mem.eql(u8, body[pos..end], "new")) {
            end += 1;
        } else {
            break;
        }
    }
    if (end < body.len and body[end] == '(') {
        end = skip_balanced(body, end, '(', ')') orelse end + 1;
    }
    assert(end <= body.len);
    return @max(end, pos + 1);
}

// =====================================================================
// What a sidecar handler's `prefetch` may be
//
// A `prefetch` declares what to read; it reads nothing. `db.query`
// returns no rows there: the server runs the queries, and the rows are
// in `ctx.prefetched` when `handle` runs. So a prefetch is a plain
// function that returns its queries by name:
//
//     return { order: db.query("SELECT ...", ctx.id) };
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

pub fn prefetch_contract_kind(err: PrefetchContractError) diagnostic.Kind {
    comptime assert(prefetch_declared_max == protocol.queries_max);
    return switch (err) {
        error.Async => .prefetch_async,
        error.Waits => .prefetch_waits,
        error.ReturnsNoLiteral => .prefetch_returns_no_object,
        error.ReturnsMore => .prefetch_returns_twice,
        error.ValueNotAQuery => .prefetch_value_not_query,
        error.QueryNotReturned => .prefetch_query_not_returned,
        error.OrderDiffers => .prefetch_order_differs,
        error.TooManyQueries => .prefetch_too_many_queries,
    };
}

/// The names a prefetch returns its queries under, or how it departs
/// from what a prefetch may be. `header` and `body` are as
/// `prefetch_reading` reads the bound function.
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

/// The names a sidecar's `prefetch` gives its parameters, in order: the
/// operation's context and the database it declares queries with. The
/// build reads a prefetch's queries and their parameters by these names
/// (`db.query(`, `ctx.id`), so a prefetch that names them otherwise
/// would declare queries the build does not see. Fewer are allowed: a
/// prefetch that declares nothing needs neither.
pub const prefetch_parameter_names = [_][]const u8{ "ctx", "db" };

/// The first parameter of a `prefetch`'s `header` that is not named as
/// `prefetch_parameter_names` says, as offsets into `header`: one of
/// another name, one that is not a name (`{ id }`, `...rest`), or one
/// past the second. Null when every parameter is named so.
pub fn prefetch_parameter_misnamed(header: []const u8) ?struct { start: usize, end: usize } {
    const declaration = header[0 .. std.mem.indexOf(u8, header, "=>") orelse header.len];
    // `ctx => ...`: an arrow's one parameter, without brackets.
    const open = std.mem.indexOfScalar(u8, declaration, '(') orelse {
        const equals = std.mem.lastIndexOfScalar(u8, declaration, '=') orelse return null;
        var text = std.mem.trim(u8, declaration[equals + 1 ..], " \t\r\n");
        if (std.mem.startsWith(u8, text, "async ")) {
            text = std.mem.trimLeft(u8, text["async ".len..], " \t\r\n");
        }
        if (text.len == 0 or std.mem.eql(u8, text, prefetch_parameter_names[0])) return null;
        const start = @intFromPtr(text.ptr) - @intFromPtr(header.ptr);
        assert(start > equals);
        assert(start + text.len <= declaration.len);
        return .{ .start = start, .end = start + text.len };
    };
    var pos = open + 1;
    for (0..prefetch_parameter_names.len + 1) |index| {
        while (pos < header.len and std.ascii.isWhitespace(header[pos])) pos += 1;
        if (pos == header.len or header[pos] == ')') return null;
        const end = parameter_end(header, pos);
        assert(end >= pos);
        // Not a parameter at all (`(, db)`): what stands there is shown.
        if (end == pos) return .{ .start = pos, .end = pos + 1 };
        var name_end = pos;
        while (name_end < end and is_identifier_char(header[name_end])) name_end += 1;
        const named = index < prefetch_parameter_names.len and
            std.mem.eql(u8, header[pos..name_end], prefetch_parameter_names[index]);
        if (!named) {
            const text = std.mem.trimRight(u8, header[pos..end], " \t\r\n");
            assert(text.len > 0);
            return .{ .start = pos, .end = pos + text.len };
        }
        pos = if (end < header.len and header[end] == ',') end + 1 else end;
    }
    unreachable; // The parameter past the last name returned above.
}

/// The end of the parameter that starts at `start`: its `,` or the `)`
/// that closes the list, outside any bracket of its type or default.
fn parameter_end(header: []const u8, start: usize) usize {
    assert(start < header.len);
    var depth: u32 = 0;
    var pos = start;
    while (pos < header.len) {
        const char = header[pos];
        if (char == '"' or char == '\'' or char == '`') {
            pos = skip_string_literal(header, pos);
            continue;
        }
        if (std.mem.startsWith(u8, header[pos..], "=>")) {
            pos += 2;
            continue;
        }
        switch (char) {
            '(', '[', '{', '<' => depth += 1,
            ')', ']', '}', '>' => {
                if (depth == 0) return pos;
                depth -= 1;
            },
            ',' => if (depth == 0) return pos,
            else => {},
        }
        pos += 1;
    }
    return header.len;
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

/// A `db.query(` or `db.queryAll(` that starts at `pos`, written so:
/// the parenthesis right after the name. A worker's `db` is held to it
/// (`worker_reads_check`), so a read written another way is refused
/// there, not missed.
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
pub fn skip_space_and_comments(body: []const u8, start: usize, line_comment: []const u8) usize {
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

// =====================================================================
// What a worker reads, and what it names
//
// A worker reads one query after another, each with `db.query` or
// `db.queryAll` of its parameter `db`, and names the operation that
// records its run with `action.<name>(id, data)`. Its reads hold to
// a prefetch's rule on SQL: each is a SELECT written out as one string
// literal, so that the build reads every statement a worker can run.
// Its names are written out (`operation_uses_check`), so that the build
// reads every operation a worker can name.
// =====================================================================

/// How a worker's read's SQL departs from what a read may be.
pub const WorkerReadError = error{
    SqlNotLiteral,
    SqlTooLong,
    SqlNotSelect,
};

/// A worker's reads. It reads through its second parameter, named `db`,
/// and `db` in its body is a primitive, as `action` is: it is only
/// called, `db.query(` or `db.queryAll(`, so every read is one this
/// check finds. A `db` given another name, passed on, stored or reached
/// through something else would read SQL the build never sees, and the
/// server would hold it to read-only but not to the ruling. A member,
/// `<x>.db`, is a field of something else. Each read's first argument
/// is one string literal in single or double quotes, closed, and
/// followed by `,` or `)`: not a template, a name, a call or a
/// concatenation; and its SQL a SELECT. The `${...}` parts of a
/// template are code, and read. One error per departure, at it, under
/// the worker's annotation, each added to `diagnostics`.
pub fn worker_reads_check(
    diagnostics: *Diagnostics,
    worker: Annotation,
    content: []const u8,
    line_comment: []const u8,
) void {
    assert(worker.phase == .worker);
    assert(line_comment.len > 0);
    // A [worker] binds its function, or was refused (`file_scan`).
    const function = worker.binding.function;
    const header = function.header.text(content);
    const body = function.body.text(content);
    const body_start: u32 = function.body.start;
    const at = struct {
        fn span(start: u32, from: usize, to: usize) Span {
            assert(from < to);
            return .{
                .start = start + @as(u32, @intCast(from)),
                .end = start + @as(u32, @intCast(to)),
            };
        }
    };
    if (!worker_db_named(header, line_comment)) {
        const line = header[0 .. std.mem.indexOfScalar(u8, header, '\n') orelse header.len];
        worker_read_report(diagnostics, worker, .worker_db_not_named, at.span(
            function.header.start,
            0,
            std.mem.trimRight(u8, line, " \t\r{").len,
        ));
    }
    var tokens = CodeTokenIterator{
        .body = body,
        .line_comment = line_comment,
        .template_parts = true,
    };
    while (tokens.next()) |token| {
        if (!std.mem.eql(u8, body[token.start..token.end], "db")) continue;
        if (token.member) continue;
        const site = prefetch_call_site(body, token.start) orelse {
            const span = at.span(body_start, token.start, token.end);
            worker_read_report(diagnostics, worker, .worker_db_not_called, span);
            continue;
        };
        const open = std.mem.indexOfScalarPos(u8, body, site.pos, '(').?;
        worker_read_sql(body, open, line_comment) catch |err| {
            const argument = worker_read_argument(body, open, line_comment);
            const kind: diagnostic.Kind = switch (err) {
                error.SqlNotLiteral => .worker_sql_not_literal,
                error.SqlTooLong => .sql_too_long,
                error.SqlNotSelect => .worker_sql_not_select,
            };
            const span = at.span(body_start, argument.start, argument.end);
            worker_read_report(diagnostics, worker, kind, span);
        };
    }
    if (tokens.template_overflow) |overflow| {
        const span = at.span(body_start, overflow, overflow + 1);
        worker_read_report(diagnostics, worker, .templates_too_deep, span);
    }
}

fn worker_read_report(
    diagnostics: *Diagnostics,
    worker: Annotation,
    kind: diagnostic.Kind,
    span: Span,
) void {
    diagnostics.add(diagnostic.make(kind, worker.file_index, span, .{
        .annotation = worker.span,
    }));
}

/// Where the first argument of the call whose `(` is at `open` is: a
/// string or template literal whole, or the name or call it begins
/// with. At least one byte.
fn worker_read_argument(
    body: []const u8,
    open: usize,
    line_comment: []const u8,
) struct { start: usize, end: usize } {
    assert(body[open] == '(');
    const start = skip_space_and_comments(body, open + 1, line_comment);
    if (start == body.len) return .{ .start = open, .end = open + 1 };
    const char = body[start];
    var end = start;
    if (char == '"' or char == '\'' or char == '`') {
        end = skip_string_literal(body, start);
    } else {
        while (end < body.len and (is_identifier_char(body[end]) or body[end] == '.')) end += 1;
    }
    assert(end <= body.len);
    return .{ .start = start, .end = @max(end, start + 1) };
}

/// Whether a worker's second parameter, if it takes one, is named `db`.
/// A parameter list `second_parameter` does not read to its end is
/// refused, never passed.
fn worker_db_named(header: []const u8, line_comment: []const u8) bool {
    return switch (second_parameter(header, line_comment)) {
        .none => true,
        .at => |at| word_at(header, at, "db"),
        .unreadable => false,
    };
}

/// A function's second parameter, as its header (`Function.header`)
/// writes it: its parameters are in the first parentheses (`function
/// name(`, `= async (`). An arrow with one parameter and no parentheses
/// takes no second.
const SecondParameter = union(enum) {
    /// One parameter, or none.
    none,
    /// Where the second begins in the header.
    at: usize,
    /// A parameter list this does not read to its end (a `<` or a
    /// closing bracket of a default value).
    unreadable,
};

fn second_parameter(header: []const u8, line_comment: []const u8) SecondParameter {
    const open = std.mem.indexOfScalar(u8, header, '(') orelse return .none;
    var depth: u32 = 0;
    var pos = open + 1;
    while (true) {
        pos = skip_space_and_comments(header, pos, line_comment);
        if (pos == header.len) return .unreadable;
        const char = header[pos];
        if (char == '"' or char == '\'' or char == '`') {
            pos = skip_string_literal(header, pos);
            continue;
        }
        if (std.mem.startsWith(u8, header[pos..], "=>")) {
            pos += 2; // A function type's arrow, not a bracket.
            continue;
        }
        if (char == ',' and depth == 0) {
            const second = skip_space_and_comments(header, pos + 1, line_comment);
            // A comma after the only parameter.
            if (second < header.len and header[second] == ')') return .none;
            return .{ .at = second };
        }
        switch (char) {
            '(', '[', '{', '<' => depth += 1,
            ')', ']', '}', '>' => {
                if (depth == 0) return if (char == ')') .none else .unreadable;
                depth -= 1;
            },
            else => {},
        }
        pos += 1;
    }
}

// =====================================================================
// What a render writes on
//
// A sidecar's render writes its answer on its second parameter, named
// `page` (packages/ts/src/items.ts): `page.html(markup)`,
// `page.sig(values)`, `page.run(code, values)`. The name is what the
// build reads the calls by (`client_literals.zig`, `Call`): the code of
// `page.run` is compiled into the client file, and a read's render's
// `page.sig` held to `client_signal_sent_by_read`. A page under another
// name would send code the build never compiled, which the browser
// refuses at its turn. The SDK no longer exports `html`, `js` and
// `signals`, the list a render returned before (`render_list_renamed`).
// =====================================================================

/// A render whose second parameter is not named `page`, or that takes
/// none: one error, at the header's first line, under the annotation.
pub fn render_page_check(diagnostics: *Diagnostics, render: Annotation, content: []const u8) void {
    assert(render.phase == .render);
    const adapter = find_adapter(render.file) orelse return;
    if (adapter.runtime != .sidecar) return;
    const function = switch (render.binding) {
        .function => |function| function,
        .none, .skipped, .refused => return,
    };
    const header = function.header.text(content);
    const named = switch (second_parameter(header, adapter.comment_prefix)) {
        .at => |at| word_at(header, at, render_page_name),
        .none, .unreadable => false,
    };
    if (named) return;
    const line = header[0 .. std.mem.indexOfScalar(u8, header, '\n') orelse header.len];
    const width = std.mem.trimRight(u8, line, " \t\r{").len;
    assert(width > 0);
    diagnostics.add(diagnostic.make(.render_page_not_named, render.file_index, .{
        .start = function.header.start,
        .end = function.header.start + @as(u32, @intCast(width)),
    }, .{ .annotation = render.span }));
}

/// The name of a render's second parameter.
pub const render_page_name = "page";

/// The SDK's exports a render's list was made of before `page`: an
/// import of one of them from the SDK is refused, naming the method that
/// does its work.
const render_list_names = [_][]const u8{ "html", "js", "signals" };

/// Each import of `html`, `js` or `signals` from the SDK, in a file of a
/// sidecar language: one error at the name.
pub fn render_list_imports_check(
    diagnostics: *Diagnostics,
    file_index: u16,
    file: FileRecord,
    annotations: []const Annotation,
) void {
    const adapter = find_adapter(file.path) orelse return;
    if (adapter.runtime != .sidecar) return;
    const content = file.content;
    var tokens = CodeTokenIterator{ .body = content, .line_comment = adapter.comment_prefix };
    var seen: CodeSeen = .{};
    while (tokens.next()) |token| {
        defer seen.read(content, token);

        if (token.member) continue;
        const text = content[token.start..token.end];
        const listed = for (render_list_names) |name| {
            if (std.mem.eql(u8, text, name)) break true;
        } else false;
        if (!listed) continue;
        const imported = import_names_use(content, adapter, token, seen) orelse continue;
        if (imported == .import_other) continue;
        diagnostics.add(diagnostic.make(.render_list_renamed, file_index, token_span(token), .{
            .annotation = annotation_around(file, annotations, token.start),
            .name = text,
        }));
    }
}

/// The first argument of the call whose `(` is at `open`: one literal,
/// in any quote, read as the SDK sends it (`annotation_sql.literal_read`),
/// that is a SELECT.
fn worker_read_sql(body: []const u8, open: usize, line_comment: []const u8) WorkerReadError!void {
    assert(open < body.len);
    assert(body[open] == '(');
    const start = skip_space_and_comments(body, open + 1, line_comment);
    var buffer: [sql.text_max]u8 = undefined;
    const literal = sql.literal_read(body, start, body.len, &buffer) catch |err| switch (err) {
        error.TooLong => return error.SqlTooLong,
        error.NotLiteral, error.Unclosed, error.Substitution, error.Escape => {
            return error.SqlNotLiteral;
        },
    };
    const after = skip_space_and_comments(body, literal.span.end, line_comment);
    if (after == body.len) return error.SqlNotLiteral;
    if (body[after] != ',' and body[after] != ')') return error.SqlNotLiteral;
    if (sql.statement_read(literal.text).verb != .select) return error.SqlNotSelect;
}

/// The operations the workers name: each worker's `// failed`, and each
/// name of `action.<name>(` in its body, in the order its body has
/// them, once per worker. In the order of `annotations`; what each may
/// be is `worker_targets_check`'s.
pub fn worker_targets(
    arena: std.mem.Allocator,
    annotations: []const Annotation,
    files: []const FileRecord,
) ![]const scanner.WorkerTarget {
    var targets = std.ArrayList(scanner.WorkerTarget).init(arena);
    for (annotations) |ann| {
        if (ann.phase != .worker) continue;
        if (ann.failed) |failed| {
            assert(failed.len > 0);
            try targets.append(.{
                .worker = ann.operation,
                .operation = failed,
                .failure = true,
                .site = ann.failed_span.?,
            });
        }
        // A [worker] binds its function, or was refused (`file_scan`):
        // a refused one has no body to read, and names only its failure
        // operation.
        const function = switch (ann.binding) {
            .function => |function| function,
            .refused => continue,
            .none, .skipped => unreachable,
        };
        const content = for (files) |file| {
            if (std.mem.eql(u8, file.path, ann.file)) break file.content;
        } else unreachable; // Every annotation is from a file of the scan.
        const adapter = find_adapter(ann.file) orelse unreachable;
        const named_start = targets.items.len;
        var calls = PrimitiveCallIterator{
            .tokens = .{
                .body = function.body.text(content),
                .line_comment = adapter.comment_prefix,
            },
            .word = primitive_operation,
        };
        while (calls.next()) |name| {
            const named = for (targets.items[named_start..]) |target| {
                if (std.mem.eql(u8, target.operation, name)) break true;
            } else false;
            if (named) continue;
            try targets.append(.{
                .worker = ann.operation,
                .operation = name,
                .failure = false,
                .site = Span.of(content, name),
            });
        }
    }
    return targets.items;
}
