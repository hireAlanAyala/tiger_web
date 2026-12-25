//! Annotation scanner — the framework's compiler for handler correctness.
//!
//! Scans source files for `// [phase] .operation` annotations.
//! Reports missing operations, duplicates, and invalid annotations
//! with clickable file:line locations.
//!
//! Language-agnostic: comment prefix detected from file extension.
//! Only registers annotations where the next non-empty line is code
//! (not a comment), preventing false positives from documentation.
//!
//! ## Status exhaustiveness
//!
//! Extracts status literals from [handle] bodies and handled statuses
//! from [render] bodies using language-specific patterns. Errors if
//! render doesn't cover every status that handle can return.
//!
//! Same check for all languages — Zig, TypeScript, Ruby, anything with
//! a language adapter. No generated types, no generated enums. The
//! scanner reads source text and compares two sets. This is deliberate:
//!
//! - **No sidecar type generation.** Sidecar languages don't get LSP
//!   type help for status values (status is `string`, not a union).
//!   This trade-off buys language-agnostic enforcement: adding a new
//!   sidecar language is one adapter struct, not a type generation
//!   pipeline. AI-generated handlers get the same feedback from
//!   `zig build scan`. CI catches drift with one build step.
//!
//! - **No catch-all handling.** Render must name every status explicitly.
//!   Negation patterns (`!== "ok"`, `else`, default branches) are not
//!   recognized — they hide which statuses are actually handled. Each
//!   status gets its own branch, each branch is visible to the scanner,
//!   each omission produces a specific error naming the missing status.
//!   Same principle as TigerBeetle's "assert one thing at a time."
//!
//! For Zig handlers, the compiler's exhaustive switch provides a second
//! layer of enforcement (redundant but harmless). For sidecar languages,
//! the scanner is the only enforcement.
//!
//! ## Manifest
//!
//! Outputs a JSON manifest for language-specific adapters to consume.
//! Each annotation over a function names it (`function`): the scanner
//! reads the name from the declaration under the annotation
//! (`annotation_binding.zig`), and the adapter imports each function by
//! that name to generate the dispatch file in the target language.
//!
//! ## Usage
//!
//!     zig build scan
//!     zig build scan -- --registry=... --project-zig=... --manifest=...
//!
//! The project file and the manifest are written together, each with
//! the digest of both (`build_digest`): a sidecar states it in READY,
//! and the server compares it with its own.

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const served_files = @import("framework/files.zig");

// The checks that read a handler's body as code, and the token reader
// they share, are in a file of their own (`annotation_body_checks.zig`
// says why); what the scanner calls of them is named here once.
const body_checks = @import("annotation_body_checks.zig");
const CodeTokenIterator = body_checks.CodeTokenIterator;
const PrefetchKey = body_checks.PrefetchKey;
const declaration_async = body_checks.declaration_async;
const handle_may_write = body_checks.handle_may_write;
const is_identifier_char = body_checks.is_identifier_char;
const nondeterminism_check = body_checks.nondeterminism_check;
const prefetch_contract_kind = body_checks.prefetch_contract_kind;
const prefetch_declared = body_checks.prefetch_declared;
const prefetch_keys_agree = body_checks.prefetch_keys_agree;
const skip_string_literal = body_checks.skip_string_literal;
const synchronous_kind = body_checks.synchronous_kind;
const PrimitiveCallIterator = body_checks.PrimitiveCallIterator;
const primitive_worker = body_checks.primitive_worker;
const operation_uses_check = body_checks.operation_uses_check;
const worker_reads_check = body_checks.worker_reads_check;
const render_page_check = body_checks.render_page_check;
const render_list_imports_check = body_checks.render_list_imports_check;
const worker_targets = body_checks.worker_targets;
const worker_uses_check = body_checks.worker_uses_check;
const sdk_imports_check = body_checks.sdk_imports_check;

// What an annotation binds, read once (`annotation_binding.zig` says
// how), and the phases an operation needs.
const annotation_binding = @import("annotation_binding.zig");
const annotation_get_writes = @import("annotation_get_writes.zig");
const annotation_statuses = @import("annotation_statuses.zig");
const handle_checks = @import("annotation_handle_checks.zig");
const sql_calls = @import("annotation_sql.zig");
const Binding = annotation_binding.Binding;

// What the build says of a project it refuses: one diagnostic per
// mistake, written once at the end (`build_diagnostic.zig`).
const diagnostic = @import("build_diagnostic.zig");
const annotation_client = @import("annotation_client.zig");
const annotation_files = @import("annotation_files.zig");
const annotation_migrations = @import("annotation_migrations.zig");
const annotation_queries = @import("annotation_queries.zig");
pub const Diagnostics = diagnostic.List;
pub const Diagnostic = diagnostic.Diagnostic;
pub const Kind = diagnostic.Kind;
pub const Span = diagnostic.Span;

/// Phases the scanner recognizes.
pub const Phase = enum {
    translate,
    prefetch,
    execute,
    render,
    worker,
    /// `// [cron] .name`: the operation runs on a schedule, its
    /// `// every` directive's, instead of for a request. It annotates
    /// no function of its own: the operation's `[prefetch]` and
    /// `[handle]` follow it in the file.
    cron,
};

/// Parsed route match directive — `// match GET /products/:id`.
/// Optional query param names — `// query q` extracts ?q= into params.
const RouteMatch = struct {
    method: Method,
    pattern: []const u8,
    /// The `// match` comment, in its annotation's file.
    span: Span,
    /// The `// query` names, at most `max_query_params`. The list and
    /// each name are the scan's allocator's (an arena, in the build),
    /// as `pattern` is: a copy of this struct, or of the annotation it
    /// is in, holds the same list, and nothing here points into the
    /// struct itself.
    query_params: []const []const u8 = &.{},

    const max_query_params = diagnostic.query_params_max;

    /// One more `// query` name, which the match takes (`deinit`).
    fn query_add(self: *RouteMatch, allocator: std.mem.Allocator, name: []const u8) !void {
        assert(self.query_params.len < max_query_params);
        const names = try allocator.alloc([]const u8, self.query_params.len + 1);
        for (names[0..self.query_params.len], self.query_params) |*to, from| to.* = from;
        names[self.query_params.len] = name;
        allocator.free(self.query_params);
        self.query_params = names;
    }

    /// HTTP methods recognized in match directives. Superset of
    /// framework's http.Method — the scanner accepts PATCH even though
    /// the framework parser doesn't (yet). Comptime assertion below
    /// verifies the framework's methods are a subset.
    const Method = enum { get, post, put, delete, patch };

    /// Free the duped pattern. Single free site for the single dupe site.
    pub fn deinit(self: RouteMatch, allocator: std.mem.Allocator) void {
        allocator.free(self.pattern);
        // query param names are duped too, and their list
        for (self.query_params) |name| allocator.free(name);
        allocator.free(self.query_params);
    }
};

const http = @import("framework/http.zig");
comptime {
    // Every framework HTTP method must exist in RouteMatch.Method.
    // If the framework adds a method, the scanner must recognize it.
    for (@typeInfo(http.Method).@"enum".fields) |f| {
        assert(@hasField(RouteMatch.Method, f.name));
    }
}

/// Extracted prefetch query specification — used to generate
/// project.generated.zig for 1-RT dispatch. The framework
/// executes these SQL queries natively instead of calling
/// the sidecar for the prefetch phase.
pub const PrefetchQuery = struct {
    sql: []const u8,
    mode: enum { query, query_all },
    params: []const ParamSpec,
    key: []const u8, // return key name e.g. "product", "products"
};

const ParamSpec = struct {
    /// `now` is `ctx.now`, the operation's time, used as it is: no
    /// arithmetic on it (`ctx.now - 1000` is not read, and the
    /// operation takes two round trips, where the sidecar runs the
    /// prefetch and the arithmetic is the handler's own). `visitor`
    /// and `user` are `ctx.visitor` and `ctx.user`, who is asking, used
    /// as they are, in the same way.
    source: enum { id, body_field, literal_int, body_json_array, now, visitor, user },
    field: []const u8, // body field name when source = .body_field or .body_json_array
    /// Nested field for body_json_array (e.g. "product_id" from items[].product_id).
    subfield: []const u8 = "",
    int_val: i64, // value when source = .literal_int
};

/// A scanned source file, kept for the passes that read handler bodies.
/// Its index in the scan's files is what a diagnostic names it by.
pub const FileRecord = diagnostic.File;

/// A registered annotation with its source location.
pub const Annotation = struct {
    phase: Phase,
    operation: []const u8,
    file: []const u8,
    line: u32,
    /// Its file's index in the scan's files.
    file_index: u16,
    /// Its text, `[handle] .place_order`: where a diagnostic about the
    /// annotation is, and what a diagnostic under it says it is in.
    span: Span,
    /// The function under the annotation, its name and where its header
    /// and its body are in the file, which every check of the phase's
    /// code reads; or none (a `[cron]`, a skipped `[handle]`).
    binding: Binding,
    route_match: ?RouteMatch = null,
    /// A prefetch the server cannot run ahead of the sidecar, and why:
    /// its operation takes two round trips. Null: one, or not a
    /// prefetch.
    two_trips: ?TwoTrips = null,
    prefetch_queries: []const PrefetchQuery = &.{},
    /// The same queries' parameters as the server takes them from the
    /// request, one list per query. See "Following `route`".
    prefetch_server_queries: []const []const ServerParam = &.{},
    /// The names a sidecar handler's prefetch returns its queries
    /// under, in the order it makes them. One or two round trips alike.
    prefetch_keys: []const PrefetchKey = &.{},
    param_hints: [max_annotation_param_hints]?ParamHint = .{null} ** max_annotation_param_hints,
    param_hint_count: u8 = 0,
    /// A worker's `// timeout` directive, in milliseconds. Null on every
    /// other phase; a worker without one is refused when it is read.
    timeout_ms: ?u32 = null,
    /// A worker's `// failed` directive: the operation the framework
    /// submits when a run of it fails. Null on every other phase; a
    /// worker without one is refused when it is read.
    failed: ?[]const u8 = null,
    /// Where the `// failed` directive names it, in the annotation's
    /// file. Null exactly when `failed` is.
    failed_span: ?Span = null,
    /// A cron's `// every` directive, in milliseconds. Null on every
    /// other phase; a cron without one is refused when it is read.
    every_ms: ?u32 = null,
    /// A `[route]`'s `// live` directive: a page of the operation that
    /// a browser holds open is sent again when what it read changes.
    /// False on every other phase.
    live: bool = false,
    /// A comment under the annotation was refused: a directive not
    /// written as the build reads it, or a comment that is none (which
    /// may be a mistyped one). What the annotation's directives would
    /// have said is not known, so a check that would refuse it for a
    /// directive it lacks does not: the refusal is the one error, and
    /// the build stops on it.
    directive_refused: bool = false,
};

/// A worker's timeout: its directive's. A worker that has none is
/// refused when it is read (`file_scan`), and nothing is emitted for a
/// scan with an error.
pub fn worker_timeout_ms(ann: Annotation) u32 {
    assert(ann.phase == .worker);
    return ann.timeout_ms.?;
}

/// An operation a worker names, and how: `failure` for its `// failed`
/// directive, else an `action.<name>(` of its body
/// (`worker_targets`). The framework submits it for a run of the worker
/// (`worker_targets_check` says what it may be).
pub const WorkerTarget = struct {
    worker: []const u8,
    operation: []const u8,
    failure: bool,
    /// Where the worker names it, in the worker's file: its `// failed`
    /// directive's name, or the name of its call.
    site: Span,
};

/// A diagnostic at an annotation's text, under it, with the kind's one
/// name or none.
pub fn annotation_diagnostic(kind: Kind, ann: Annotation, name: []const u8) Diagnostic {
    assert(ann.span.start < ann.span.end);
    return diagnostic.make(kind, ann.file_index, ann.span, .{
        .annotation = ann.span,
        .name = name,
    });
}

/// Where a directive is read, for what its take refuses: the comment
/// line (a slice of the file's content) under the annotation of
/// `phase`, whose text is at `annotation`.
pub const DirectiveContext = struct {
    file: u16,
    content: []const u8,
    line: []const u8,
    phase: Phase,
    annotation: Span,

    /// The directive's comment, without the space around it.
    fn comment(context: DirectiveContext) Span {
        return Span.of(context.content, std.mem.trim(u8, context.line, " \t\r"));
    }

    /// `text`, a slice of the line: what follows the directive's word.
    /// Empty text is shown where it would be, at the line's end.
    fn after_word(context: DirectiveContext, text: []const u8) Span {
        return Span.of(context.content, text);
    }

    fn refuse(context: DirectiveContext, diagnostics: *Diagnostics, kind: Kind, span: Span) void {
        diagnostics.add(diagnostic.make(kind, context.file, span, .{
            .annotation = context.annotation,
        }));
    }
};

pub const max_annotation_param_hints = 4;
pub const ParamHint = struct {
    source: enum { json_array },
    field: []const u8,
    subfield: []const u8,
};

/// Comment prefix by file extension.
/// Comment-line prefix per source file extension. Derives directly
/// from the matched adapter — single source of truth eliminates the
/// risk of comment_prefix and adapter extension lists drifting apart.
///
/// Returns null iff no adapter claims this file's extension. Same
/// semantics as before; the implementation now reads adapter fields
/// instead of duplicating the extension list.
pub fn comment_prefix(path: []const u8) ?[]const u8 {
    const adapter = find_adapter(path) orelse return null;
    return adapter.comment_prefix;
}

/// Parse an annotation from a line. Returns the phase and operation name,
/// or null if the line is not a valid annotation.
/// Format: `{prefix} [{phase}] .{operation}`
pub fn parse_annotation(
    line: []const u8,
    prefix: []const u8,
) ?struct { phase: Phase, operation: []const u8 } {
    var trimmed = line;
    while (trimmed.len > 0 and (trimmed[0] == ' ' or trimmed[0] == '\t')) {
        trimmed = trimmed[1..];
    }

    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    var rest = trimmed[prefix.len..];

    while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];

    if (rest.len == 0 or rest[0] != '[') return null;
    rest = rest[1..];

    const close = std.mem.indexOfScalar(u8, rest, ']') orelse return null;
    const phase_str = rest[0..close];
    rest = rest[close + 1 ..];

    // User-facing phase names only. Internal names (translate/execute)
    // belong to the Zig framework, not handler annotations.
    const phase: Phase = if (std.mem.eql(u8, phase_str, "route"))
        .translate
    else if (std.mem.eql(u8, phase_str, "prefetch"))
        .prefetch
    else if (std.mem.eql(u8, phase_str, "handle"))
        .execute
    else if (std.mem.eql(u8, phase_str, "render"))
        .render
    else if (std.mem.eql(u8, phase_str, "worker"))
        .worker
    else if (std.mem.eql(u8, phase_str, "cron"))
        .cron
    else
        return null;

    while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];

    if (rest.len == 0 or rest[0] != '.') return null;
    rest = rest[1..];

    var end: usize = 0;
    while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) {
        end += 1;
    }
    if (end == 0) return null;

    return .{ .phase = phase, .operation = rest[0..end] };
}

/// Returns true if a line is a comment.
pub fn is_comment(line: []const u8, prefix: []const u8) bool {
    var trimmed = line;
    while (trimmed.len > 0 and (trimmed[0] == ' ' or trimmed[0] == '\t')) {
        trimmed = trimmed[1..];
    }
    return std.mem.startsWith(u8, trimmed, prefix);
}

/// Returns true if a line is empty or whitespace-only.
pub fn is_empty(line: []const u8) bool {
    for (line) |ch| {
        if (ch != ' ' and ch != '\t' and ch != '\r' and ch != '\n') return false;
    }
    return true;
}

/// Parse a match directive from a comment line.
/// Format: `{prefix} match {METHOD} {/path/pattern}`
/// Returns null if the line is not a match directive.
pub fn parse_match_directive(
    line: []const u8,
    prefix: []const u8,
) ?struct { method: RouteMatch.Method, pattern: []const u8 } {
    var trimmed = line;
    while (trimmed.len > 0 and (trimmed[0] == ' ' or trimmed[0] == '\t')) {
        trimmed = trimmed[1..];
    }

    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    var rest = trimmed[prefix.len..];

    while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];

    if (!std.mem.startsWith(u8, rest, "match ")) return null;
    rest = rest[6..];

    while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];

    // Parse HTTP method.
    const method_end = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
    const method_str = rest[0..method_end];
    const method: RouteMatch.Method = parse_method: {
        const Pair = struct { name: []const u8, method: RouteMatch.Method };
        const pairs = [_]Pair{
            .{ .name = "GET", .method = .get },
            .{ .name = "POST", .method = .post },
            .{ .name = "PUT", .method = .put },
            .{ .name = "DELETE", .method = .delete },
            .{ .name = "PATCH", .method = .patch },
        };
        for (pairs) |p| {
            if (std.ascii.eqlIgnoreCase(method_str, p.name)) break :parse_method p.method;
        }
        return null;
    };

    rest = rest[method_end..];
    while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];

    // Parse path pattern — must start with /.
    if (rest.len == 0 or rest[0] != '/') return null;

    // Trim trailing whitespace.
    var pattern_end = rest.len;
    while (pattern_end > 0) : (pattern_end -= 1) {
        const c = rest[pattern_end - 1];
        if (c != ' ' and c != '\t' and c != '\r') break;
    }
    if (pattern_end == 0) return null;

    return .{ .method = method, .pattern = rest[0..pattern_end] };
}

/// Parse `// query <name>` directive. Returns the query param name or null.
/// Name must be a non-empty alphanumeric identifier (same rules as :param names).
pub fn parse_query_directive(line: []const u8, prefix: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimLeft(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const after_prefix = std.mem.trimLeft(u8, trimmed[prefix.len..], " \t");
    if (!std.mem.startsWith(u8, after_prefix, "query ")) return null;
    const name = std.mem.trimRight(u8, std.mem.trimLeft(u8, after_prefix[6..], " \t"), " \t\r");
    if (name.len == 0) return null;
    // Validate: alphanumeric + underscore only.
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    }
    return name;
}

/// Validate a route pattern's structure. Returns the error it is, or
/// null if valid. Rules:
///   - Starts with / (`parse_match_directive` reads no other)
///   - Segments between / must be non-empty (no //)
///   - Param names after : must be non-empty identifiers
///   - No trailing slash (except root /)
///   - Not under `/assets/` and not beginning `/kissly-`
pub fn validate_route_pattern(pattern: []const u8) ?Kind {
    assert(pattern.len > 0);
    assert(pattern[0] == '/');
    if (pattern.len == 1) return null; // root "/" is valid

    // No trailing slash.
    if (pattern[pattern.len - 1] == '/') return .route_pattern_trailing_slash;

    // The server's own files (`framework/files.zig`, `prefixed`): a
    // request under either prefix is answered from them before any
    // route is matched.
    comptime assert(std.mem.eql(u8, served_files.assets_prefix, "/assets/"));
    comptime assert(std.mem.eql(u8, served_files.engine_prefix, "/kissly-"));
    if (std.mem.startsWith(u8, pattern, served_files.assets_prefix)) return .route_pattern_reserved;
    if (std.mem.startsWith(u8, pattern, served_files.engine_prefix)) return .route_pattern_reserved;

    // Walk segments.
    var pos: usize = 1; // skip leading /
    while (pos < pattern.len) {
        const next_slash = std.mem.indexOfScalarPos(u8, pattern, pos, '/');
        const seg_end = next_slash orelse pattern.len;
        const segment = pattern[pos..seg_end];

        if (segment.len == 0) return .route_pattern_empty_segment;

        // If segment starts with :, validate param name.
        if (segment[0] == ':') {
            if (segment.len == 1) return .route_parameter_name_empty;
            for (segment[1..]) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and ch != '_') {
                    return .route_parameter_name_invalid;
                }
            }
        }

        pos = if (next_slash) |s| s + 1 else pattern.len;
    }

    return null;
}

/// Map internal phase names back to user-facing names for error messages.
/// Parse `// @param json_array field.subfield` directive.
/// Returns field and subfield, or null if not a param directive.
fn parse_param_directive(
    line: []const u8,
    prefix: []const u8,
) ?struct { field: []const u8, subfield: []const u8 } {
    const trimmed = std.mem.trimLeft(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const after_prefix = std.mem.trimLeft(u8, trimmed[prefix.len..], " \t");
    if (!std.mem.startsWith(u8, after_prefix, "@param ")) return null;
    const rest = std.mem.trimLeft(u8, after_prefix["@param ".len..], " \t");

    // Parse: json_array field.subfield
    if (!std.mem.startsWith(u8, rest, "json_array ")) return null;
    const spec = std.mem.trimRight(
        u8,
        std.mem.trimLeft(u8, rest["json_array ".len..], " \t"),
        " \t\r",
    );

    // Split field.subfield
    const dot = std.mem.indexOfScalar(u8, spec, '.') orelse return null;
    if (dot == 0 or dot + 1 >= spec.len) return null;
    return .{
        .field = spec[0..dot],
        .subfield = spec[dot + 1 ..],
    };
}

// =====================================================================
// A worker's timeout: `// timeout 2m`
//
// On the line(s) after a worker's `[worker]` annotation: a whole
// number and its unit, `s` (seconds) or `m` (minutes), with no space
// between them, from 1 second to 10 minutes (`protocol.zig` says why
// those). Exactly one per worker: there is no default.
// Nothing else is a duration: no `ms` or `h`, no fraction, no number
// without its unit.
// =====================================================================

pub const TimeoutError = error{ NotADuration, Unit, Zero, OverMax };

/// What a `timeout` directive says: its text, and the timeout in
/// milliseconds or how the text is not one.
pub const TimeoutDirective = struct {
    text: []const u8,
    timeout_ms: TimeoutError!u32,
};

/// Parse a `timeout` directive: a comment whose first word is
/// `timeout`. Null if the line is not one.
pub fn parse_timeout_directive(line: []const u8, prefix: []const u8) ?TimeoutDirective {
    const trimmed = std.mem.trimLeft(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const after_prefix = std.mem.trimLeft(u8, trimmed[prefix.len..], " \t");
    const word = "timeout";
    if (!std.mem.startsWith(u8, after_prefix, word)) return null;
    const rest = after_prefix[word.len..];
    // `timeouts`, `timeout_ms`: another word, a comment.
    if (rest.len > 0 and is_identifier_char(rest[0])) return null;
    const text = std.mem.trim(u8, rest, " \t\r");
    return .{ .text = text, .timeout_ms = timeout_parse(text) };
}

fn timeout_parse(text: []const u8) TimeoutError!u32 {
    var digits: usize = 0;
    while (digits < text.len and std.ascii.isDigit(text[digits])) digits += 1;
    const unit = text[digits..];
    if (digits == 0 or unit.len == 0) return error.NotADuration;
    for (unit) |c| if (!std.ascii.isAlphabetic(c)) return error.NotADuration;

    const unit_ms: u64 = if (std.mem.eql(u8, unit, "s"))
        std.time.ms_per_s
    else if (std.mem.eql(u8, unit, "m"))
        std.time.ms_per_min
    else
        return error.Unit;
    // Digits only, so an error is a number too long for u64: over.
    const count = std.fmt.parseInt(u64, text[0..digits], 10) catch return error.OverMax;
    if (count == 0) return error.Zero;
    if (count > protocol.worker_timeout_max_ms / unit_ms) return error.OverMax;
    const timeout_ms: u32 = @intCast(count * unit_ms);
    assert(timeout_ms >= protocol.worker_timeout_min_ms);
    assert(timeout_ms <= protocol.worker_timeout_max_ms);
    return timeout_ms;
}

/// The error of a timeout directive's text that is not a timeout.
pub fn timeout_kind(err: TimeoutError) Kind {
    return switch (err) {
        error.NotADuration => .worker_timeout_not_a_duration,
        error.Unit => .worker_timeout_unit,
        error.Zero => .worker_timeout_zero,
        error.OverMax => .worker_timeout_too_long,
    };
}

/// Take a timeout directive read after the annotation `context` names
/// into `pending`, or refuse it, to `diagnostics`.
pub fn timeout_directive_take(
    diagnostics: *Diagnostics,
    context: DirectiveContext,
    directive: TimeoutDirective,
    pending: *PendingTimeout,
) void {
    // The walk hands a directive only to the take of its phase
    // (`annotation_binding.phase_directives`): under any other
    // annotation the comment is refused as one (`comment_under_annotation`).
    assert(context.phase == .worker);
    if (pending.seen) {
        context.refuse(diagnostics, .worker_timeout_repeated, context.comment());
        return;
    }
    pending.seen = true;
    pending.timeout_ms = directive.timeout_ms catch |err| {
        context.refuse(diagnostics, timeout_kind(err), context.after_word(directive.text));
        return;
    };
}

/// The timeout directive read since the annotation: whether there was
/// one (also one refused), and what it said.
pub const PendingTimeout = struct {
    seen: bool = false,
    timeout_ms: ?u32 = null,
};

// =====================================================================
// What runs when a worker fails: `// failed .payment_failed`
//
// On the line(s) after a worker's `[worker]` annotation: the operation
// the framework submits when a run of the worker throws, does not
// answer by its timeout, or names an operation that does not commit.
// One name, with its dot, and nothing after it. Exactly one per worker;
// several workers may name the same one.
// =====================================================================

pub const FailedError = error{ NoName, NotOneName };

/// What a `failed` directive says: its text, and the operation it names
/// or how the text is not one name.
pub const FailedDirective = struct {
    text: []const u8,
    operation: FailedError![]const u8,
};

/// Parse a `failed` directive: a comment whose first word is `failed`.
/// Null if the line is not one.
pub fn parse_failed_directive(line: []const u8, prefix: []const u8) ?FailedDirective {
    const trimmed = std.mem.trimLeft(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const after_prefix = std.mem.trimLeft(u8, trimmed[prefix.len..], " \t");
    const word = "failed";
    if (!std.mem.startsWith(u8, after_prefix, word)) return null;
    const rest = after_prefix[word.len..];
    // `failed_count`, `failedOver`: another word, a comment.
    if (rest.len > 0 and is_identifier_char(rest[0])) return null;
    const text = std.mem.trim(u8, rest, " \t\r");
    return .{ .text = text, .operation = failed_parse(text) };
}

/// `.name`: a dot, then the letters, digits and underscores of an
/// operation's name, as an annotation writes it (`parse_annotation`).
fn failed_parse(text: []const u8) FailedError![]const u8 {
    if (text.len == 0 or text[0] != '.') return error.NoName;
    var end: usize = 1;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) {
        end += 1;
    }
    if (end == 1) return error.NoName;
    if (end != text.len) return error.NotOneName;
    assert(end > 1);
    return text[1..end];
}

/// Take a `failed` directive read after the annotation `context` names
/// into `pending`, or refuse it, to `diagnostics`.
pub fn failed_directive_take(
    diagnostics: *Diagnostics,
    context: DirectiveContext,
    directive: FailedDirective,
    pending: *PendingFailed,
) void {
    // Only under a [worker] (`annotation_binding.phase_directives`).
    assert(context.phase == .worker);
    if (pending.seen) {
        context.refuse(diagnostics, .worker_failed_repeated, context.comment());
        return;
    }
    pending.seen = true;
    const operation = directive.operation catch |err| {
        const kind: Kind = switch (err) {
            error.NoName => .worker_failed_names_nothing,
            error.NotOneName => .worker_failed_not_one_name,
        };
        context.refuse(diagnostics, kind, context.after_word(directive.text));
        return;
    };
    assert(operation.len > 0);
    pending.operation = operation;
    // With its dot: `.payment_failed`.
    pending.span = Span.of(context.content, directive.text);
}

/// The `failed` directive read since a `[worker]` annotation: whether
/// there was one (also one refused), and the operation it named.
pub const PendingFailed = struct {
    seen: bool = false,
    operation: ?[]const u8 = null,
    /// Where it names the operation. Null exactly when `operation` is.
    span: ?Span = null,
};

// =====================================================================
// A cron's interval: `// every 1m`
//
// On the line after a cron's `[cron]` annotation: a whole number and
// its unit, `s` (seconds), `m` (minutes) or `h` (hours), with no space
// between them, from 1 second to 24 hours (`protocol.zig` says why
// those). Exactly one per cron. The interval counts from the end of a
// run to the start of the next (`framework/cron.zig`).
// =====================================================================

pub const EveryError = error{ NotADuration, Unit, Zero, OverMax };

/// What an `every` directive says: its text, and the interval in
/// milliseconds or how the text is not one.
pub const EveryDirective = struct {
    text: []const u8,
    every_ms: EveryError!u32,
};

/// Parse an `every` directive: a comment whose first word is `every`.
/// Null if the line is not one. Under a `[cron]` any such comment is
/// the directive, so that a mistyped one is refused, not skipped; under
/// any other annotation it is a comment, which is refused there
/// (`file_scan`).
pub fn parse_every_directive(line: []const u8, prefix: []const u8) ?EveryDirective {
    const trimmed = std.mem.trimLeft(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const after_prefix = std.mem.trimLeft(u8, trimmed[prefix.len..], " \t");
    const word = "every";
    if (!std.mem.startsWith(u8, after_prefix, word)) return null;
    const rest = after_prefix[word.len..];
    // `everything`, `every_ms`: another word, a comment.
    if (rest.len > 0 and is_identifier_char(rest[0])) return null;
    const text = std.mem.trim(u8, rest, " \t\r");
    return .{ .text = text, .every_ms = every_parse(text) };
}

fn every_parse(text: []const u8) EveryError!u32 {
    var digits: usize = 0;
    while (digits < text.len and std.ascii.isDigit(text[digits])) digits += 1;
    const unit = text[digits..];
    if (digits == 0 or unit.len == 0) return error.NotADuration;
    for (unit) |c| if (!std.ascii.isAlphabetic(c)) return error.NotADuration;

    const unit_ms: u64 = if (std.mem.eql(u8, unit, "s"))
        std.time.ms_per_s
    else if (std.mem.eql(u8, unit, "m"))
        std.time.ms_per_min
    else if (std.mem.eql(u8, unit, "h"))
        std.time.ms_per_hour
    else
        return error.Unit;
    // Digits only, so an error is a number too long for u64: over.
    const count = std.fmt.parseInt(u64, text[0..digits], 10) catch return error.OverMax;
    if (count == 0) return error.Zero;
    if (count > protocol.cron_interval_max_ms / unit_ms) return error.OverMax;
    const every_ms: u32 = @intCast(count * unit_ms);
    assert(every_ms >= protocol.cron_interval_min_ms);
    assert(every_ms <= protocol.cron_interval_max_ms);
    return every_ms;
}

/// Take an `every` directive read after the annotation `context` names
/// into `pending`, or refuse it, to `diagnostics`.
pub fn every_directive_take(
    diagnostics: *Diagnostics,
    context: DirectiveContext,
    directive: EveryDirective,
    pending: *PendingEvery,
) void {
    // Only under a [cron] (`annotation_binding.phase_directives`).
    assert(context.phase == .cron);
    if (pending.seen) {
        context.refuse(diagnostics, .cron_every_repeated, context.comment());
        return;
    }
    pending.seen = true;
    pending.every_ms = directive.every_ms catch |err| {
        const kind: Kind = switch (err) {
            error.NotADuration => .cron_every_not_a_duration,
            error.Unit => .cron_every_unit,
            error.Zero => .cron_every_zero,
            error.OverMax => .cron_every_too_long,
        };
        context.refuse(diagnostics, kind, context.after_word(directive.text));
        return;
    };
}

/// The `every` directive read since a `[cron]` annotation: whether
/// there was one (also one refused), and what it said.
pub const PendingEvery = struct {
    seen: bool = false,
    every_ms: ?u32 = null,
};

/// A `[cron]` annotation is complete: the next annotation, code, or the
/// end of the file follows it (`file_scan`).
/// Registers it, with its interval, and refuses it when it has none
/// (only when no directive was read: one refused was refused already).
/// It is registered either way, so that the operation is known to be a
/// cron and its other phases are checked as a cron's, not as a
/// request's; the build stops on the error before anything is written.
pub fn cron_take(
    allocator: std.mem.Allocator,
    diagnostics: *Diagnostics,
    cron: Annotation,
    pending: PendingEvery,
    annotations: *std.ArrayList(Annotation),
) !void {
    assert(cron.phase == .cron);
    assert(cron.binding == .none);
    if (pending.every_ms != null) assert(pending.seen);
    var registered = cron;
    registered.operation = try allocator.dupe(u8, cron.operation);
    registered.file = try allocator.dupe(u8, cron.file);
    registered.every_ms = pending.every_ms;
    try annotations.append(registered);
    if (pending.seen) return;
    // A refused comment may be the `// every`, mistyped.
    if (cron.directive_refused) return;
    diagnostics.add(annotation_diagnostic(.cron_every_missing, cron, ""));
}

// =====================================================================
// A live page: `// live`
//
// On a line of a `[route]`'s block, beside its `// match`: a page of
// the operation that a browser holds open (the engine's stream) is
// sent again when a table it read is written. The word alone, once.
// Only a read with a GET match and a [render] may be live
// (`live_check`).
// =====================================================================

/// What a `live` directive says: the text after the word, which is
/// refused when there is any.
pub const LiveDirective = struct {
    text: []const u8,
};

/// Parse a `live` directive: a comment whose first word is `live`.
/// Null if the line is not one. Under a `[route]` any such comment is
/// the directive, so that `// live 5s` is refused, not skipped; under
/// any other annotation it is a comment, which is refused there
/// (`file_scan`).
pub fn parse_live_directive(line: []const u8, prefix: []const u8) ?LiveDirective {
    const trimmed = std.mem.trimLeft(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const after_prefix = std.mem.trimLeft(u8, trimmed[prefix.len..], " \t");
    const word = "live";
    if (!std.mem.startsWith(u8, after_prefix, word)) return null;
    const rest = after_prefix[word.len..];
    // `lively`, `live_count`: another word, a comment.
    if (rest.len > 0 and is_identifier_char(rest[0])) return null;
    const text = std.mem.trim(u8, rest, " \t\r");
    return .{ .text = text };
}

/// Take a `live` directive read after the annotation `context` names
/// into `pending`, or refuse it, to `diagnostics`.
pub fn live_directive_take(
    diagnostics: *Diagnostics,
    context: DirectiveContext,
    directive: LiveDirective,
    pending: *PendingLive,
) void {
    // Only under a [route] (`annotation_binding.phase_directives`).
    assert(context.phase == .translate);
    if (pending.seen) {
        context.refuse(diagnostics, .live_repeated, context.comment());
        return;
    }
    pending.seen = true;
    if (directive.text.len > 0) {
        context.refuse(diagnostics, .live_takes_nothing, context.after_word(directive.text));
        return;
    }
    pending.live = true;
}

/// The `live` directive read since a `[route]` annotation: whether
/// there was one (also one refused), and whether it was taken.
pub const PendingLive = struct {
    seen: bool = false,
    live: bool = false,
};

/// Every live route against its operation: the server reads it as a
/// GET from its own route table, it renders a page, and it is not a
/// worker or a cron. That it is a read is every GET's rule
/// (`annotation_get_writes.zig`). A two-trip operation (the sidecar runs its prefetch) may be
/// live as well as a one-trip one: a stream is sent again by running
/// its request through the ordinary pipeline, either way. Each refused
/// is added to `diagnostics`, at the route's annotation.
pub fn live_check(
    diagnostics: *Diagnostics,
    annotations: []const Annotation,
) void {
    for (annotations) |route| {
        if (!route.live) continue;
        assert(route.phase == .translate);
        const refusal: ?Kind = refusal: {
            if (cron_declared(annotations, route.operation)) break :refusal .live_route_is_cron;
            if (worker_declared(annotations, route.operation)) {
                break :refusal .live_route_is_worker;
            }
            const match = route.route_match orelse {
                // A refused directive may be its `// match`, mistyped.
                if (route.directive_refused) break :refusal null;
                break :refusal .live_route_without_match;
            };
            if (match.method != .get) break :refusal .live_route_not_get;
            const render = for (annotations) |ann| {
                if (ann.phase == .render and std.mem.eql(u8, ann.operation, route.operation)) {
                    break ann;
                }
            } else null;
            if (render == null) break :refusal .live_route_without_render;
            break :refusal null;
        };
        const kind = refusal orelse continue;
        diagnostics.add(annotation_diagnostic(kind, route, ""));
    }
}

pub fn user_phase_name(phase: Phase) []const u8 {
    return switch (phase) {
        .translate => "route",
        .prefetch => "prefetch",
        .execute => "handle",
        .render => "render",
        .worker => "worker",
        .cron => "cron",
    };
}

// =====================================================================
// Status extraction — language-adapter pattern matching
// =====================================================================

/// Maximum statuses one handler may return.
const max_statuses = 16;

/// The status names read from one body, deduplicated: fixed room, on
/// the reader's stack. Each name is a slice of the file's content. The
/// set hands out no slice of its own array, which a copy of the set
/// would not outlive: `get` gives one name, `owned` the list in memory
/// the caller names.
pub const StatusSet = struct {
    names: [max_statuses][]const u8 = .{&.{}} ** max_statuses,
    len: u8 = 0,

    pub fn add(self: *StatusSet, name: []const u8) void {
        assert(name.len > 0);
        for (self.names[0..self.len]) |existing| {
            if (std.mem.eql(u8, existing, name)) return; // deduplicate
        }
        assert(self.len < max_statuses);
        self.names[self.len] = name;
        self.len += 1;
    }

    pub fn get(self: *const StatusSet, index: usize) []const u8 {
        assert(index < self.len);
        return self.names[index];
    }

    /// The names as a list of the caller's, in `allocator`'s memory.
    pub fn owned(self: *const StatusSet, allocator: std.mem.Allocator) ![]const []const u8 {
        return allocator.dupe([]const u8, self.names[0..self.len]);
    }
};

/// Per-operation status extraction result. `statuses` is a list in the
/// scan's allocator (an arena, in the build), of names that are slices
/// of the handler file's content, which the file records keep.
pub const OperationStatuses = struct {
    operation: []const u8,
    statuses: []const []const u8,
};

/// Language-specific pattern for extracting status literals.
/// The scanner searches for `prefix` in each byte position, then reads
/// the identifier that follows (terminated by `terminators` characters).
/// If `suffix` is set, the suffix must appear after the identifier
/// (with optional whitespace) for the match to count.
///
/// Example: Zig render uses prefix=".", suffix="=>" to match `.ok =>`
/// (switch arm) but NOT `.product` (field access) or `.active` (flag).
/// Without the suffix, every dot-access in the function body would be
/// extracted as a status name.
const StatusPattern = struct {
    prefix: []const u8,
    terminators: []const u8,
    suffix: ?[]const u8 = null,
};

/// Language adapter — extraction patterns for handle and render phases.
///
/// Adding a new sidecar language: define one LanguageAdapter with the
/// language's status patterns. No type generation, no compiler plugin.
/// The scanner's text matching is sufficient because:
/// - handle statuses are always literals in return expressions
/// - render statuses are always literals in switch/case/comparison
/// - the self-correcting property catches any false negatives
///
/// Render patterns must match EXPLICIT status references only — not
/// negation, not default/else, not catch-all. If the scanner can't see
/// which status a branch handles, it can't verify the branch exists.
/// Runtime where handlers in a given language execute. Closed enum —
/// matches TB's `Language` enum at `tigerbeetle/src/scripts/release.zig:32`
/// and `ci.zig:16`. New adapters add a tag here; Phase 2's dispatcher
/// switches on this enum exhaustively, catching mis-routed handlers at
/// compile time. Manifest emission stringifies via `@tagName`.
pub const Runtime = enum {
    native,
    sidecar,
    // Polyglot future: `python`, `ruby`, `go`, etc. — added when adapters land.
};

pub const LanguageAdapter = struct {
    extensions: []const []const u8,
    /// Comment-line prefix for this language ("//" for C-family,
    /// "#" for Python/Ruby/shell, "--" for Lua/Haskell, etc.). Used
    /// by `parse_annotation` to identify annotation comment lines.
    /// Lives on the adapter (not a separate function) so adapter
    /// extensions and comment-prefix mappings can't drift apart —
    /// adding a polyglot language extends both atomically by adding
    /// one stanza here.
    comment_prefix: []const u8,
    handle_patterns: []const StatusPattern,
    render_patterns: []const StatusPattern,
    /// The quote of the SQL literals a native handler's body holds
    /// (`SqlStringIterator`). A sidecar's SQL is read at the calls that
    /// run it, in every quote of its language (`annotation_sql.zig`).
    sql_quote: u8 = '"',
    /// Runtime where handlers in this language execute. Recorded in the
    /// manifest per operation; used by the server's
    /// per-operation fork to route each request to the right runtime.
    runtime: Runtime,
    /// The declaration an annotation binds, as `function_declared`
    /// reads it: `[export] [modifier] function name(` or
    /// `[export] constant name =`. The adapter imports the function by
    /// its name, so the name must be on the line and exported.
    ///
    /// The word that exports a declaration (`export`, `pub`).
    export_keyword: []const u8,
    /// The word that declares a function (`function`, `fn`).
    function_keyword: []const u8,
    /// A word that may stand between the export and the function
    /// keyword (`async`). Empty: the language has none.
    modifier_keyword: []const u8,
    /// The word that declares a constant whose value is the function
    /// (`const`). Empty: a function is declared only as a function.
    constant_keyword: []const u8,
    /// The forms accepted, as the refusal of any other names them.
    declaration_forms: []const u8,
    /// How a return type in braces is told from the body's brace
    /// (`annotation_binding.zig`, `body_open`): by the punctuation
    /// before it (TypeScript's `): {` and `Promise<{`), or by the
    /// keyword (Zig's `error{`, `struct {`).
    type_braces: enum { after_type_punctuation, after_type_keyword },
    /// The module a handler imports the SDK from, `worker` and
    /// `action` among it (`sdk_imports_check`): the package's own
    /// name. Empty: the language's handlers are native and take the
    /// project's `worker` by its name (`const worker = t.worker;`).
    sdk_specifier: []const u8,
};

/// Zig adapter.
/// handle: `{ .status = .not_found }` (HandleResult literal) → extracts status name
///   The `{ .status = .` prefix distinguishes struct literal init from field
///   assignment (`order_result.status = .pending` has no leading `{`).
///   Legacy patterns (`read_only(.`, `single(.`) kept for scanner test content.
/// render: `.not_found =>` (switch arm) → extracts status name
pub const zig_adapter = LanguageAdapter{
    .extensions = &.{".zig"},
    .comment_prefix = "//",
    .handle_patterns = &.{
        .{ .prefix = "{ .status = .", .terminators = " ,)};:\t\n" },
        .{ .prefix = "read_only(.", .terminators = ",)};: \t\n" },
        .{ .prefix = "single(.", .terminators = ",)};: \t\n" },
    },
    .render_patterns = &.{
        .{ .prefix = ".", .terminators = " \t\n=>,)", .suffix = "=>" },
    },
    .runtime = .native,
    .export_keyword = "pub",
    .function_keyword = "fn",
    .modifier_keyword = "",
    .constant_keyword = "",
    .declaration_forms = "`pub fn name(`",
    .type_braces = .after_type_keyword,
    .sdk_specifier = "",
};

/// TypeScript adapter.
/// handle: its own returns, each a literal status: `return "not_found"`,
///   `return { status: "not_found" }`, or a conditional of them, read as
///   statements (`annotation_handle_checks.zig`), not by patterns.
/// render: `case "not_found":` or `=== "not_found"` → status names
///
/// `!==` is deliberately excluded. `if (status !== "ok")` is a catch-all
/// that handles every non-ok status in one branch — the scanner can't
/// tell which statuses that branch covers. The developer must write
/// `if (status === "not_found")` for each status so the scanner can
/// verify each one exists.
pub const ts_adapter = LanguageAdapter{
    .extensions = &.{ ".ts", ".js" },
    .comment_prefix = "//",
    // Read as statements, not by patterns (`annotation_handle_checks.zig`).
    .handle_patterns = &.{},
    .render_patterns = &.{
        .{ .prefix = "case \"", .terminators = "\"" },
        .{ .prefix = "=== \"", .terminators = "\"" },
    },
    .runtime = .sidecar,
    .export_keyword = "export",
    .function_keyword = "function",
    .modifier_keyword = "async",
    .constant_keyword = "const",
    .declaration_forms = "`export function name(`, `export async function name(` or " ++
        "`export const name =`",
    .type_braces = .after_type_punctuation,
    // `packages/ts/package.json`'s name, which exports only ".".
    .sdk_specifier = "tigerweb-node",
};

const adapters = [_]LanguageAdapter{ zig_adapter, ts_adapter };

comptime {
    for (adapters) |a| {
        assert(a.extensions.len > 0);
        assert(a.comment_prefix.len > 0);
        // A sidecar's handle is read as statements
        // (`annotation_handle_checks.zig`), a native one by patterns.
        assert((a.runtime == .native) == (a.handle_patterns.len > 0));
        assert(a.render_patterns.len > 0);
        // Runtime is enum-typed (`Runtime`); the type system enforces
        // that it's a valid variant. No length check needed.
        for (a.handle_patterns) |p| assert(p.prefix.len > 0);
        for (a.render_patterns) |p| assert(p.prefix.len > 0);
        // Every language exports and declares a function by a word;
        // a modifier and a constant are optional.
        assert(a.export_keyword.len > 0);
        assert(a.function_keyword.len > 0);
        assert(a.declaration_forms.len > 0);
        assert(!std.mem.eql(u8, a.export_keyword, a.function_keyword));
        // A sidecar's handlers import the SDK; native ones are given it.
        assert((a.runtime == .sidecar) == (a.sdk_specifier.len > 0));
        for (a.sdk_specifier) |char| assert(char != '"' and char != '\'' and char != '/');
    }
}

/// Select adapter based on file extension.
pub fn find_adapter(path: []const u8) ?LanguageAdapter {
    for (adapters) |a| {
        for (a.extensions) |ext| {
            if (std.mem.endsWith(u8, path, ext)) return a;
        }
    }
    return null;
}

// Aliases for tests.
pub const zig_status_patterns = zig_adapter.handle_patterns;

/// Extract status literals from a function body: the bound function's
/// (`Annotation.binding`), as for every other check of a phase's body.
/// Within the body, applies each pattern to extract status names.
///
/// Used for both handle and render extraction — patterns differ.
pub fn extract_statuses_from_body(
    body: []const u8,
    patterns: []const StatusPattern,
) StatusSet {
    var result = StatusSet{};
    for (0..body.len) |pos| {
        for (patterns) |pat| {
            if (!std.mem.startsWith(u8, body[pos..], pat.prefix)) continue;
            const name_start = pos + pat.prefix.len;
            var name_end = name_start;
            while (name_end < body.len) {
                if (is_terminator(body[name_end], pat.terminators)) break;
                const c = body[name_end];
                if (!std.ascii.isAlphanumeric(c) and c != '_') break;
                name_end += 1;
            }
            if (name_end == name_start) continue;
            // If pattern has a suffix, verify it follows the identifier.
            if (pat.suffix) |suffix| {
                var check = name_end;
                while (check < body.len) : (check += 1) {
                    const c = body[check];
                    if (c != ' ' and c != '\t') break;
                }
                if (!std.mem.startsWith(u8, body[check..], suffix)) continue;
            }
            result.add(body[name_start..name_end]);
        }
    }
    return result;
}

/// Extract statuses from a handle() body. Always includes "ok" because
/// HandlerContextType defaults status to .ok — the variant must exist.
/// Bodyless handles (read-only) return only ok, set by the caller.
pub fn extract_statuses_from_handle(
    body: []const u8,
    patterns: []const StatusPattern,
) StatusSet {
    var result = extract_statuses_from_body(body, patterns);
    result.add("ok");
    assert(result.len >= 1); // "ok" was just added
    assert(has_name(&result, "ok")); // pair: add promised, we verify
    return result;
}

fn is_terminator(ch: u8, terminators: []const u8) bool {
    for (terminators) |term| {
        if (ch == term) return true;
    }
    return false;
}

/// Scan a single file's content for annotations: `file_scan`, for the
/// file whose index in the scan's files is `file`. Returns the number of
/// errors found, each added to `diagnostics`.
///
/// All string fields on Annotation (operation, file, route_match.pattern)
/// are duped via the allocator. In main() this is an arena — no individual
/// frees needed. In tests, std.testing.allocator catches leaks.
pub fn scan_file_content(
    allocator: std.mem.Allocator,
    diagnostics: *Diagnostics,
    file: u16,
    content: []const u8,
    prefix: []const u8,
    path: []const u8,
    annotations: *std.ArrayList(Annotation),
) !u32 {
    const adapter = find_adapter(path) orelse unreachable;
    assert(std.mem.eql(u8, prefix, adapter.comment_prefix));
    return file_scan(allocator, diagnostics, file, content, path, annotations);
}

/// One pass over a file, line by line: each annotation, the directives
/// under it, and then what it binds (`annotation_binding.zig`). Under
/// an annotation come only its phase's directives and then its
/// function: a comment that is not one is refused, and so is code that
/// is not a function the build can bind. An annotation followed by the
/// next one, or by the end of the file, binds none: a `[cron]`, always;
/// a `[handle]`, skipped (which operations may skip one is
/// `phases_check`'s); any other is refused. Code that no annotation is
/// over is the file's own, and so is a comment. Returns the number of
/// errors found, each added to `diagnostics`.
pub fn file_scan(
    allocator: std.mem.Allocator,
    diagnostics: *Diagnostics,
    file: u16,
    content: []const u8,
    path: []const u8,
    annotations: *std.ArrayList(Annotation),
) !u32 {
    assert(content.len <= std.math.maxInt(u32));
    const adapter = find_adapter(path) orelse unreachable;
    const errors_before = diagnostics.errors_total;
    var walk: Walk = .{
        .allocator = allocator,
        .diagnostics = diagnostics,
        .file = file,
        .content = content,
        .path = path,
        .adapter = adapter,
        .annotations = annotations,
    };
    var lines = std.mem.splitScalar(u8, content, '\n');
    var line_number: u32 = 0;
    var line_start: usize = 0;
    while (lines.next()) |line| {
        line_number += 1;
        const offset = line_start;
        line_start += line.len + 1;
        const code = std.mem.trimLeft(u8, line, &std.ascii.whitespace);
        if (code.len == 0) continue;
        if (parse_annotation(line, adapter.comment_prefix)) |found| {
            try walk.annotation_take(found.phase, line, found.operation, line_number, offset);
        } else if (is_comment(line, adapter.comment_prefix)) {
            try walk.comment_take(line, offset);
        } else {
            try walk.code_take(line_number, offset + (line.len - code.len));
        }
    }
    try walk.unbound_take();
    assert(walk.pending == null);
    assert(diagnostics.errors_total >= errors_before);
    return diagnostics.errors_total - errors_before;
}

/// An annotation the walk has read, and the directives read under it,
/// until it reads what the annotation binds.
const Pending = struct {
    phase: Phase,
    /// A slice of the content, duped when registered.
    operation: []const u8,
    line: u32,
    /// The annotation's text, `[phase] .operation`.
    span: Span,
    match: ?RouteMatch = null,
    params: [max_annotation_param_hints]?ParamHint = .{null} ** max_annotation_param_hints,
    param_count: u8 = 0,
    timeout: PendingTimeout = .{},
    failed: PendingFailed = .{},
    every: PendingEvery = .{},
    live: PendingLive = .{},
    /// `Annotation.directive_refused`.
    directive_refused: bool = false,
};

/// The text of the annotation on `line` (a slice of `content`): from its
/// `[` to the end of the operation's name (a slice of the line).
fn annotation_span(content: []const u8, line: []const u8, operation: []const u8) Span {
    const open = std.mem.indexOfScalar(u8, line, '[').?;
    const operation_span = Span.of(content, operation);
    const start = Span.of(content, line[open..]).start;
    assert(start < operation_span.start);
    return .{ .start = start, .end = operation_span.end };
}

/// `file_scan`'s state.
const Walk = struct {
    allocator: std.mem.Allocator,
    diagnostics: *Diagnostics,
    file: u16,
    content: []const u8,
    path: []const u8,
    adapter: LanguageAdapter,
    annotations: *std.ArrayList(Annotation),
    pending: ?Pending = null,
    /// Past the last function bound in the file, and its annotation's
    /// index in `annotations`: an annotation before it is inside that
    /// function.
    bound_end: u32 = 0,
    bound_index: ?usize = null,

    /// A diagnostic in this file, under the pending annotation if any.
    fn refuse(walk: *Walk, kind: Kind, span: Span, name: []const u8) void {
        const under: ?Span = if (walk.pending) |pending| pending.span else null;
        walk.diagnostics.add(diagnostic.make(kind, walk.file, span, .{
            .annotation = under,
            .name = name,
        }));
    }

    /// The comment `line`, without the space around it.
    fn comment_span(walk: *const Walk, line: []const u8) Span {
        return Span.of(walk.content, std.mem.trim(u8, line, " \t\r"));
    }

    fn annotation_take(
        walk: *Walk,
        phase: Phase,
        line: []const u8,
        operation: []const u8,
        line_number: u32,
        offset: usize,
    ) !void {
        const span = annotation_span(walk.content, line, operation);
        if (offset < walk.bound_end) {
            assert(walk.pending == null);
            const bound = walk.annotations.items[walk.bound_index.?];
            assert(line_number > bound.line);
            walk.diagnostics.add(diagnostic.make(.annotation_inside_function, walk.file, span, .{
                .annotation = span,
                .name = bound.binding.function.name,
                .related = .{ .file = walk.file, .span = bound.span },
            }));
            return;
        }
        try walk.unbound_take();
        assert(walk.pending == null);
        walk.pending = .{
            .phase = phase,
            .operation = operation,
            .line = line_number,
            .span = span,
        };
    }

    /// A comment under an annotation is one of its directives, or it is
    /// refused (the annotation is not). Anywhere else it is the file's
    /// own, but for a `// match`, which is a route's.
    fn comment_take(walk: *Walk, line: []const u8, offset: usize) !void {
        const prefix = walk.adapter.comment_prefix;
        const pending = if (walk.pending) |*pending| pending else {
            if (offset < walk.bound_end) return;
            if (parse_match_directive(line, prefix) == null) return;
            walk.refuse(.match_without_route, walk.comment_span(line), "");
            return;
        };
        const word = annotation_binding.directive_first_word(line, prefix);
        for (annotation_binding.phase_directives(pending.phase)) |directive| {
            if (!std.mem.eql(u8, word, annotation_binding.directive_word(directive))) continue;
            const errors_before = walk.diagnostics.errors_total;
            try walk.directive_take(pending, directive, line);
            if (walk.diagnostics.errors_total > errors_before) pending.directive_refused = true;
            return;
        }
        // The annotation stays: what follows it is read as if the comment
        // were not there, so that the one mistake is the one error.
        walk.refuse(.comment_under_annotation, walk.comment_span(line), "");
        pending.directive_refused = true;
    }

    /// A directive of the pending annotation's phase, read strictly:
    /// one not written as the build reads it is refused.
    fn directive_take(
        walk: *Walk,
        pending: *Pending,
        directive: annotation_binding.Directive,
        line: []const u8,
    ) !void {
        const prefix = walk.adapter.comment_prefix;
        const context: DirectiveContext = .{
            .file = walk.file,
            .content = walk.content,
            .line = line,
            .phase = pending.phase,
            .annotation = pending.span,
        };
        const diagnostics = walk.diagnostics;
        switch (directive) {
            .match => try walk.match_take(pending, line),
            .query => try walk.query_take(pending, line),
            .param => {
                const param = parse_param_directive(line, prefix) orelse {
                    walk.refuse(.param_malformed, walk.comment_span(line), "");
                    return;
                };
                if (pending.param_count < pending.params.len) {
                    pending.params[pending.param_count] = .{
                        .source = .json_array,
                        .field = param.field,
                        .subfield = param.subfield,
                    };
                    pending.param_count += 1;
                }
            },
            // Each of these parsers reads any comment whose first word is
            // its directive's: what follows the word is checked by its take.
            .live => live_directive_take(
                diagnostics,
                context,
                parse_live_directive(line, prefix).?,
                &pending.live,
            ),
            .timeout => timeout_directive_take(
                diagnostics,
                context,
                parse_timeout_directive(line, prefix).?,
                &pending.timeout,
            ),
            .failed => failed_directive_take(
                diagnostics,
                context,
                parse_failed_directive(line, prefix).?,
                &pending.failed,
            ),
            .every => every_directive_take(
                diagnostics,
                context,
                parse_every_directive(line, prefix).?,
                &pending.every,
            ),
        }
    }

    /// `// match METHOD /pattern`, once.
    fn match_take(walk: *Walk, pending: *Pending, line: []const u8) !void {
        const found = parse_match_directive(line, walk.adapter.comment_prefix) orelse {
            walk.refuse(.match_malformed, walk.comment_span(line), "");
            return;
        };
        if (pending.match != null) {
            walk.refuse(.match_repeated, walk.comment_span(line), "");
            return;
        }
        if (validate_route_pattern(found.pattern)) |kind| {
            walk.refuse(kind, Span.of(walk.content, found.pattern), "");
            return;
        }
        pending.match = .{
            .method = found.method,
            .pattern = try walk.allocator.dupe(u8, found.pattern),
            .span = walk.comment_span(line),
        };
    }

    /// `// query name`, after the `// match` whose query it names.
    fn query_take(walk: *Walk, pending: *Pending, line: []const u8) !void {
        const name = parse_query_directive(line, walk.adapter.comment_prefix) orelse {
            walk.refuse(.query_malformed, walk.comment_span(line), "");
            return;
        };
        const match = if (pending.match) |*match| match else {
            walk.refuse(.query_before_match, walk.comment_span(line), "");
            return;
        };
        if (match.query_params.len >= RouteMatch.max_query_params) {
            walk.refuse(.query_too_many, walk.comment_span(line), "");
            return;
        }
        const owned = try walk.allocator.dupe(u8, name);
        errdefer walk.allocator.free(owned);
        try match.query_add(walk.allocator, owned);
    }

    /// Code under an annotation is its function, or is refused (the
    /// annotation is registered as refused, `Binding.refused`). Under a
    /// `[cron]`, which annotates none, it is the file's own.
    fn code_take(walk: *Walk, line_number: u32, start: usize) !void {
        const pending = walk.pending orelse return;
        if (pending.phase == .cron) {
            try walk.unbound_take();
            return;
        }
        const parsed = annotation_binding.declaration_parse(
            walk.content,
            @intCast(start),
            line_number,
            walk.adapter,
        );
        const function = switch (parsed) {
            .function => |function| function,
            .refused => |refusal| {
                const line_end = std.mem.indexOfScalarPos(u8, walk.content, start, '\n') orelse
                    walk.content.len;
                const place = annotation_binding.refusal_place(
                    walk.content,
                    walk.content[start..line_end],
                    refusal,
                    walk.adapter,
                );
                walk.refuse(annotation_binding.refusal_kind(refusal), place.span, place.name);
                try walk.register(.refused);
                return;
            },
        };
        assert(function.line == line_number);
        assert(function.declaration.start == start);
        try walk.register(.{ .function = function });
        walk.bound_end = function.declaration.end;
        walk.bound_index = walk.annotations.items.len - 1;
        assert(walk.bound_end > start);
    }

    /// The pending annotation binds no function: the next annotation, or
    /// the end of the file, follows it.
    fn unbound_take(walk: *Walk) !void {
        const pending = walk.pending orelse return;
        switch (pending.phase) {
            .cron => {
                assert(pending.match == null);
                try cron_take(walk.allocator, walk.diagnostics, .{
                    .phase = .cron,
                    .operation = pending.operation,
                    .file = walk.path,
                    .line = pending.line,
                    .file_index = walk.file,
                    .span = pending.span,
                    .binding = .none,
                    .directive_refused = pending.directive_refused,
                }, pending.every, walk.annotations);
                walk.pending = null;
            },
            .execute => try walk.register(.skipped),
            .translate, .prefetch, .render, .worker => {
                walk.refuse(.annotation_without_function, pending.span, "");
                try walk.register(.refused);
            },
        }
        assert(walk.pending == null);
    }

    fn register(walk: *Walk, binding: Binding) !void {
        const pending = walk.pending.?;
        switch (binding) {
            .none => unreachable,
            .skipped => assert(pending.phase == .execute),
            .function, .refused => assert(pending.phase != .cron),
        }
        if (pending.phase == .worker) walk.worker_directives_check(pending);
        const failed: ?[]const u8 = if (pending.failed.operation) |operation|
            try walk.allocator.dupe(u8, operation)
        else
            null;
        assert((pending.failed.operation == null) == (pending.failed.span == null));
        try walk.annotations.append(.{
            .phase = pending.phase,
            .operation = try walk.allocator.dupe(u8, pending.operation),
            .file = try walk.allocator.dupe(u8, walk.path),
            .line = pending.line,
            .file_index = walk.file,
            .span = pending.span,
            .binding = binding,
            .route_match = pending.match,
            .param_hints = pending.params,
            .param_hint_count = pending.param_count,
            .timeout_ms = pending.timeout.timeout_ms,
            .failed = failed,
            .failed_span = pending.failed.span,
            .live = pending.live.live,
            .directive_refused = pending.directive_refused,
        });
        walk.pending = null;
    }

    /// A `[worker]` says how long a run of it may take and what runs
    /// when one fails: neither has a default. One refused was refused
    /// when it was read (`directive_take`). The worker is registered
    /// either way, so that what names it is checked against it, and
    /// nothing is emitted for a scan with an error.
    fn worker_directives_check(walk: *Walk, pending: Pending) void {
        assert(pending.phase == .worker);
        if (pending.timeout.timeout_ms != null) assert(pending.timeout.seen);
        if (pending.failed.operation != null) assert(pending.failed.seen);
        // A refused comment may be the directive, mistyped.
        if (pending.directive_refused) return;
        if (!pending.timeout.seen) walk.refuse(.worker_timeout_missing, pending.span, "");
        if (!pending.failed.seen) walk.refuse(.worker_failed_missing, pending.span, "");
    }
};

// =====================================================================
// Binding: the function under an annotation
//
// An annotation binds the function declared on the first line under it
// and its directives (`file_scan`, `annotation_binding.zig`). The name
// must be on that line, and exported: the adapter imports the function
// by that name, from whichever file the phase is in, so that two
// operations may share a file and one operation's phases may be in
// several. The name is not checked against the phase's: a handler file
// names its functions as it likes.
// =====================================================================

/// What a declaration line says of the function on it.
pub const FunctionDeclared = struct {
    /// A slice of the line.
    name: []const u8,
    /// Whether the declaration begins with the adapter's export keyword.
    exported: bool,
};

/// The function declared on `line`, as `adapter` writes one:
/// `[export] [modifier] function name(` (or `name<`), or
/// `[export] constant name =` (or `name:`). Anything else (a default
/// export, `let`, a generator, a class, a decorator, a doc comment, an
/// export list, a name on a later line) is not a function the build can
/// name, and is refused as one.
pub fn function_declared(
    line: []const u8,
    adapter: LanguageAdapter,
) error{NotAFunction}!FunctionDeclared {
    assert(adapter.export_keyword.len > 0);
    assert(adapter.function_keyword.len > 0);
    var pos: usize = 0;
    var word = declaration_word(line, &pos);
    const exported = std.mem.eql(u8, word, adapter.export_keyword);
    if (exported) word = declaration_word(line, &pos);
    // A modifier (`async`) is of a function only: `async const` is not
    // a declaration.
    const modified = adapter.modifier_keyword.len > 0 and
        std.mem.eql(u8, word, adapter.modifier_keyword);
    if (modified) word = declaration_word(line, &pos);
    const function = std.mem.eql(u8, word, adapter.function_keyword);
    const constant = !modified and adapter.constant_keyword.len > 0 and
        std.mem.eql(u8, word, adapter.constant_keyword);
    if (!function and !constant) return error.NotAFunction;
    assert(function != constant);

    // The keyword, a space or a tab, then the name: `function*` and
    // `function` at the end of the line are not.
    if (pos == line.len) return error.NotAFunction;
    if (line[pos] != ' ' and line[pos] != '\t') return error.NotAFunction;
    const name = declaration_word(line, &pos);
    if (name.len == 0) return error.NotAFunction;
    if (std.ascii.isDigit(name[0])) return error.NotAFunction;

    while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) pos += 1;
    if (pos == line.len) return error.NotAFunction;
    const follows: []const u8 = if (function) "(<" else "=:";
    if (std.mem.indexOfScalar(u8, follows, line[pos]) == null) return error.NotAFunction;

    assert(name.len > 0);
    assert(is_identifier_char(name[0]));
    return .{ .name = name, .exported = exported };
}

/// The word at `pos.*` in a declaration line, past the spaces and tabs
/// before it: its identifier characters, empty where there are none.
/// `pos.*` is left past the word.
fn declaration_word(line: []const u8, pos: *usize) []const u8 {
    assert(pos.* <= line.len);
    while (pos.* < line.len and (line[pos.*] == ' ' or line[pos.*] == '\t')) pos.* += 1;
    const start = pos.*;
    while (pos.* < line.len and is_identifier_char(line[pos.*])) pos.* += 1;
    assert(start <= pos.*);
    assert(pos.* <= line.len);
    return line[start..pos.*];
}

/// Each phase of an operation is written once: of two, the build could
/// not say which runs. Two functions bound in one file are two
/// (`file_scan` reads on past the end of each it binds). The second is
/// refused, pointing at the first.
pub fn duplicate_check(diagnostics: *Diagnostics, annotations: []const Annotation) void {
    for (annotations, 0..) |a, i| {
        for (annotations[i + 1 ..]) |b| {
            if (a.binding == .function and b.binding == .function and
                std.mem.eql(u8, a.file, b.file))
            {
                const a_declaration = a.binding.function.declaration;
                const b_declaration = b.binding.function.declaration;
                assert(a_declaration.end <= b_declaration.start or
                    b_declaration.end <= a_declaration.start);
            }
            if (a.phase == b.phase and std.mem.eql(u8, a.operation, b.operation)) {
                diagnostics.add(diagnostic.make(.phase_repeated, b.file_index, b.span, .{
                    .annotation = b.span,
                    .name = user_phase_name(b.phase),
                    .related = .{ .file = a.file_index, .span = a.span },
                }));
            }
        }
    }
}

/// What the walk's annotations may not be, across files and
/// operations, once every file is read: a phase written twice, an
/// operation in two languages, a method and path two operations share,
/// each operation's phases against its kind, what each worker
/// names, and the crons. Returns what the workers name (`targets`).
/// Each refused is added to `diagnostics`.
pub fn operations_check(
    allocator: std.mem.Allocator,
    diagnostics: *Diagnostics,
    annotations: []const Annotation,
    files: []const FileRecord,
) ![]const WorkerTarget {
    // Each annotation bound the function under it, by its name, as the
    // walk read it (`file_scan`): the adapter imports that name,
    // whichever file the phase is in. Then what annotations may not
    // share: a phase of an operation.
    duplicate_check(diagnostics, annotations);

    // Cross-handler runtime consistency: all phases of one operation must
    // share a runtime. An operation's phases may be in several files
    // (each annotation binds the function under it, `file_scan`),
    // and nothing else keeps those files in one language, so this check
    // is what does: the dispatcher table relies on the invariant.
    for (annotations, 0..) |a, i| {
        const a_adapter = find_adapter(a.file) orelse unreachable;
        for (annotations[i + 1 ..]) |b| {
            if (!std.mem.eql(u8, a.operation, b.operation)) continue;
            const b_adapter = find_adapter(b.file) orelse unreachable;
            if (a_adapter.runtime != b_adapter.runtime) {
                const language: []const u8 = switch (b_adapter.runtime) {
                    .native => "Zig",
                    .sidecar => "TypeScript",
                };
                const kind: Kind = .action_in_two_languages;
                diagnostics.add(diagnostic.make(kind, b.file_index, b.span, .{
                    .annotation = b.span,
                    .name = language,
                    .related = .{ .file = a.file_index, .span = a.span },
                }));
            }
        }
    }

    // Two operations on one method and path: refused. One method and
    // path is one operation, whose `route` reads what tells requests
    // apart (a query parameter, the body). Two patterns that differ can
    // still both match a request (`/products/new`, `/products/:id`):
    // the server's guess, the sidecar's reroute and, in a Zig project,
    // `handler_route`'s assertion under `constants.verify` stay for
    // those.
    for (annotations, 0..) |a, i| {
        const a_match = a.route_match orelse continue;
        for (annotations[i + 1 ..]) |b| {
            const b_match = b.route_match orelse continue;
            const same_method = a_match.method == b_match.method;
            const same_pattern = std.mem.eql(u8, a_match.pattern, b_match.pattern);
            if (same_method and same_pattern) {
                diagnostics.add(diagnostic.make(.route_shared, b.file_index, b_match.span, .{
                    .annotation = b.span,
                    .name = a.operation,
                    .related = .{ .file = a.file_index, .span = a_match.span },
                }));
            }
        }
    }

    // What the workers name: each one's `// failed`, and each
    // `action.<name>(` of its body. An operation a worker names that
    // has no route is submitted, which is a kind of its own.
    const targets = try worker_targets(allocator, annotations, files);

    // Check exhaustiveness — four handler patterns:
    // HTTP operations: [route] + [prefetch] + [handle] + [render]
    // Workers: [worker]
    // Cron operations: [cron] + [prefetch] + [handle]
    // Submitted operations (a worker names them, no route): [prefetch] + [handle]
    //
    // The scanner discovers operations from annotations, so the check is
    // per operation, of what its kind needs (`phases_check`). Where a
    // cron's phases are written, and how many crons, is `cron_check`'s;
    // what a worker may name, `worker_targets_check`'s.
    annotation_binding.phases_check(diagnostics, annotations, targets);
    annotation_binding.worker_targets_check(diagnostics, annotations, targets);
    cron_check(diagnostics, annotations);
    return targets;
}

/// Options for the scanner — used both by main() and by in-process callers (cli.zig).
pub const ScanOptions = struct {
    scan_dir: []const u8,
    /// The manifest, written with the project file (`generated_write`).
    manifest_path: ?[]const u8 = null,
    /// The project file (see `generated_write`). Needs the registry and
    /// the manifest's path: the two are written together.
    project_zig_path: ?[]const u8 = null,
    registry_path: ?[]const u8 = null,
    /// Fail instead of writing when the scan would add to the registry.
    /// For CI: a registry change must arrive as a reviewed diff.
    registry_check: bool = false,
    /// The project's body limit (`body_max` in `.tigerweb`), in bytes:
    /// both the request body limit and the message body limit
    /// (`src/app.zig`). Null: the framework's default, and nothing is
    /// written for it. The caller has checked it is in the range.
    body_max: ?u32 = null,
    /// The client's checks, and the copy of the handlers that runs
    /// (`annotation_client.zig`): `tiger-web build` and `dev` give it.
    /// Null: neither, as for the repository's own scans.
    client: ?annotation_client.Options = null,
    /// The directory that holds the project's `schema.sql` and
    /// `migrations/` (`annotation_migrations.zig`): `.` for a project,
    /// another for the repository's Zig shop. Null: its tables are not
    /// read, and the project file says nothing of them, which is a
    /// project with no tables.
    schema_dir: ?[]const u8 = null,
};

/// After a scan given `client`, once the project's build hook has
/// written what imports the copy of the handlers: the copy and the
/// client file the scan made are put in place
/// (`annotation_client.swap`).
pub const client_swap = annotation_client.swap;

/// The scanner as a program of its own (`zig build scan`). Its exit
/// code is what `main` returns: nothing below it ends the process.
pub fn main() !u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const allocator = arena.allocator();

    var args = std.process.args();
    _ = args.skip(); // binary name

    const scan_dir = args.next() orelse {
        std.debug.print("Usage: annotation-scanner <directory> [--registry=<operations.json>] " ++
            "[--project-zig=<project.generated.zig> --manifest=<manifest.json>]\n", .{});
        return 1;
    };

    var opts = ScanOptions{ .scan_dir = scan_dir };
    while (args.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--manifest=")) {
            opts.manifest_path = arg[11..];
        } else if (std.mem.startsWith(u8, arg, "--project-zig=")) {
            opts.project_zig_path = arg["--project-zig=".len..];
        } else if (std.mem.startsWith(u8, arg, "--registry=")) {
            opts.registry_path = arg[11..];
        } else if (std.mem.startsWith(u8, arg, "--schema=")) {
            opts.schema_dir = arg["--schema=".len..];
        } else if (std.mem.eql(u8, arg, "--registry-check")) {
            opts.registry_check = true;
        }
    }

    scan(allocator, opts) catch |err| switch (err) {
        error.BuildRefused => return 1,
        else => return err,
    };
    return 0;
}

/// Run the annotation scanner with the given options.
/// Callable in-process from cli.zig (no process args dependency).
///
/// `error.BuildRefused`: the project is refused, and why has been
/// written. It is returned, never the process ended: `tiger-web dev`
/// calls this with a server and a sidecar running, which an exit here
/// would leave behind (`zig build tidy` refuses a call that ends the
/// process outside the programs' entry files).
pub fn scan(allocator: std.mem.Allocator, opts: ScanOptions) !void {
    const scan_dir = opts.scan_dir;
    const manifest_path = opts.manifest_path;
    const project_zig_path = opts.project_zig_path;
    const registry_path = opts.registry_path;
    const stderr = std.io.getStdErr().writer();

    if ((project_zig_path == null) != (manifest_path == null)) {
        try stderr.print("error: --project-zig and --manifest are written together, " ++
            "each with the digest of both: give both or neither\n", .{});
        return error.BuildRefused;
    }

    var annotations = std.ArrayList(Annotation).init(allocator);
    defer annotations.deinit();

    // File records — kept alive in the arena for status extraction pass.
    var files = std.ArrayList(FileRecord).init(allocator);
    defer files.deinit();

    // The errors about the developer's code, written together at the end
    // (`diagnostics_report`). `errors` counts the plain ones: a file that
    // cannot be read.
    var diagnostics: Diagnostics = .{};
    var errors: u32 = 0;

    // Scan all files recursively.
    {
        var dir = std.fs.cwd().openDir(scan_dir, .{ .iterate = true }) catch |err| {
            try stderr.print("error: cannot open directory '{s}': {}\n", .{ scan_dir, err });
            return error.BuildRefused;
        };
        defer dir.close();

        // Strip trailing slash from scan_dir to avoid double-slash in paths.
        const dir_name = if (scan_dir.len > 0 and scan_dir[scan_dir.len - 1] == '/')
            scan_dir[0 .. scan_dir.len - 1]
        else
            scan_dir;

        // The files in order of their paths, not in the order the file
        // system lists them (which differs from one machine to another):
        // what the build says, and where, is the same everywhere. A check
        // that names "the first" of several (the first worker, an
        // operation's first annotation) names the same one.
        var walker = try dir.walk(allocator);
        defer walker.deinit();

        var entries = std.ArrayList([]const u8).init(allocator);
        defer entries.deinit();

        while (try walker.next()) |entry| {
            if (entry.kind != .file) continue;
            if (comment_prefix(entry.basename) == null) continue;
            // The walker reuses its buffer: the path is copied.
            try entries.append(try allocator.dupe(u8, entry.path));
        }
        std.mem.sort([]const u8, entries.items, {}, string_less);

        for (entries.items) |entry_path| {
            const prefix = comment_prefix(std.fs.path.basename(entry_path)).?;

            const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_name, entry_path });

            const content = dir.readFileAlloc(allocator, entry_path, 1024 * 1024) catch |err| {
                try stderr.print("error: cannot read '{s}': {}\n", .{ path, err });
                errors += 1;
                continue;
            };

            if (files.items.len == diagnostic.files_max) {
                try stderr.print("error: more than {d} handler files under '{s}'\n", .{
                    diagnostic.files_max, scan_dir,
                });
                return error.BuildRefused;
            }
            try files.append(.{ .path = path, .content = content });

            _ = try scan_file_content(
                allocator,
                &diagnostics,
                @intCast(files.items.len - 1),
                content,
                prefix,
                path,
                &annotations,
            );
        }
    }

    const targets = try operations_check(
        allocator,
        &diagnostics,
        annotations.items,
        files.items,
    );

    // --- Status exhaustiveness check ---
    //
    // For each operation, extract status literals from [handle] body and
    // handled statuses from [render] body. Error if render doesn't cover
    // every status that handle can return. Same check for all languages.
    //
    // op_statuses collects handle statuses for the manifest only —
    // the exhaustiveness check uses local variables directly.
    var op_statuses = std.ArrayList(OperationStatuses).init(allocator);
    defer {
        for (op_statuses.items) |operation| allocator.free(operation.statuses);
        op_statuses.deinit();
    }

    for (annotations.items) |ann| {
        if (ann.phase != .execute) continue;

        // find_adapter null is unreachable: annotations are only collected
        // through scan_file_content which proceeds only if comment_prefix(path)
        // returns non-null. The comptime check at adapters[] declaration
        // ensures comment_prefix-recognized extensions ⊆ adapter-recognized
        // extensions, so any file in `annotations` has a matching adapter.
        const adapter = find_adapter(ann.file) orelse unreachable;

        const function = switch (ann.binding) {
            .function => |function| function,
            // Only a [cron] binds none.
            .none => unreachable,
            // Said already; the build stops before the statuses are
            // listed.
            .refused => continue,
            .skipped => {
                // Bodyless handle — read-only, only status is ok.
                var ss = StatusSet{};
                ss.add("ok");
                try op_statuses.append(.{
                    .operation = ann.operation,
                    .statuses = try ss.owned(allocator),
                });
                continue;
            },
        };

        // File content must exist — stored in the same scan pass that registered this annotation.
        const content = for (files.items) |f| {
            if (std.mem.eql(u8, f.path, ann.file)) break f.content;
        } else unreachable;

        // A sidecar's handle is read as statements: its own returns,
        // each a literal status (`annotation_handle_checks.zig`). A Zig
        // handle's status is its enum's, which its compiler checks.
        const handle_statuses = switch (adapter.runtime) {
            .native => statuses: {
                annotation_get_writes.check(
                    &diagnostics,
                    annotations.items,
                    ann,
                    content,
                    null,
                    adapter.comment_prefix,
                );
                break :statuses extract_statuses_from_handle(
                    function.body.text(content),
                    adapter.handle_patterns,
                );
            },
            .sidecar => statuses: {
                var code = try handle_checks.handle_read(
                    allocator,
                    content,
                    function,
                    adapter.comment_prefix,
                );
                defer code.deinit();

                try handle_checks.return_missing_check(
                    &diagnostics,
                    allocator,
                    ann,
                    content,
                    &code,
                );
                annotation_get_writes.check(
                    &diagnostics,
                    annotations.items,
                    ann,
                    content,
                    &code,
                    adapter.comment_prefix,
                );
                handle_checks.refusal_after_write_check(&diagnostics, ann, content, &code);
                handle_checks.write_rows_check(
                    &diagnostics,
                    ann,
                    content,
                    &code,
                    adapter.comment_prefix,
                );
                break :statuses handle_checks.handle_statuses(&diagnostics, ann, content, &code);
            },
        };
        try op_statuses.append(.{
            .operation = ann.operation,
            .statuses = try handle_statuses.owned(allocator),
        });

        // Single-status handlers (just ok) don't need a switch in render —
        // there's only one outcome, so the render body handles it implicitly.
        if (handle_statuses.len <= 1) continue;

        // Find the matching [render] annotation for this operation. A
        // worker's and a cron's handle have none (`phases_check`), and
        // no other phase that must cover their statuses. A request's
        // missing render is caught by the exhaustiveness check above.
        const render_ann = for (annotations.items) |r| {
            if (r.phase == .render and std.mem.eql(u8, r.operation, ann.operation)) break r;
        } else continue;

        // A render binds its function, or was refused (`file_scan`):
        // a refused one is said already, and has no body to read.
        const render_function = switch (render_ann.binding) {
            .function => |render| render,
            .refused => continue,
            .none, .skipped => unreachable,
        };

        // Render file content must exist — same scan pass stored all file contents.
        const render_content = for (files.items) |f| {
            if (std.mem.eql(u8, f.path, render_ann.file)) break f.content;
        } else unreachable;

        // find_adapter null is unreachable — see explanation at line 1198.
        const render_adapter = find_adapter(render_ann.file) orelse unreachable;
        const render_statuses = extract_statuses_from_body(
            render_function.body.text(render_content),
            render_adapter.render_patterns,
        );

        // Check: every handle status must be handled in render.
        for (0..handle_statuses.len) |status_index| {
            const status = handle_statuses.get(status_index);
            if (has_name(&render_statuses, status)) continue;
            diagnostics.add(diagnostic.make(
                .render_status_missing,
                render_ann.file_index,
                render_ann.span,
                .{
                    .annotation = render_ann.span,
                    .name = status,
                    .related = status_returned(ann, content, status),
                },
            ));
        }
    }

    // --- Dispatch validation ---
    //
    // A [handle] that calls `worker.<name>(` names a worker: there has
    // to be a `[worker] .<name>`. The call is the declaration; there is
    // no second list to keep in step with it. Only a [handle] can
    // dispatch: what it dispatches is committed with its writes, and no
    // other phase has writes. Where else the name `worker` appears in
    // a file is `worker_uses_check`'s; where `operation` does,
    // `operation_uses_check`'s, which keeps every operation a worker
    // names one the build reads (`worker_targets`). Both read a bare
    // word as the SDK's because its module is imported only by name
    // (`sdk_imports_check`).
    for (files.items, 0..) |file, index| {
        const file_index: u16 = @intCast(index);
        sdk_imports_check(&diagnostics, file_index, file);
        worker_uses_check(&diagnostics, file_index, file, annotations.items);
        operation_uses_check(&diagnostics, file_index, file, annotations.items);
        render_list_imports_check(&diagnostics, file_index, file, annotations.items);
    }
    for (annotations.items) |ann| {
        if (ann.phase != .execute) continue;
        const function = switch (ann.binding) {
            .function => |function| function,
            .none, .skipped, .refused => continue,
        };

        const content = for (files.items) |f| {
            if (std.mem.eql(u8, f.path, ann.file)) break f.content;
        } else continue;

        const line_comment = comment_prefix(ann.file) orelse continue;
        const body = function.body.text(content);
        var calls = PrimitiveCallIterator{
            .tokens = .{ .body = body, .line_comment = line_comment },
            .word = primitive_worker,
        };
        while (calls.next()) |name| {
            if (worker_declared(annotations.items, name)) continue;
            diagnostics.add(diagnostic.make(.worker_not_declared, ann.file_index, Span.of(
                content,
                name,
            ), .{ .annotation = ann.span, .name = name }));
        }
    }

    // --- A worker's reads ---
    //
    // A worker reads one query after another, through `db`, with SQL
    // written out (`worker_reads_check`): the rule a prefetch's SQL
    // holds to.
    for (annotations.items) |ann| {
        if (ann.phase != .worker) continue;
        // A refused [worker] has no body to read.
        if (ann.binding == .refused) continue;
        const content = files.items[ann.file_index].content;
        // find_adapter null is unreachable, as in the SQL validation.
        const adapter = find_adapter(ann.file) orelse unreachable;
        worker_reads_check(&diagnostics, ann, content, adapter.comment_prefix);
    }

    // --- What a render writes on ---
    //
    // A sidecar's render writes its answer on its second parameter,
    // `page`, the name the build reads its calls by
    // (`render_page_check`).
    for (annotations.items) |ann| {
        if (ann.phase != .render) continue;
        render_page_check(&diagnostics, ann, files.items[ann.file_index].content);
    }

    // --- Synchronous phases ---
    //
    // A sidecar handler's route, handle and render are not `async`
    // ("What a sidecar handler's `route`, `handle` and `render` may
    // be"). A prefetch is checked with its declarations, below; a
    // worker is async and is not one of them.
    for (annotations.items) |ann| {
        const function = switch (ann.binding) {
            .function => |function| function,
            .none, .skipped, .refused => continue,
        };
        switch (ann.phase) {
            .translate, .execute, .render => {},
            .prefetch, .worker, .cron => continue,
        }

        const content = for (files.items) |f| {
            if (std.mem.eql(u8, f.path, ann.file)) break f.content;
        } else continue;

        // find_adapter null is unreachable, as in the SQL validation.
        const adapter = find_adapter(ann.file) orelse unreachable;
        if (adapter.runtime != .sidecar) continue;

        const header = function.header.text(content);
        if (!declaration_async(header, adapter.comment_prefix)) continue;
        const span = body_checks.declaration_async_span(
            content,
            function.header,
            adapter.comment_prefix,
        );
        diagnostics.add(diagnostic.make(synchronous_kind(ann.phase), ann.file_index, span, .{
            .annotation = ann.span,
        }));
    }

    // --- Deterministic phases ---
    //
    // A sidecar handler's route, prefetch, handle and render call
    // nothing that differs between two runs of the operation ("What a
    // sidecar handler may not call").
    for (files.items, 0..) |file, index| {
        nondeterminism_check(&diagnostics, @intCast(index), file, annotations.items);
    }

    // --- SQL validation ---
    //
    // Extract SQL string literals from prefetch/handle/render bodies.
    // Prefetch and render must be SELECT. Handle must be INSERT/UPDATE/DELETE.
    // Build-time enforcement of read/write separation — same guarantee as
    // Zig-native ReadView/WriteView but via source text scanning.
    for (annotations.items) |ann| {
        const function = switch (ann.binding) {
            .function => |function| function,
            .none, .skipped, .refused => continue,
        };

        const content = for (files.items) |f| {
            if (std.mem.eql(u8, f.path, ann.file)) break f.content;
        } else continue;

        // find_adapter null is unreachable — see explanation at line 1198.
        const adapter = find_adapter(ann.file) orelse unreachable;
        const quote = adapter.sql_quote;

        switch (ann.phase) {
            .prefetch => {
                // A sidecar handler's prefetch declares; it does not
                // read or wait.
                var declared_keys: []const PrefetchKey = &.{};
                var declared_ok = adapter.runtime == .sidecar;
                const reading = annotation_binding.prefetch_reading(function, content);
                if (adapter.runtime == .sidecar) {
                    if (body_checks.prefetch_parameter_misnamed(reading.header)) |misnamed| {
                        const header = Span.of(content, reading.header);
                        diagnostics.add(diagnostic.make(.prefetch_parameters, ann.file_index, .{
                            .start = header.start + @as(u32, @intCast(misnamed.start)),
                            .end = header.start + @as(u32, @intCast(misnamed.end)),
                        }, .{ .annotation = ann.span }));
                        declared_ok = false;
                    }
                    const declared_read = prefetch_declared(
                        reading.header,
                        reading.body,
                        adapter.comment_prefix,
                    );
                    if (declared_read) |declared| {
                        declared_keys = try allocator.dupe(
                            PrefetchKey,
                            declared.keys[0..declared.count],
                        );
                    } else |err| {
                        // An async prefetch points at its `async`, as an
                        // async route, handle or render does; the rest
                        // of the contract is the whole function's.
                        const kind = prefetch_contract_kind(err);
                        const span = switch (err) {
                            error.Async => body_checks.declaration_async_span(
                                content,
                                function.header,
                                adapter.comment_prefix,
                            ),
                            else => ann.span,
                        };
                        diagnostics.add(diagnostic.make(kind, ann.file_index, span, .{
                            .annotation = ann.span,
                        }));
                        declared_ok = false;
                    }
                }

                // A Zig prefetch prefetches for itself, in process: its
                // SQL is its project's constants (`sql.zig`), which its
                // compiler checks are there, and the strings of its body
                // that begin as SQL are held to a read.
                if (adapter.runtime == .native) {
                    var sql_iter = SqlStringIterator.init(content, function.body, quote);
                    while (sql_iter.next()) |sql| sql_check(&diagnostics, ann, content, sql);
                    continue;
                }
                sql_calls.calls_check(&diagnostics, ann, content, adapter.comment_prefix);

                // One round trip if the server can run this prefetch's
                // queries itself, two if the sidecar has to declare them.
                // No error, no annotation needed — automatic detection;
                // the build lists those of two, with why
                // (`two_trips_report`).
                var plan = try prefetch_plan(
                    allocator,
                    reading.body,
                    reading.literal,
                    adapter.comment_prefix,
                    ann.param_hints,
                    ann.param_hint_count,
                );
                // The server runs the queries before `route`: it must
                // be able to tell where `route` takes their parameters
                // from.
                var for_server: []const []const ServerParam = &.{};
                if (plan == .one_trip) {
                    const trace = route_trace_for(
                        allocator,
                        annotations.items,
                        files.items,
                        ann.operation,
                    );
                    if (server_queries(allocator, plan.one_trip, &trace)) |predicted| {
                        for_server = predicted;
                    } else {
                        plan = .{ .two_trips = .route };
                    }
                }
                // The queries the server runs are named as the
                // sidecar will name their rows, or the server does not
                // run them.
                if (plan == .one_trip and declared_ok) {
                    if (!prefetch_keys_agree(plan.one_trip, declared_keys)) {
                        plan = .{ .two_trips = .keys };
                    }
                }
                for (annotations.items) |*a| {
                    const same_op = std.mem.eql(u8, a.operation, ann.operation);
                    if (a.phase == .prefetch and same_op) {
                        a.prefetch_keys = declared_keys;
                        switch (plan) {
                            .one_trip => |queries| {
                                a.prefetch_queries = queries;
                                a.prefetch_server_queries = for_server;
                            },
                            // The emitter writes null for it (2-RT).
                            .two_trips => |two_trips| a.two_trips = two_trips,
                        }
                        break;
                    }
                }
            },
            .execute => {
                if (adapter.runtime == .sidecar) {
                    sql_calls.calls_check(&diagnostics, ann, content, adapter.comment_prefix);
                } else {
                    var sql_iter = SqlStringIterator.init(content, function.body, quote);
                    while (sql_iter.next()) |sql| sql_check(&diagnostics, ann, content, sql);
                }
            },
            .render => {
                var sql_iter = SqlStringIterator.init(content, function.body, quote);
                while (sql_iter.next()) |sql| sql_check(&diagnostics, ann, content, sql);
            },
            .translate, .worker, .cron => {}, // Route/worker/cron have no SQL.
        }
    }
    // What the server can run of a cron's prefetch: known only once
    // the queries are extracted, above.
    cron_prefetch_check(&diagnostics, annotations.items);
    live_check(&diagnostics, annotations.items);
    route_body_returned_check(&diagnostics, annotations.items, files.items);
    // No body limit is held against the workers: the framework sizes a
    // project's message for its failure operation's data (`app.zig`,
    // `body_max`), so no project sets one for it.
    //
    // The project's own files are read first: the client's checks
    // rewrite the paths that name them. What is refused of them is said
    // after, each against its file, which joins the scan's files then.
    var assets: annotation_files.Assets = annotation_files.assets_none;
    var client: ?annotation_client.Result = null;
    if (opts.client) |given| {
        assets = try annotation_files.assets_read(allocator);
        var client_options = given;
        client_options.assets = &assets.table;
        client = annotation_client.check(
            allocator,
            &diagnostics,
            annotations.items,
            &files,
            scan_dir,
            client_options,
        ) catch |err| switch (err) {
            // Said on `stderr` by the check.
            error.ScanDirectoryRefused, error.ClientFileNotChecked => return error.BuildRefused,
            else => return err,
        };
        try annotation_files.assets_report(allocator, &diagnostics, &files, assets);
    }

    var schema: annotation_migrations.Input = .none;
    if (opts.schema_dir) |schema_dir| {
        schema = try schema_read(
            allocator,
            &diagnostics,
            annotations.items,
            &files,
            schema_dir,
            stderr,
        );
    }

    // Summary: every diagnostic, once, sorted.
    const stdout = std.io.getStdOut().writer();
    try diagnostics_report(stderr, files.items, &diagnostics, errors);

    try stdout.print("OK: {d} annotations in {s}/\n", .{ annotations.items.len, scan_dir });
    try two_trips_report(allocator, stdout, annotations.items);

    // The project's operations: the saved registry plus anything new in
    // this scan. Without a registry path the numbering is not saved, so
    // nothing that depends on it is emitted.
    var registry = std.ArrayList(OperationEntry).init(allocator);
    defer registry.deinit();

    if (registry_path) |path| {
        registry = registry_load(allocator, path, stderr) catch |err| switch (err) {
            error.RegistryInvalid => return error.BuildRefused,
            else => return err,
        };
        const added = registry_assign(
            allocator,
            &diagnostics,
            &registry,
            annotations.items,
            stdout,
            stderr,
        ) catch |err| switch (err) {
            error.RegistryInvalid => {
                try diagnostics_report(stderr, files.items, &diagnostics, 0);
                unreachable;
            },
            error.RegistryFull => return error.BuildRefused,
            else => return err,
        };
        if (opts.registry_check and added > 0) {
            try stderr.print("error: {s} would change ({d} new). Run the build without " ++
                "--check and commit {s}.\n", .{ path, added, path });
            return error.BuildRefused;
        }
        registry_derive_mutations(registry.items, annotations.items, files.items, targets);
        // Rewritten only when it grew: an unchanged registry is left
        // byte for byte as it was committed.
        if (added > 0) try registry_write(allocator, path, registry.items);
    }
    if (project_zig_path) |out_path| {
        if (registry_path == null) {
            try stderr.print("error: --project-zig needs --registry\n", .{});
            return error.BuildRefused;
        }
        var statuses = try statuses_collect(
            allocator,
            &diagnostics,
            annotations.items,
            files.items,
            op_statuses.items,
        );
        defer statuses.deinit();

        try diagnostics_report(stderr, files.items, &diagnostics, 0);

        // The copy, beside the one that runs: the caller puts it in
        // place (`client_swap`) once the module that imports it is
        // written too.
        var run_dir: ?[]const u8 = null;
        if (client) |result| {
            const client_options = opts.client.?;
            try annotation_client.write(
                allocator,
                scan_dir,
                files.items,
                result,
                client_options,
            );
            if (result.scan_path != null) run_dir = client_options.run_dir;
        }
        // The files the server serves, written beside the project file,
        // which embeds them (`annotation_files.zig`).
        var served_text: []const u8 = "";
        if (client) |result| {
            const served = try annotation_files.built(allocator, result, &assets.table);
            try annotation_files.write(std.fs.path.dirname(out_path) orelse ".", served);
            served_text = try annotation_files.project_text(
                allocator,
                annotations.items,
                registry.items,
                served,
            );
        }
        // So are its tables (`annotation_migrations.zig`).
        const out_dir = std.fs.path.dirname(out_path) orelse ".";
        try annotation_migrations.write(allocator, out_dir, schema);
        const embedded_text = try std.mem.concat(allocator, u8, &.{
            served_text,
            try annotation_migrations.project_text(allocator, schema),
        });
        try generated_write(
            allocator,
            out_path,
            manifest_path.?,
            annotations.items,
            registry.items,
            targets,
            statuses.items,
            op_statuses.items,
            opts.body_max,
            run_dir,
            embedded_text,
        );
        try stdout.print("Project: {s}\n", .{out_path});
        try stdout.print("Manifest: {s}\n", .{manifest_path.?});
    }
}

/// The project's tables, read from `schema_dir` and checked, and every
/// handler's SQL against them (`annotation_queries.zig`). What is wrong
/// joins the diagnostics, and stops the build there.
fn schema_read(
    allocator: std.mem.Allocator,
    diagnostics: *Diagnostics,
    annotations: []const Annotation,
    files: *std.ArrayList(FileRecord),
    schema_dir: []const u8,
    stderr: anytype,
) !annotation_migrations.Input {
    var dir = std.fs.cwd().openDir(schema_dir, .{}) catch |err| {
        try stderr.print("error: cannot open directory '{s}': {}\n", .{ schema_dir, err });
        return error.BuildRefused;
    };
    defer dir.close();

    const prefix = if (std.mem.eql(u8, schema_dir, ".")) "" else schema_dir;
    const errors_before = diagnostics.errors_total;
    const input = try annotation_migrations.read(allocator, diagnostics, files, dir, prefix);
    if (diagnostics.errors_total > errors_before) return input;
    const tables = try annotation_migrations.check(
        allocator,
        diagnostics,
        files,
        input,
        prefix,
    ) orelse return input;
    defer tables.made.close();

    try annotation_queries.check(allocator, diagnostics, annotations, files.items, tables);
    return input;
}

/// Writes the build's diagnostics, once, and stops the build when there
/// is an error among them or among the `plain` ones already printed (a
/// file that could not be read). Warnings alone do not stop it.
fn diagnostics_report(
    writer: anytype,
    files: []const FileRecord,
    diagnostics: *Diagnostics,
    plain: u32,
) !void {
    const errors = diagnostics.errors_total;
    const said = errors + plain;
    if (said > 0) try diagnostic.write(writer, files, diagnostics, plain);
    // Each written once: a second report says only what is new.
    diagnostics.* = .{};
    if (errors == 0 and plain == 0) return;
    return error.BuildRefused;
}

/// Where `handle`'s body returns `status`: the first place the status's
/// name was read in it (`extract_statuses_from_body` keeps slices of the
/// body). Null for an `ok` the build added, which no body returns.
fn status_returned(
    handle: Annotation,
    content: []const u8,
    status: []const u8,
) ?diagnostic.Related {
    assert(handle.phase == .execute);
    const body = handle.binding.function.body;
    const content_start = @intFromPtr(content.ptr);
    const status_start = @intFromPtr(status.ptr);
    if (status_start < content_start + body.start) return null;
    if (status_start + status.len > content_start + body.end) return null;
    return .{ .file = handle.file_index, .span = Span.of(content, status) };
}

/// One SQL literal of a phase (`SqlStringIterator`, a slice of
/// `content`), against what the phase may run: a prefetch and a render
/// read, a handle writes, and none names the framework's own tables.
fn sql_check(
    diagnostics: *Diagnostics,
    ann: Annotation,
    content: []const u8,
    sql: []const u8,
) void {
    const span = Span.of(content, sql);
    const refused: ?Kind = switch (ann.phase) {
        .prefetch => if (sql_starts_with_select(sql)) null else .prefetch_sql_not_select,
        .render => if (sql_starts_with_select(sql)) null else .render_sql_not_select,
        .execute => if (sql_starts_with_write(sql)) null else .handle_sql_not_write,
        .translate, .worker, .cron => unreachable,
    };
    if (refused) |kind| {
        diagnostics.add(diagnostic.make(kind, ann.file_index, span, .{ .annotation = ann.span }));
    }
    if (sql_names_reserved(sql)) {
        diagnostics.add(diagnostic.make(.sql_names_reserved_table, ann.file_index, span, .{
            .annotation = ann.span,
        }));
    }
}

/// Says how the sidecar's operations run: a count of those of one
/// round trip, and a line for each of two, with why (`TwoTrips`), by
/// name. Nothing when no operation runs in a sidecar.
pub fn two_trips_report(
    allocator: std.mem.Allocator,
    writer: anytype,
    annotations: []const Annotation,
) !void {
    var two = std.ArrayList(Annotation).init(allocator);
    defer two.deinit();

    var one_count: u32 = 0;
    var name_width: usize = 0;
    for (annotations) |ann| {
        if (ann.phase != .prefetch) continue;
        // find_adapter null is unreachable, as in the SQL validation.
        const adapter = find_adapter(ann.file) orelse unreachable;
        if (adapter.runtime != .sidecar) continue;
        if (ann.two_trips == null) {
            one_count += 1;
            continue;
        }
        try two.append(ann);
        name_width = @max(name_width, ann.operation.len);
    }
    if (one_count == 0 and two.items.len == 0) return;

    const by_name = struct {
        fn less(_: void, a: Annotation, b: Annotation) bool {
            return std.mem.order(u8, a.operation, b.operation) == .lt;
        }
    }.less;
    std.mem.sort(Annotation, two.items, {}, by_name);

    try writer.print("One round trip: {d} action(s).\n", .{one_count});
    if (two.items.len == 0) return;
    try writer.print("Two round trips: {d} action(s), whose queries the server " ++
        "cannot run ahead of the sidecar:\n", .{two.items.len});
    for (two.items) |ann| {
        assert(ann.operation.len <= name_width);
        try writer.print("  .{s}", .{ann.operation});
        try writer.writeByteNTimes(' ', name_width - ann.operation.len);
        try writer.print("  {s} ({s}:{d})\n", .{
            ann.two_trips.?.reason(), ann.file, ann.line,
        });
    }
}

// =====================================================================
// SQL string validation — extract SQL literals, check first keyword
// =====================================================================

/// Iterator over SQL string literals in a function body.
/// Scans for quoted strings that look like SQL — first keyword is
/// a SQL verb (SELECT, INSERT, etc.). Skips status names, HTML, etc.
/// Scoped to the function body (opening `{` to matching `}`).
pub const SqlStringIterator = struct {
    body: []const u8,
    pos: usize,
    quote: u8,

    pub fn init(content: []const u8, body: Span, quote: u8) SqlStringIterator {
        return .{ .body = body.text(content), .pos = 0, .quote = quote };
    }

    pub fn next(self: *SqlStringIterator) ?[]const u8 {
        while (self.pos < self.body.len) {
            // Find next quote.
            const start = std.mem.indexOfScalarPos(
                u8,
                self.body,
                self.pos,
                self.quote,
            ) orelse return null;
            self.pos = start + 1;

            // Find closing quote (skip escaped quotes).
            var end = self.pos;
            while (end < self.body.len) : (end += 1) {
                if (self.body[end] == '\\') {
                    end += 1;
                    continue;
                }
                if (self.body[end] == self.quote) break;
            }
            if (end >= self.body.len) return null;

            const str = self.body[self.pos..end];
            self.pos = end + 1;

            // Only return strings that look like SQL — start with a letter
            // and first word is a SQL keyword. Skip status names, HTML, etc.
            const first_word = sql_first_keyword(str) orelse continue;
            if (is_sql_keyword(first_word)) return str;
        }
        return null;
    }
};

pub fn worker_declared(annotations: []const Annotation, name: []const u8) bool {
    assert(name.len > 0);
    for (annotations) |ann| {
        if (ann.phase == .worker and std.mem.eql(u8, ann.operation, name)) return true;
    }
    return false;
}

/// Extract the first whitespace-delimited word from a SQL string.
pub fn sql_first_keyword(sql: []const u8) ?[]const u8 {
    // Skip leading whitespace.
    var start: usize = 0;
    while (start < sql.len) : (start += 1) {
        const c = sql[start];
        if (c != ' ' and c != '\t' and c != '\n') break;
    }
    if (start >= sql.len) return null;

    // Find end of first word.
    var end = start;
    while (end < sql.len and sql[end] != ' ' and sql[end] != '\t' and sql[end] != '\n') end += 1;
    return sql[start..end];
}

/// Check if a word is a known SQL keyword (case-insensitive).
fn is_sql_keyword(word: []const u8) bool {
    const keywords = [_][]const u8{
        "SELECT", "INSERT", "UPDATE", "DELETE",
        "select", "insert", "update", "delete",
    };
    for (keywords) |kw| {
        if (std.ascii.eqlIgnoreCase(word, kw)) return true;
    }
    return false;
}

pub fn sql_starts_with_select(sql: []const u8) bool {
    const kw = sql_first_keyword(sql) orelse return false;
    return std.ascii.eqlIgnoreCase(kw, "SELECT");
}

pub fn sql_starts_with_write(sql: []const u8) bool {
    const kw = sql_first_keyword(sql) orelse return false;
    return std.ascii.eqlIgnoreCase(kw, "INSERT") or
        std.ascii.eqlIgnoreCase(kw, "UPDATE") or
        std.ascii.eqlIgnoreCase(kw, "DELETE");
}

/// Whether the SQL names something whose name begins with
/// `protocol.table_name_reserved_prefix`, in any case: a word of the
/// SQL (not inside a '...' string) that starts with it. The build's
/// early word on SQL the server will refuse: the refusal itself is
/// SQLite's, through the server's authorizer (`authorize` in
/// `storage.zig`), which sees what the text alone cannot (a view or a
/// trigger that reaches the table).
pub fn sql_names_reserved(sql: []const u8) bool {
    const prefix = protocol.table_name_reserved_prefix;
    var in_string = false;
    for (sql, 0..) |char, index| {
        if (char == '\'') {
            // A quote doubled inside a string is a quote: it closes and
            // reopens, which leaves the state as it was.
            in_string = !in_string;
            continue;
        }
        if (in_string) continue;
        if (index > 0 and sql_identifier_char(sql[index - 1])) continue;
        if (sql.len - index < prefix.len) return false;
        if (std.ascii.eqlIgnoreCase(sql[index..][0..prefix.len], prefix)) return true;
    }
    return false;
}

fn sql_identifier_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '$';
}

// =====================================================================
// Following `route` — what the server may predict
// =====================================================================
//
// To answer in one round trip the server runs a sidecar operation's
// prefetch queries before the handler's `route` has run. The queries'
// parameters are written in terms of what `route` returns (`ctx.id`,
// `ctx.data.field`), so the server needs to know where `route` takes
// those from in the request. The scanner reads that off the route
// function's source, for the shapes below and no others.
//
// This is a prediction. The sidecar checks every one against what
// `route` actually returned and refuses the server's rows on a miss,
// so a shape read wrongly here costs a round trip, not a wrong row.
// A shape not read at all makes the operation take two round trips.

/// What the server does when a body field is not in the request (or is
/// not a JSON string), or a query parameter is not in the request's
/// query, mirroring what `route` does with it.
const Absent = enum {
    /// `parsed.field ?? null`, `req.params.name ?? null`: the query
    /// gets NULL. `parsed.field`, `req.params.name`: the handler sees
    /// undefined, which the SDK gives no query: it refuses the server's
    /// NULL, and the action fails where its prefetch gives the value.
    null_value,
    /// `String(parsed.field || "")`.
    empty,
    /// `String(parsed.field || "0".repeat(32))`: the zero id.
    zeros,
    /// `req.params.name ?? "text"`: the text when it is absent.
    fallback,
    /// `req.params.name || "text"`: the text when it is absent or
    /// empty.
    fallback_or_empty,
};

/// A `// query` parameter of the route as `route` passes it on: its
/// value, or `fallback` when it is absent (or empty, for `||`).
pub const QueryValue = struct {
    name: []const u8,
    absent: Absent,
    /// The fallback's text, decoded as JavaScript reads it.
    fallback: []const u8,
};

/// Where one value in `route`'s result comes from in the request.
const RouteValue = union(enum) {
    /// Not a shape the scanner follows.
    unknown,
    /// `req.params.name`, where `name` is in the route pattern.
    path_param: []const u8,
    /// A field of the JSON request body.
    body_field: struct { field: []const u8, absent: Absent },
    /// `req.params.name`, where `name` is a `// query` of the route.
    query_param: QueryValue,
    /// `"0".repeat(32)`, or no value at all where an id is expected.
    zero_id,
};

pub const RouteTrace = struct {
    id: RouteValue,
    body: Body,

    const Body = union(enum) {
        unknown,
        /// The handler sees the request's body: a handler language the
        /// scanner does not follow, whose server reads the body itself
        /// (`request_shaped`). A followed `route` that returns no
        /// `data` gives `{}`: no fields.
        request,
        /// `route` built its `data`, field by field.
        fields: []const Field,
    };
    const Field = struct { name: []const u8, value: RouteValue };

    pub const unknown: RouteTrace = .{ .id = .unknown, .body = .unknown };

    /// What the server assumed before the scanner followed `route`:
    /// the id is the path's, the body is the request's. Still right for
    /// a handler language the scanner does not follow.
    pub const request_shaped: RouteTrace = .{ .id = .{ .path_param = "id" }, .body = .request };

    pub fn field(trace: *const RouteTrace, name: []const u8) RouteValue {
        return switch (trace.body) {
            .unknown => .unknown,
            .request => .{ .body_field = .{ .field = name, .absent = .null_value } },
            .fields => |fields| for (fields) |entry| {
                if (std.mem.eql(u8, entry.name, name)) break entry.value;
            } else .unknown,
        };
    }
};

/// Where the server takes a query parameter from. `ParamSpec` says the
/// same thing in terms of `route`'s result; this is in terms of the
/// request, which is all the server has.
pub const ServerParam = union(enum) {
    /// The path's `:id`, as 32 hex digits. A path whose `:id` is not an
    /// id matches no route (`parse.route_params_id`): never zero.
    path_id,
    path_param: []const u8,
    body_field: struct { field: []const u8, absent: Absent },
    /// Read from the request's query as the sidecar reads it
    /// (`framework/query_string.zig`).
    query_param: QueryValue,
    zero_id,
    literal_int: i64,
    body_json_array: struct { field: []const u8, subfield: []const u8 },
    /// The operation's time: not the request's, and not `route`'s to
    /// change, so whatever `route` does it is known.
    now,
    /// Who is asking (`ctx.visitor`, `ctx.user`): the server's, from
    /// the cookie, and not `route`'s to change, as the time.
    visitor,
    user,
};

/// Null when the server cannot predict the parameter.
fn server_param(spec: ParamSpec, trace: *const RouteTrace) ?ServerParam {
    const value: RouteValue = switch (spec.source) {
        .literal_int => return .{ .literal_int = spec.int_val },
        .now => return .now,
        .visitor => return .visitor,
        .user => return .user,
        .id => trace.id,
        .body_field, .body_json_array => trace.field(spec.field),
    };
    if (spec.source == .body_json_array) {
        // The array must be the request's own, untouched.
        if (value != .body_field) return null;
        if (value.body_field.absent != .null_value) return null;
        return .{ .body_json_array = .{
            .field = value.body_field.field,
            .subfield = spec.subfield,
        } };
    }
    return switch (value) {
        .unknown => null,
        .zero_id => .zero_id,
        .body_field => |body_field| .{ .body_field = .{
            .field = body_field.field,
            .absent = body_field.absent,
        } },
        .path_param => |name| if (spec.source == .id and std.mem.eql(u8, name, "id"))
            .path_id
        else
            .{ .path_param = name },
        // A field of the data only: an id is 32 hex digits the SDK
        // reads, which the server does not predict from a query.
        .query_param => |query| if (spec.source == .body_field)
            .{ .query_param = query }
        else
            null,
    };
}

/// Every query's parameters as the server takes them, or null if any
/// one cannot be predicted.
pub fn server_queries(
    allocator: std.mem.Allocator,
    queries: []const PrefetchQuery,
    trace: *const RouteTrace,
) ?[]const []const ServerParam {
    const result = allocator.alloc([]const ServerParam, queries.len) catch return null;
    for (queries, result) |query, *server_query| {
        const params = allocator.alloc(ServerParam, query.params.len) catch return null;
        for (query.params, params) |spec, *param| {
            param.* = server_param(spec, trace) orelse return null;
        }
        server_query.* = params;
    }
    return result;
}

/// Read a TypeScript `route` function. `body` is the text between its
/// braces, `request_name` its parameter, `path_params` the names in
/// its pattern, `query_params` its `// query` names.
///
/// Followed: one `return { id, data: { ... } }` (any other return must
/// be `null`), whose values are `req.params.name`, `"0".repeat(32)`,
/// `parsed.field`, `String(parsed.field || "")`,
/// `String(parsed.field || "0".repeat(32))`, a query parameter as
/// `req.params.name`, `req.params.name || "text"` or
/// `req.params.name ?? "text"` (any one string literal), or a `const`
/// bound to one of those, where `parsed` is a `const` bound to
/// `JSON.parse(req.body || "{}")`.
pub fn route_trace_ts(
    allocator: std.mem.Allocator,
    body: []const u8,
    request_name: []const u8,
    path_params: []const []const u8,
    query_params: []const []const u8,
) RouteTrace {
    assert(request_name.len > 0);
    const follow: RouteFollow = .{
        .allocator = allocator,
        .body = body,
        .request_name = request_name,
        .path_params = path_params,
        .query_params = query_params,
    };
    const object = follow.returned_object() orelse return RouteTrace.unknown;

    // No `data` returned: the handlers' `ctx.data` is `{}`, never the
    // request's body, so no field of it comes from the request.
    var trace: RouteTrace = .{ .id = .zero_id, .body = .{ .fields = &.{} } };
    var entries = JsEntryIterator{ .text = object };
    while (entries.next()) |entry| {
        const property = js_property(entry) orelse return RouteTrace.unknown;
        if (std.mem.eql(u8, property.key, "id")) {
            trace.id = follow.value(property.value, 0);
        } else if (std.mem.eql(u8, property.key, "data")) {
            trace.body = follow.body_fields(allocator, property.value);
        }
        // `params` and anything else do not reach a query parameter.
    }
    return trace;
}

const RouteFollow = struct {
    allocator: std.mem.Allocator,
    body: []const u8,
    request_name: []const u8,
    path_params: []const []const u8,
    query_params: []const []const u8,

    const depth_max = 4;

    /// The text between the braces of the function's one returned
    /// object. Null if there is none, more than one, or a return that
    /// is neither an object literal nor `null`.
    fn returned_object(follow: *const RouteFollow) ?[]const u8 {
        const body = follow.body;
        var object: ?[]const u8 = null;
        var tokens = CodeTokenIterator{ .body = body, .line_comment = "//" };
        while (tokens.next()) |token| {
            if (!std.mem.eql(u8, body[token.start..token.end], "return")) continue;
            const rest = std.mem.trimLeft(u8, body[token.end..], " \t\r\n");
            if (std.mem.startsWith(u8, rest, "null")) continue;
            if (!std.mem.startsWith(u8, rest, "{")) return null;
            if (object != null) return null;
            const open = body.len - rest.len;
            const close = js_bracket_end(body, open) orelse return null;
            object = body[open + 1 .. close];
        }
        return object;
    }

    fn body_fields(
        follow: *const RouteFollow,
        allocator: std.mem.Allocator,
        expression: []const u8,
    ) RouteTrace.Body {
        const text = std.mem.trim(u8, expression, " \t\r\n");
        if (text.len < 2 or text[0] != '{') return .unknown;
        const close = js_bracket_end(text, 0) orelse return .unknown;
        if (close != text.len - 1) return .unknown;

        var fields = std.ArrayList(RouteTrace.Field).init(allocator);
        var entries = JsEntryIterator{ .text = text[1..close] };
        while (entries.next()) |entry| {
            const property = js_property(entry) orelse return .unknown;
            fields.append(.{
                .name = property.key,
                .value = follow.value(property.value, 0),
            }) catch return .unknown;
        }
        return .{ .fields = fields.toOwnedSlice() catch return .unknown };
    }

    fn value(follow: *const RouteFollow, expression: []const u8, depth: u32) RouteValue {
        if (depth >= depth_max) return .unknown;
        var text = std.mem.trim(u8, expression, " \t\r\n");
        if (js_squeezed_equal(text, "\"0\".repeat(32)")) return .zero_id;

        // String( ... ) around the whole expression.
        var stringified = false;
        if (std.mem.startsWith(u8, text, "String(") and text[text.len - 1] == ')') {
            const close = js_bracket_end(text, "String".len) orelse return .unknown;
            if (close != text.len - 1) return .unknown;
            text = std.mem.trim(u8, text["String(".len..close], " \t\r\n");
            stringified = true;
        }

        // `|| fallback` or `?? fallback` after the source.
        var fallback: ?Fallback = null;
        if (Fallback.split(text)) |split| {
            fallback = split.fallback;
            text = split.source;
        }
        // `?? null`: the value as it is, and NULL when it is absent,
        // which is what the server sends. String(null) is a text.
        if (fallback) |given| {
            if (given.operator == .nullish and std.mem.eql(u8, given.text, "null")) {
                if (stringified) return .unknown;
                fallback = null;
            }
        }
        // String(undefined) is the text "undefined": not followed.
        if (stringified and fallback == null) return .unknown;

        if (js_member(text)) |member| {
            if (follow.is_request_member(member.object, "params")) {
                return follow.param_value(member.property, fallback);
            }
            if (!follow.is_parsed_body(member.object)) return .unknown;
            return .{ .body_field = .{
                .field = member.property,
                .absent = if (fallback) |given| given.body_absent() orelse
                    return .unknown else .null_value,
            } };
        }

        // A const bound to one of the above. A fallback applied to the
        // name would stack on the binding's own: not followed.
        if (fallback != null or stringified) return .unknown;
        if (!js_is_identifier(text)) return .unknown;
        const initializer = follow.const_initializer(text) orelse return .unknown;
        return follow.value(initializer, depth + 1);
    }

    /// `req.params.name`, with the fallback after it if any. A path
    /// parameter is always there and never empty; a query parameter
    /// is the sidecar's, from the request's query. A name of both, or
    /// one every object has (`req.params` is a plain object, so
    /// `req.params.toString` is a function when no query names it), is
    /// not followed.
    fn param_value(follow: *const RouteFollow, name: []const u8, fallback: ?Fallback) RouteValue {
        const path_param = for (follow.path_params) |path_name| {
            if (std.mem.eql(u8, path_name, name)) break path_name;
        } else null;
        const query_param = for (follow.query_params) |query_name| {
            if (std.mem.eql(u8, query_name, name)) break query_name;
        } else null;
        if (path_param != null and query_param != null) return .unknown;
        if (path_param) |path_name| {
            if (fallback) |given| _ = given.body_absent() orelse return .unknown;
            return .{ .path_param = path_name };
        }
        const query_name = query_param orelse return .unknown;
        if (js_object_member(query_name)) return .unknown;
        const given = fallback orelse return .{ .query_param = .{
            .name = query_name,
            .absent = .null_value,
            .fallback = "",
        } };
        var buffer: [sql_calls.text_max]u8 = undefined;
        const literal = sql_calls.literal_read(given.text, 0, given.text.len, &buffer) catch
            return .unknown;
        if (literal.span.end != given.text.len) return .unknown;
        return .{ .query_param = .{
            .name = query_name,
            .absent = switch (given.operator) {
                .or_else => .fallback_or_empty,
                .nullish => .fallback,
            },
            .fallback = follow.allocator.dupe(u8, literal.text) catch return .unknown,
        } };
    }

    /// True if `text` is `req.<property>`, for the function's own name
    /// for the request.
    fn is_request_member(follow: *const RouteFollow, text: []const u8, property: []const u8) bool {
        const member = js_member(text) orelse return false;
        return std.mem.eql(u8, member.object, follow.request_name) and
            std.mem.eql(u8, member.property, property);
    }

    /// True if `name` is a const bound to the parsed request body:
    /// `JSON.parse(req.body || "{}")` or `JSON.parse(req.body)`.
    fn is_parsed_body(follow: *const RouteFollow, name: []const u8) bool {
        if (!js_is_identifier(name)) return false;
        const initializer = std.mem.trim(
            u8,
            follow.const_initializer(name) orelse return false,
            " \t\r\n",
        );
        if (!std.mem.startsWith(u8, initializer, "JSON.parse(")) return false;
        const close = js_bracket_end(initializer, "JSON.parse".len) orelse return false;
        if (close != initializer.len - 1) return false;
        var argument = std.mem.trim(u8, initializer["JSON.parse(".len..close], " \t\r\n");
        if (js_index_top_level(argument, "||")) |index| {
            if (!js_squeezed_equal(argument[index + 2 ..], "\"{}\"")) return false;
            argument = std.mem.trim(u8, argument[0..index], " \t\r\n");
        }
        return follow.is_request_member(argument, "body");
    }

    /// The expression a `const name = ...;` in the function binds. Null
    /// if there is not exactly one such binding.
    fn const_initializer(follow: *const RouteFollow, name: []const u8) ?[]const u8 {
        const body = follow.body;
        var found: ?[]const u8 = null;
        var tokens = CodeTokenIterator{ .body = body, .line_comment = "//" };
        while (tokens.next()) |token| {
            if (!std.mem.eql(u8, body[token.start..token.end], "const")) continue;
            const declared = tokens.next() orelse return null;
            if (!std.mem.eql(u8, body[declared.start..declared.end], name)) continue;
            const after = std.mem.trimLeft(u8, body[declared.end..], " \t");
            if (!std.mem.startsWith(u8, after, "=")) return null;
            if (found != null) return null;
            const start = body.len - after.len + 1;
            const end = js_index_top_level(body[start..], ";") orelse return null;
            found = body[start..][0..end];
        }
        return found;
    }
};

/// What `route` writes after a value for when it is absent:
/// `source || text` (absent or empty) or `source ?? text` (absent).
const Fallback = struct {
    operator: Operator,
    /// The fallback's expression, trimmed.
    text: []const u8,

    const Operator = enum { or_else, nullish };

    /// `expression` split at its one top-level `||` or `??`. Null when
    /// it has neither; a second one is in the fallback's text, which
    /// is then no value the follower reads.
    fn split(expression: []const u8) ?struct { source: []const u8, fallback: Fallback } {
        const or_else = js_index_top_level(expression, "||");
        const nullish = js_index_top_level(expression, "??");
        if (or_else == null and nullish == null) return null;
        const first_nullish = nullish != null and (or_else == null or nullish.? < or_else.?);
        const index = if (first_nullish) nullish.? else or_else.?;
        const operator: Operator = if (first_nullish) .nullish else .or_else;
        return .{
            .source = std.mem.trim(u8, expression[0..index], " \t\r\n"),
            .fallback = .{
                .operator = operator,
                .text = std.mem.trim(u8, expression[index + 2 ..], " \t\r\n"),
            },
        };
    }

    /// What a body field (or a path parameter, always there) takes
    /// from it: `|| ""` or `|| "0".repeat(32)`, nothing else.
    fn body_absent(fallback: Fallback) ?Absent {
        if (fallback.operator != .or_else) return null;
        if (js_squeezed_equal(fallback.text, "\"\"")) return .empty;
        if (js_squeezed_equal(fallback.text, "\"0\".repeat(32)")) return .zeros;
        return null;
    }
};

/// True if every JavaScript object has `name` (`Object.prototype`'s
/// members): `req.params.name` is then never undefined.
fn js_object_member(name: []const u8) bool {
    const members = [_][]const u8{
        "constructor",          "hasOwnProperty",   "isPrototypeOf",
        "propertyIsEnumerable", "toLocaleString",   "toString",
        "valueOf",              "__proto__",        "__defineGetter__",
        "__defineSetter__",     "__lookupGetter__", "__lookupSetter__",
    };
    for (members) |member| {
        if (std.mem.eql(u8, member, name)) return true;
    }
    return false;
}

/// True if `text`, with its whitespace removed, is `expected`.
fn js_squeezed_equal(text: []const u8, expected: []const u8) bool {
    assert(expected.len > 0);
    var matched: usize = 0;
    for (text) |char| {
        if (std.ascii.isWhitespace(char)) continue;
        if (matched == expected.len) return false;
        if (char != expected[matched]) return false;
        matched += 1;
    }
    return matched == expected.len;
}

fn js_is_identifier(text: []const u8) bool {
    if (text.len == 0) return false;
    if (std.ascii.isDigit(text[0])) return false;
    for (text) |char| {
        if (!is_identifier_char(char)) return false;
    }
    return true;
}

/// `object.property`, split at the last dot, the property an
/// identifier and the object a dotted chain of identifiers.
fn js_member(text: []const u8) ?struct { object: []const u8, property: []const u8 } {
    const dot = std.mem.lastIndexOfScalar(u8, text, '.') orelse return null;
    const object = text[0..dot];
    const property = text[dot + 1 ..];
    if (!js_is_identifier(property)) return null;
    var parts = std.mem.splitScalar(u8, object, '.');
    while (parts.next()) |part| {
        if (!js_is_identifier(part)) return null;
    }
    return .{ .object = object, .property = property };
}

/// The index of the bracket that closes the one at `text[open]`.
fn js_bracket_end(text: []const u8, open: usize) ?usize {
    assert(open < text.len);
    assert(text[open] == '(' or text[open] == '{' or text[open] == '[');
    var depth: u32 = 0;
    var pos = open;
    while (pos < text.len) {
        switch (text[pos]) {
            '"', '\'', '`' => {
                pos = skip_string_literal(text, pos);
                continue;
            },
            '(', '{', '[' => depth += 1,
            ')', '}', ']' => {
                depth -= 1;
                if (depth == 0) return pos;
            },
            else => {},
        }
        pos += 1;
    }
    return null;
}

/// The first index of `needle` that is outside every bracket and
/// string. Null if there is none, or the brackets do not balance.
fn js_index_top_level(text: []const u8, needle: []const u8) ?usize {
    assert(needle.len > 0);
    var depth: u32 = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        switch (text[pos]) {
            '"', '\'', '`' => {
                pos = skip_string_literal(text, pos);
                continue;
            },
            '(', '{', '[' => depth += 1,
            ')', '}', ']' => {
                if (depth == 0) return null;
                depth -= 1;
            },
            else => {},
        }
        if (depth == 0 and std.mem.startsWith(u8, text[pos..], needle)) return pos;
        pos += 1;
    }
    return null;
}

/// The comma-separated entries of an object literal's inside.
const JsEntryIterator = struct {
    text: []const u8,

    fn next(entries: *JsEntryIterator) ?[]const u8 {
        while (true) {
            if (std.mem.trim(u8, entries.text, " \t\r\n").len == 0) return null;
            const comma = js_index_top_level(entries.text, ",") orelse entries.text.len;
            const entry = std.mem.trim(u8, entries.text[0..comma], " \t\r\n");
            entries.text = entries.text[@min(comma + 1, entries.text.len)..];
            if (entry.len > 0) return entry;
        }
    }
};

/// `key: value`, or the shorthand `key`. Null for anything else (a
/// spread, a computed or quoted key, a method).
fn js_property(entry: []const u8) ?struct { key: []const u8, value: []const u8 } {
    assert(entry.len > 0);
    if (js_is_identifier(entry)) return .{ .key = entry, .value = entry };
    const colon = js_index_top_level(entry, ":") orelse return null;
    const key = std.mem.trim(u8, entry[0..colon], " \t\r\n");
    if (!js_is_identifier(key)) return null;
    return .{ .key = key, .value = entry[colon + 1 ..] };
}

/// A sidecar route that returns `body`, the key's name before `data`,
/// or `params`, which was spread into a two-trip prefetch and is gone:
/// refused at the key, in each object literal a `return` of the
/// function gives (the SDK refuses it, and any key it does not read,
/// when the route runs). A key in a spread or a built object is the
/// SDK's to see.
pub fn route_body_returned_check(
    diagnostics: *Diagnostics,
    annotations: []const Annotation,
    files: []const FileRecord,
) void {
    for (annotations) |ann| {
        if (ann.phase != .translate) continue;
        const adapter = find_adapter(ann.file) orelse unreachable;
        if (adapter.runtime != .sidecar) continue;
        const function = switch (ann.binding) {
            .function => |function| function,
            .none, .skipped, .refused => continue,
        };
        const content = files[ann.file_index].content;
        const body = function.body.text(content);
        var tokens = CodeTokenIterator{ .body = body, .line_comment = adapter.comment_prefix };
        while (tokens.next()) |token| {
            if (!std.mem.eql(u8, body[token.start..token.end], "return")) continue;
            const rest = std.mem.trimLeft(u8, body[token.end..], " \t\r\n");
            if (!std.mem.startsWith(u8, rest, "{")) continue;
            const open = body.len - rest.len;
            const close = js_bracket_end(body, open) orelse continue;
            var entries = JsEntryIterator{ .text = body[open + 1 .. close] };
            while (entries.next()) |entry| {
                const property = js_property(entry) orelse continue;
                const kind: Kind = if (std.mem.eql(u8, property.key, "body"))
                    .route_returns_body
                else if (std.mem.eql(u8, property.key, "params"))
                    .route_params_returned
                else
                    continue;
                diagnostics.add(diagnostic.make(
                    kind,
                    ann.file_index,
                    Span.of(content, property.key),
                    .{ .annotation = ann.span },
                ));
            }
        }
    }
}

/// The name a route function gives its request parameter: the first
/// identifier after the first `(` of its header (`Function.header`).
pub fn route_request_name(header: []const u8) ?[]const u8 {
    const paren = std.mem.indexOfScalar(u8, header, '(') orelse return null;
    var start = paren + 1;
    while (start < header.len and std.ascii.isWhitespace(header[start])) start += 1;
    var end = start;
    while (end < header.len and is_identifier_char(header[end])) end += 1;
    if (end == start) return null;
    return header[start..end];
}

/// The `:name` segments of a route pattern.
pub fn pattern_path_params(allocator: std.mem.Allocator, pattern: []const u8) []const []const u8 {
    var names = std.ArrayList([]const u8).init(allocator);
    var segments = std.mem.splitScalar(u8, pattern, '/');
    while (segments.next()) |segment| {
        if (segment.len > 1 and segment[0] == ':') {
            names.append(segment[1..]) catch return &.{};
        }
    }
    return names.toOwnedSlice() catch &.{};
}

/// Follow the route function of `operation`. A language the scanner
/// does not follow gets the old assumption; a sidecar operation with
/// anything but one route function is not followed.
fn route_trace_for(
    allocator: std.mem.Allocator,
    annotations: []const Annotation,
    files: []const FileRecord,
    operation: []const u8,
) RouteTrace {
    var route: ?Annotation = null;
    for (annotations) |ann| {
        if (ann.phase != .translate) continue;
        if (!std.mem.eql(u8, ann.operation, operation)) continue;
        if (route != null) return RouteTrace.unknown;
        route = ann;
    }
    const ann = route orelse return RouteTrace.unknown;
    const adapter = find_adapter(ann.file) orelse unreachable;
    if (adapter.runtime != .sidecar) return RouteTrace.request_shaped;
    const function = switch (ann.binding) {
        .function => |function| function,
        .none, .skipped, .refused => return RouteTrace.unknown,
    };
    const match = ann.route_match orelse return RouteTrace.unknown;

    const content = for (files) |file| {
        if (std.mem.eql(u8, file.path, ann.file)) break file.content;
    } else return RouteTrace.unknown;
    const request_name = route_request_name(function.header.text(content)) orelse
        return RouteTrace.unknown;
    const body = function.body.text(content);
    return route_trace_ts(
        allocator,
        body,
        request_name,
        pattern_path_params(allocator, match.pattern),
        match.query_params,
    );
}

// =====================================================================
// Prefetch SQL extraction — for 1-RT dispatch
// =====================================================================

const max_prefetch_queries = 4;
const max_prefetch_params = 8;

/// How the server gets the rows an operation's prefetch asks for.
const PrefetchPlan = union(enum) {
    /// The server runs these queries itself, before it calls the
    /// sidecar. Empty for a prefetch that asks for nothing.
    one_trip: []const PrefetchQuery,
    /// The scanner cannot tell what the queries are; the sidecar
    /// declares them at run time. Why, for the build to say.
    two_trips: TwoTrips,
};

/// Why an operation takes two round trips: what the build could not
/// read of its prefetch. The build prints each operation that takes
/// two with its reason (`two_trips_report`), so the fallback is never
/// silent.
pub const TwoTrips = enum {
    /// A `for` loop: how many queries it makes is known when it runs.
    loop,
    /// A query whose SQL is not one SELECT written out as its first
    /// argument, which `annotation_sql.calls_check` refuses as well
    /// (`sql_not_literal`, `prefetch_sql_not_select`).
    sql_built,
    /// More queries than the server runs ahead of a handler.
    queries_many,
    /// A parameter that is not one the server can take from the request
    /// as it is.
    parameter,
    /// The object the prefetch returns, whose names the server's rows
    /// are given under, could not be read.
    returned_object,
    /// A parameter comes from `route` in a way the build does not
    /// follow (`server_queries`).
    route,
    /// The names the build read differ from the names the prefetch
    /// declares its queries under (`prefetch_declared`).
    keys,

    pub fn reason(two_trips: TwoTrips) []const u8 {
        return switch (two_trips) {
            .loop => "a loop (`for`): how many queries it makes is known only when it runs",
            .sql_built => "a query's SQL is not one SELECT written out, the SQL the build " ++
                "reads",
            .queries_many => std.fmt.comptimePrint(
                "more than {d} queries, the most the server runs ahead of a handler",
                .{max_prefetch_queries},
            ),
            .parameter => "a parameter that is not ctx.id, ctx.data.<field>, ctx.now, " ++
                "ctx.visitor, ctx.user or a number, as it is",
            .returned_object => "the object it returns could not be read",
            .route => "a parameter comes from `route` in a way the build does not follow",
            .keys => "the names it returns its queries under are not the ones the build read",
        };
    }
};

/// Decide between them from a sidecar's prefetch function's body.
///
/// A body that calls the database with SQL the build does not read is
/// two trips. It used to be taken for a prefetch with no queries: the
/// server ran none and the handler was given no rows.
///
/// Comments are not code: the body is read with each comment replaced
/// by a space (`comments_blank`), so that a comment cannot change how a
/// request runs. Before, the word "for" in a comment, or a comment in
/// the object a prefetch returns, made it two trips.
pub fn prefetch_plan(
    allocator: std.mem.Allocator,
    body_source: []const u8,
    /// The body is an arrow's object literal (`prefetch_reading`).
    literal_body: bool,
    line_comment: []const u8,
    param_hints: [max_annotation_param_hints]?ParamHint,
    hint_count: u8,
) !PrefetchPlan {
    const body = try comments_blank(allocator, body_source, line_comment);
    assert(body.len == body_source.len);
    return extract_prefetch_queries(
        allocator,
        body,
        literal_body,
        line_comment,
        param_hints,
        hint_count,
    );
}

/// A copy of `body` with every comment (`line_comment` to the end of
/// its line, `/* */`) made spaces, and nothing else changed: string
/// literals are kept whole, so a comment opener inside one is text. The
/// copy is as long as the body, and a line comment's line break is
/// kept, so every position means the same in both.
fn comments_blank(
    allocator: std.mem.Allocator,
    body: []const u8,
    line_comment: []const u8,
) ![]const u8 {
    assert(line_comment.len > 0);
    const copy = try allocator.dupe(u8, body);
    var pos: usize = 0;
    while (pos < body.len) {
        const rest = body[pos..];
        const comment_end: ?usize = if (std.mem.startsWith(u8, rest, line_comment))
            std.mem.indexOfScalarPos(u8, body, pos, '\n') orelse body.len
        else if (std.mem.startsWith(u8, rest, "/*"))
            if (std.mem.indexOfPos(u8, body, pos + 2, "*/")) |close| close + 2 else body.len
        else
            null;
        if (comment_end) |end| {
            assert(end > pos);
            @memset(copy[pos..end], ' ');
            pos = end;
        } else if (std.mem.startsWith(u8, rest, "\\\\")) {
            // A Zig multiline string line: text to the end of its line.
            pos = std.mem.indexOfScalarPos(u8, body, pos, '\n') orelse body.len;
        } else if (body[pos] == '"' or body[pos] == '\'' or body[pos] == '`') {
            pos = skip_string_literal(body, pos);
        } else {
            pos += 1;
        }
    }
    assert(copy.len == body.len);
    return copy;
}

/// Extract prefetch queries from a function body, comments blanked.
/// Scans for `db.query(` and `db.queryAll(` calls, reads the SQL of
/// each as the SDK sends it (`annotation_sql.literal_read`: any quote,
/// escapes decoded) and its parameter expressions. Two trips, with the
/// reason, if extraction fails (SQL not written out, a statement that
/// is not a SELECT, an unrecognized parameter, loop-based queries).
fn extract_prefetch_queries(
    allocator: std.mem.Allocator,
    body: []const u8,
    literal_body: bool,
    line_comment: []const u8,
    param_hints: [max_annotation_param_hints]?ParamHint,
    hint_count: u8,
) !PrefetchPlan {
    var queries: [max_prefetch_queries]PrefetchQuery = undefined;
    var query_count: usize = 0;

    // Detect loops — if the body contains `for ` or `for(`, the query
    // count is dynamic. Bail out.
    if (std.mem.indexOf(u8, body, "for ") != null or
        std.mem.indexOf(u8, body, "for(") != null)
    {
        return .{ .two_trips = .loop };
    }

    // Scan for db.query( and db.queryAll( calls.
    var pos: usize = 0;
    while (pos < body.len) {
        // Find next db.query or db.queryAll call.
        const query_call = find_db_query_call(body, pos) orelse break;
        pos = query_call.after_paren;

        if (query_count >= max_prefetch_queries) return .{ .two_trips = .queries_many };

        // The SQL: the call's first argument, one literal.
        var buffer: [sql_calls.text_max]u8 = undefined;
        const sql_start = sql_calls.space_skip(body, pos, body.len, line_comment);
        const literal = sql_calls.literal_read(body, sql_start, body.len, &buffer) catch
            return .{ .two_trips = .sql_built };
        if (sql_calls.statement_read(literal.text).verb != .select) {
            return .{ .two_trips = .sql_built };
        }
        pos = literal.span.end;

        // Extract params — everything between the SQL closing quote and the
        // closing ) of the db.query() call. Skip the comma after the SQL string.
        const params = try extract_param_specs(
            allocator,
            body,
            pos,
            param_hints,
            hint_count,
        ) orelse return .{ .two_trips = .parameter };
        pos = params.end_pos;

        queries[query_count] = .{
            .sql = try allocator.dupe(u8, literal.text),
            .mode = query_call.mode,
            .params = params.specs,
            .key = "", // filled in by extract_return_keys
        };
        query_count += 1;
    }

    if (query_count == 0) return .{ .one_trip = &.{} };

    // Extract return keys from `return { key1: ..., key2: ... }`.
    const keys = extract_return_keys(body, literal_body, query_count) orelse
        return .{ .two_trips = .returned_object };
    for (0..query_count) |i| {
        queries[i].key = keys[i];
    }

    return .{ .one_trip = try allocator.dupe(PrefetchQuery, queries[0..query_count]) };
}

const DbQueryCall = struct {
    mode: @TypeOf(@as(PrefetchQuery, undefined).mode),
    after_paren: usize, // position after the opening (
};

/// Find the next `db.query(` or `db.queryAll(` in body starting at pos.
fn find_db_query_call(body: []const u8, start: usize) ?DbQueryCall {
    var pos = start;
    while (pos + 9 < body.len) { // "db.query(" is 9 chars
        if (std.mem.startsWith(u8, body[pos..], "db.queryAll(")) {
            return .{ .mode = .query_all, .after_paren = pos + 12 };
        }
        if (std.mem.startsWith(u8, body[pos..], "db.query(")) {
            return .{ .mode = .query, .after_paren = pos + 9 };
        }
        pos += 1;
    }
    return null;
}

const ExtractedParams = struct {
    specs: []const ParamSpec,
    end_pos: usize,
};

/// Extract parameter specs after the SQL string in a db.query() call.
/// Parses: `, ctx.id`, `, ctx.data.field`, `, 50`, etc.
/// Returns null if any param is unrecognized.
fn extract_param_specs(
    allocator: std.mem.Allocator,
    body: []const u8,
    start: usize,
    param_hints: [max_annotation_param_hints]?ParamHint,
    hint_count: u8,
) !?ExtractedParams {
    var specs: [max_prefetch_params]ParamSpec = undefined;
    var count: usize = 0;
    const pos = start;

    // Find the closing ) — track depth for nested parens.
    var depth: u32 = 1;
    const call_end = blk: {
        var p = pos;
        while (p < body.len) {
            if (body[p] == '"' or body[p] == '\'' or body[p] == '`') {
                // A string literal is text, whatever brackets it holds.
                p = skip_string_literal(body, p);
                continue;
            }
            if (body[p] == '(') depth += 1;
            if (body[p] == ')') {
                depth -= 1;
                if (depth == 0) break :blk p;
            }
            p += 1;
        }
        return null;
    };

    // Everything between pos and call_end is the param list after SQL.
    const param_text = body[pos..call_end];

    // Split by comma, parse each param expression.
    var it = std.mem.splitScalar(u8, param_text, ',');
    _ = it.next(); // Skip first segment (empty or part of SQL string closing)

    while (it.next()) |raw_param| {
        const param = std.mem.trim(u8, raw_param, " \t\r\n");
        if (param.len == 0) continue;
        if (count >= max_prefetch_params) return null;

        if (std.mem.eql(u8, param, "ctx.id")) {
            specs[count] = .{ .source = .id, .field = "", .int_val = 0 };
        } else if (std.mem.eql(u8, param, "ctx.now")) {
            specs[count] = .{ .source = .now, .field = "", .int_val = 0 };
        } else if (std.mem.eql(u8, param, "ctx.visitor")) {
            specs[count] = .{ .source = .visitor, .field = "", .int_val = 0 };
        } else if (std.mem.eql(u8, param, "ctx.user")) {
            specs[count] = .{ .source = .user, .field = "", .int_val = 0 };
        } else if (std.mem.startsWith(u8, param, "ctx.data.")) {
            const field = param["ctx.data.".len..];
            if (field.len == 0) return null;
            specs[count] = .{ .source = .body_field, .field = field, .int_val = 0 };
        } else if (parse_int_literal(param)) |val| {
            specs[count] = .{ .source = .literal_int, .field = "", .int_val = val };
        } else if (std.mem.startsWith(u8, param, "JSON.stringify(")) {
            // JSON.stringify(...) — use @param hint to determine the source.
            if (count < hint_count) {
                if (param_hints[count]) |hint| {
                    switch (hint.source) {
                        .json_array => {
                            specs[count] = .{
                                .source = .body_json_array,
                                .field = hint.field,
                                .subfield = hint.subfield,
                                .int_val = 0,
                            };
                        },
                    }
                } else return null;
            } else return null;
        } else {
            // Unrecognized param pattern — extraction fails.
            return null;
        }
        count += 1;
    }

    return .{
        .specs = try allocator.dupe(ParamSpec, specs[0..count]),
        .end_pos = call_end + 1,
    };
}

/// Parse an integer literal from a string (e.g., "50", "100").
fn parse_int_literal(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var val: i64 = 0;
    var neg = false;
    var i: usize = 0;
    if (s[0] == '-') {
        neg = true;
        i = 1;
    }
    if (i >= s.len) return null;
    while (i < s.len) : (i += 1) {
        if (s[i] < '0' or s[i] > '9') return null;
        val = val * 10 + @as(i64, s[i] - '0');
    }
    return if (neg) -val else val;
}

/// Extract return key names from `return { key1: ..., key2: ... }`.
/// Returns an array of key names in declaration order.
fn extract_return_keys(
    body: []const u8,
    literal_body: bool,
    expected_count: usize,
) ?[max_prefetch_queries][]const u8 {
    var keys: [max_prefetch_queries][]const u8 = .{""} ** max_prefetch_queries;
    var count: usize = 0;

    // An arrow that is the object it returns: the body is the
    // literal's inside. Otherwise find `return {` or `return({`.
    var pos: usize = 0;
    if (!literal_body) {
        const return_pos = std.mem.indexOf(u8, body, "return ") orelse
            std.mem.indexOf(u8, body, "return{") orelse
            return null;
        pos = return_pos + 7; // skip "return "
        // Skip whitespace and optional `(`.
        while (pos < body.len and (body[pos] == ' ' or body[pos] == '(' or body[pos] == '\n')) {
            pos += 1;
        }
        if (pos >= body.len or body[pos] != '{') return null;
        pos += 1; // skip `{`
    }

    // Parse keys: `key1: expr, key2: expr`.
    while (pos < body.len and count < max_prefetch_queries) {
        // Skip whitespace.
        while (pos < body.len) : (pos += 1) {
            const c = body[pos];
            if (c != ' ' and c != '\t' and c != '\n' and c != '\r') break;
        }
        if (pos >= body.len or body[pos] == '}') break;

        // Read identifier — stop at `:`, `,`, `}`, space, or newline.
        const key_start = pos;
        while (pos < body.len and body[pos] != ':' and body[pos] != ',' and
            body[pos] != '}' and body[pos] != ' ' and
            body[pos] != '\n' and body[pos] != '\r') pos += 1;
        if (pos == key_start) return null;

        keys[count] = body[key_start..pos];
        count += 1;

        // Skip whitespace after key.
        while (pos < body.len and (body[pos] == ' ' or body[pos] == '\t')) pos += 1;

        if (pos < body.len and body[pos] == ':') {
            // `key: expr` — skip past the value expression.
            pos += 1;
            var depth2: u32 = 0;
            while (pos < body.len) : (pos += 1) {
                if (body[pos] == '(' or body[pos] == '[') depth2 += 1;
                if (body[pos] == ')' or body[pos] == ']') {
                    if (depth2 > 0) depth2 -= 1;
                }
                if (depth2 == 0 and (body[pos] == ',' or body[pos] == '}')) break;
            }
        }
        // Shorthand `{ key }` or `{ key, key2 }` — no `:`, already at `,` or `}`.
        if (pos < body.len and body[pos] == ',') pos += 1;
    }

    if (count != expected_count) return null;
    return keys;
}

pub fn has_name(ss: *const StatusSet, name: []const u8) bool {
    for (ss.names[0..ss.len]) |s| {
        if (std.mem.eql(u8, s, name)) return true;
    }
    return false;
}

// =====================================================================
// Operations generation — registry + enum file
// =====================================================================

// =====================================================================
// Operation registry
//
// operations.json maps each operation name to the number (two bytes)
// that stands for it on the wire and in every WAL entry. It is a saved
// format: a number, once given, is never given to another name, or an
// existing WAL would name the wrong operation for what it holds. So
// the file only grows. An operation whose handlers are deleted keeps
// its entry.
// =====================================================================

/// One operation of the project: its registry entry plus what the scan
/// derived about it.
pub const OperationEntry = struct {
    name: []const u8,
    value: OperationValue,
    /// False only when the scanned `[handle]` provably cannot write. An
    /// operation with no scanned handler (deleted, or served by another
    /// handler set) has nothing to prove it, so it stays a write.
    mutation: bool = true,
    /// The scan holds a `[worker]` phase for it: it is run for a
    /// worker dispatch, never by a request.
    worker: bool = false,
    /// A worker names it (`WorkerTarget`): the framework submits it for
    /// a run of that worker, and it is a mutation whatever its handle
    /// writes, so its commit is in the log with the run it records.
    submitted: bool = false,
};

const registry_file_size_max = 64 * 1024;
const registry_value_root = 0;
/// What an operation's number is stored as: in the generated enum, in
/// a WAL entry, in a frame.
pub const OperationValue = u16;
pub const registry_value_max = std.math.maxInt(OperationValue);
const registry_name_root = "root";

/// Read the registry. A file that does not exist is a new project and
/// gives an empty list. Any other failure is an error and never an
/// empty list: treating an unreadable registry as empty would renumber
/// every operation from 1.
fn registry_load(
    allocator: std.mem.Allocator,
    path: []const u8,
    stderr: anytype,
) !std.ArrayList(OperationEntry) {
    var registry = std.ArrayList(OperationEntry).init(allocator);
    errdefer registry.deinit();

    const content = std.fs.cwd().readFileAlloc(
        allocator,
        path,
        registry_file_size_max,
    ) catch |err| switch (err) {
        error.FileNotFound => return registry,
        else => {
            try stderr.print(
                "error: {s}: cannot read the operations file: {}\n",
                .{ path, err },
            );
            return error.RegistryInvalid;
        },
    };
    try registry_parse(allocator, path, content, &registry, stderr);
    return registry;
}

pub fn registry_parse(
    allocator: std.mem.Allocator,
    path: []const u8,
    content: []const u8,
    registry: *std.ArrayList(OperationEntry),
    stderr: anytype,
) !void {
    assert(registry.items.len == 0);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, content, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| {
        try stderr.print(
            "error: {s}: the operations file is not valid JSON: {}\n",
            .{ path, err },
        );
        return error.RegistryInvalid;
    };
    if (parsed != .object) {
        try stderr.print("error: {s}: the operations file must be a JSON object\n", .{path});
        return error.RegistryInvalid;
    }

    const names_by_value = try allocator.alloc(?[]const u8, registry_value_max + 1);
    defer allocator.free(names_by_value);

    @memset(names_by_value, null);
    var entries = parsed.object.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        if (!operation_name_valid(name)) {
            try stderr.print("error: {s}: '{s}' is not an action name\n", .{ path, name });
            return error.RegistryInvalid;
        }
        const value: OperationValue = switch (entry.value_ptr.*) {
            .integer => |integer| std.math.cast(OperationValue, integer),
            else => null,
        } orelse {
            try stderr.print("error: {s}: the value of '{s}' must be an integer 0..{d}\n", .{
                path, name, registry_value_max,
            });
            return error.RegistryInvalid;
        };
        if (names_by_value[value]) |name_other| {
            try stderr.print("error: {s}: '{s}' and '{s}' both have value {d}\n", .{
                path, name_other, name, value,
            });
            return error.RegistryInvalid;
        }
        names_by_value[value] = name;
        try registry.append(.{ .name = name, .value = value });
    }

    // The writer below always writes root, so a registry without it was
    // not written by the scanner.
    const name_root = names_by_value[registry_value_root] orelse {
        try stderr.print("error: {s}: no '{s}' action with value {d}\n", .{
            path, registry_name_root, registry_value_root,
        });
        return error.RegistryInvalid;
    };
    if (!std.mem.eql(u8, name_root, registry_name_root)) {
        try stderr.print("error: {s}: value {d} belongs to '{s}', not '{s}'\n", .{
            path, registry_value_root, registry_name_root, name_root,
        });
        return error.RegistryInvalid;
    }
    std.mem.sort(OperationEntry, registry.items, {}, operation_entry_value_less);
}

/// A name becomes a Zig enum field and a TypeScript key.
fn operation_name_valid(name: []const u8) bool {
    // The bound a worker's failure body is sized by
    // (`protocol.worker_failure_body_max`).
    comptime assert(protocol.operation_name_max == diagnostic.operation_name_size_max);
    if (!snake_case_valid(name)) return false;
    return !std.mem.eql(u8, name, operation_name_reserved);
}

/// Lowercase letters, digits and `_`, not beginning with a digit, and
/// at most `diagnostic.operation_name_size_max` long: what an
/// operation's and a status's name is.
fn snake_case_valid(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name.len > diagnostic.operation_name_size_max) return false;
    if (std.ascii.isDigit(name[0])) return false;
    for (name) |char| {
        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char) and char != '_') return false;
    }
    return true;
}

/// The one name of `snake_case_valid` that cannot be an operation's:
/// the TypeScript adapter keeps operations in objects by name
/// (`packages/ts/src/codegen.ts`, `operationNameRefuse`), and in an
/// object literal `__proto__` sets the prototype.
const operation_name_reserved = "__proto__";

/// Why an annotation's operation name cannot be an operation's, by
/// the first rule it breaks, or null when it can be. An annotation's
/// name is letters, digits and `_` (`parse_annotation`): the only ways
/// it can fail are these.
pub fn operation_name_kind(name: []const u8) ?Kind {
    assert(name.len > 0);
    for (name) |char| assert(std.ascii.isAlphanumeric(char) or char == '_');
    if (name.len > diagnostic.operation_name_size_max) return .action_name_too_long;
    if (std.ascii.isDigit(name[0])) return .action_name_starts_with_digit;
    for (name) |char| {
        if (std.ascii.isUpper(char)) return .action_name_uppercase;
    }
    if (std.mem.eql(u8, name, operation_name_reserved)) return .action_name_reserved;
    assert(operation_name_valid(name));
    return null;
}

fn operation_entry_value_less(_: void, a: OperationEntry, b: OperationEntry) bool {
    return a.value < b.value;
}

fn string_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn registry_find(registry: []const OperationEntry, name: []const u8) ?usize {
    for (registry, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.name, name)) return index;
    }
    return null;
}

/// Give every scanned operation that is not yet in the registry the
/// next free value. New names are taken in alphabetical order, so the
/// numbers do not depend on the order the directory was walked in.
/// Existing entries are never changed. Returns how many were added.
pub fn registry_assign(
    allocator: std.mem.Allocator,
    diagnostics: *Diagnostics,
    registry: *std.ArrayList(OperationEntry),
    annotations: []const Annotation,
    stdout: anytype,
    stderr: anytype,
) !u32 {
    var added: u32 = 0;
    if (registry.items.len == 0) {
        try registry.append(.{ .name = registry_name_root, .value = registry_value_root });
        added += 1;
    }
    assert(registry.items[0].value == registry_value_root);

    var names_new = std.ArrayList([]const u8).init(allocator);
    defer names_new.deinit();

    for (annotations) |ann| {
        if (registry_find(registry.items, ann.operation) != null) continue;
        const listed = for (names_new.items) |name| {
            if (std.mem.eql(u8, name, ann.operation)) break true;
        } else false;
        if (!listed) try names_new.append(ann.operation);
    }
    std.mem.sort([]const u8, names_new.items, {}, string_less);

    // Sorted by value, so the last entry holds the highest one.
    var value_last: OperationValue = registry.items[registry.items.len - 1].value;
    for (names_new.items) |name| {
        if (operation_name_kind(name)) |kind| {
            const first = for (annotations) |ann| {
                if (std.mem.eql(u8, ann.operation, name)) break ann;
            } else unreachable; // `names_new` is read from them.
            diagnostics.add(annotation_diagnostic(kind, first, name));
            return error.RegistryInvalid;
        }
        if (value_last == registry_value_max) {
            try stderr.print("error: the operations file is full: values 1..{d} are " ++
                "taken and a value is never reused. No room for '.{s}'.\n", .{
                registry_value_max,
                name,
            });
            return error.RegistryFull;
        }
        value_last += 1;
        try registry.append(.{ .name = try allocator.dupe(u8, name), .value = value_last });
        try stdout.print("note: new action '.{s}' assigned value {d}\n", .{ name, value_last });
        added += 1;
    }
    return added;
}

/// Whether the scan gives operation `name` a `[cron]` phase.
pub fn cron_declared(annotations: []const Annotation, name: []const u8) bool {
    for (annotations) |ann| {
        if (ann.phase != .cron) continue;
        if (std.mem.eql(u8, ann.operation, name)) return true;
    }
    return false;
}

/// Every cron against where it is written: in a TypeScript file, with
/// its phases in its file; and at most `protocol.crons_max` of them,
/// refused from the first past it. Which phases a cron has is
/// `phases_check`'s (`annotation_binding.zig`), what its prefetch's
/// queries may take `cron_prefetch_check`'s. Each error is added to
/// `diagnostics`.
pub fn cron_check(diagnostics: *Diagnostics, annotations: []const Annotation) void {
    var cron_count: u32 = 0;
    for (annotations) |cron| {
        if (cron.phase != .cron) continue;
        assert(cron.binding == .none);
        cron_count += 1;
        if (cron_count == protocol.crons_max + 1) {
            diagnostics.add(annotation_diagnostic(.crons_too_many, cron, ""));
        }
        // Every collected annotation's file has an adapter
        // (`scan_file_content`).
        const adapter = find_adapter(cron.file) orelse unreachable;
        if (adapter.runtime != .sidecar) {
            diagnostics.add(annotation_diagnostic(.cron_in_zig, cron, ""));
        }
        for (annotations) |other| {
            if (!std.mem.eql(u8, other.operation, cron.operation)) continue;
            switch (other.phase) {
                // A second [cron] is reported as a duplicate handler.
                .cron => continue,
                .prefetch, .execute => {},
                // A cron cannot have one (`phases_check`).
                .translate, .render, .worker => continue,
            }
            if (!std.mem.eql(u8, other.file, cron.file)) {
                diagnostics.add(diagnostic.make(
                    .cron_phase_in_other_file,
                    other.file_index,
                    other.span,
                    .{
                        .annotation = other.span,
                        .related = .{ .file = cron.file_index, .span = cron.span },
                    },
                ));
            }
        }
    }
}

/// A cron's prefetch is run by the server, always: the sidecar is called
/// once, for the handle. So its queries must be ones the build extracted
/// (`prefetch_plan`, one trip), and each parameter one the server has
/// with no request: the operation's time, `ctx.now` as it is, or a
/// number. Run after the queries are extracted. Each error is added to
/// `diagnostics`, at the prefetch's annotation.
pub fn cron_prefetch_check(diagnostics: *Diagnostics, annotations: []const Annotation) void {
    for (annotations) |prefetch| {
        if (prefetch.phase != .prefetch) continue;
        if (!cron_declared(annotations, prefetch.operation)) continue;
        const runnable = if (prefetch.two_trips != null) false else for (
            prefetch.prefetch_queries,
        ) |query| {
            const params_known = for (query.params) |param| {
                switch (param.source) {
                    .now, .literal_int => {},
                    // A cron has no browser: no visitor, no user.
                    .id, .body_field, .body_json_array, .visitor, .user => break false,
                }
            } else true;
            if (!params_known) break false;
        } else true;
        if (runnable) continue;
        diagnostics.add(annotation_diagnostic(.cron_prefetch_needs_request, prefetch, ""));
    }
}

/// Mark as reads the operations whose scanned `[handle]` cannot write,
/// as workers those with a `[worker]` phase, and as submitted those a
/// worker names (`targets`).
pub fn registry_derive_mutations(
    registry: []OperationEntry,
    annotations: []const Annotation,
    files: []const FileRecord,
    targets: []const WorkerTarget,
) void {
    for (registry) |*entry| {
        assert(entry.mutation);
        assert(!entry.worker);
        assert(!entry.submitted);
        if (entry.value == registry_value_root) {
            entry.mutation = false;
            continue;
        }
        entry.worker = worker_declared(annotations, entry.name);
        entry.submitted = annotation_binding.worker_target_find(targets, entry.name) != null;
        // `worker_targets_check` refused a worker a worker names.
        if (entry.worker) assert(!entry.submitted);
        // A worker has no [handle]: a mutation keeps it out of the
        // reads. A submitted operation's commit is in the log, with the
        // end of the run it records, whatever it writes.
        if (entry.worker or entry.submitted) continue;
        entry.mutation = operation_may_write(annotations, files, entry.name);
    }
}

/// Whether operation `name`'s scanned `[handle]` may write or dispatch.
/// A skipped `[handle]` cannot. An operation with no `[handle]` in the
/// scan, or one whose body cannot be read, is taken to.
pub fn operation_may_write(
    annotations: []const Annotation,
    files: []const FileRecord,
    name: []const u8,
) bool {
    const handle: Annotation = for (annotations) |ann| {
        if (ann.phase == .execute and std.mem.eql(u8, ann.operation, name)) break ann;
    } else return true;
    const function = switch (handle.binding) {
        .function => |function| function,
        .skipped => return false,
        // Said already, and the build stops on it before the project's
        // tables are written.
        .refused => return false,
        // Only a [cron] binds none.
        .none => unreachable,
    };
    const content = for (files) |file| {
        if (std.mem.eql(u8, file.path, handle.file)) break file.content;
    } else return true;
    const line_comment = comment_prefix(handle.file) orelse return true;
    return handle_may_write(function.body.text(content), line_comment);
}

fn registry_checksum(allocator: std.mem.Allocator, registry: []const OperationEntry) !u32 {
    const entries = try allocator.alloc(protocol.RegistryEntry, registry.len);
    defer allocator.free(entries);

    for (registry, entries) |source, *target| {
        target.* = .{ .name = source.name, .value = source.value };
    }
    return protocol.registry_checksum_entries(entries);
}

/// Statuses the framework itself produces, whatever the project.
/// Every handler can return `ok`; `storage_error` is what a request
/// gets when its handler's result cannot be used.
pub const statuses_framework = [_][]const u8{ "ok", "storage_error" };

/// The project's status list: the framework's, then every status a
/// scanned `[handle]` returns, by name. A status crosses the wire as
/// its name and its number is stored nowhere, so unlike operations the
/// numbers may change from build to build. A status that cannot be
/// one, and the status that passes the limit, are added to
/// `diagnostics`, where the `[handle]` that returns it names it.
/// `op_statuses` are read from the bodies of `files`
/// (`extract_statuses_from_handle`).
pub fn statuses_collect(
    allocator: std.mem.Allocator,
    diagnostics: *Diagnostics,
    annotations: []const Annotation,
    files: []const FileRecord,
    op_statuses: []const OperationStatuses,
) !std.ArrayList([]const u8) {
    var statuses = std.ArrayList([]const u8).init(allocator);
    errdefer statuses.deinit();

    // Status is an enum(u8) numbered from 1.
    const statuses_max = std.math.maxInt(u8);
    for (op_statuses) |operation| {
        for (operation.statuses) |name| {
            if (!snake_case_valid(name)) {
                diagnostics.add(status_diagnostic(
                    .status_name_invalid,
                    annotations,
                    files,
                    operation.operation,
                    name,
                ));
                continue;
            }
            const listed = for (statuses.items) |existing| {
                if (std.mem.eql(u8, existing, name)) break true;
            } else for (statuses_framework) |existing| {
                if (std.mem.eql(u8, existing, name)) break true;
            } else false;
            if (listed) continue;
            if (statuses.items.len + statuses_framework.len == statuses_max) {
                diagnostics.add(status_diagnostic(
                    .statuses_too_many,
                    annotations,
                    files,
                    operation.operation,
                    name,
                ));
            }
            try statuses.append(name);
        }
    }
    std.mem.sort([]const u8, statuses.items, {}, string_less);
    try statuses.insertSlice(0, &statuses_framework);
    if (diagnostics.errors_total == 0) assert(statuses.items.len <= statuses_max);
    return statuses;
}

/// A diagnostic about `status`, which `operation`'s `[handle]` returns:
/// at where its body names it, under its annotation.
fn status_diagnostic(
    kind: Kind,
    annotations: []const Annotation,
    files: []const FileRecord,
    operation: []const u8,
    status: []const u8,
) Diagnostic {
    const handle = for (annotations) |ann| {
        if (ann.phase == .execute and std.mem.eql(u8, ann.operation, operation)) break ann;
    } else unreachable; // A status is read from a [handle].
    // A status the framework's are not is read from a body: a skipped
    // [handle] returns only `ok`.
    assert(handle.binding == .function);
    const content = files[handle.file_index].content;
    const place = status_returned(handle, content, status) orelse unreachable;
    assert(place.file == handle.file_index);
    return diagnostic.make(kind, handle.file_index, place.span, .{
        .annotation = handle.span,
        .name = status,
    });
}

/// The `Status` enum of the project file.
fn emit_status_enum(w: anytype, statuses: []const []const u8) !void {
    assert(statuses.len >= statuses_framework.len);
    assert(statuses.len <= std.math.maxInt(u8));
    try w.writeAll(
        \\/// Every status a handler of this project returns, plus the framework's
        \\/// own. A status crosses the wire as its name; the numbers are not
        \\/// stored anywhere and may change between builds.
        \\pub const Status = enum(u8) {
        \\
    );
    for (statuses, 1..) |name, value| {
        try w.print("    {s} = {d},\n", .{ name, value });
    }
    try w.writeAll(
        \\
        \\    pub fn from_string(name: []const u8) ?Status {
        \\        inline for (@typeInfo(Status).@"enum".fields) |f| {
        \\            if (std.mem.eql(u8, f.name, name)) return @enumFromInt(f.value);
        \\        }
        \\        return null;
        \\    }
        \\};
        \\
        \\
    );
}

/// `Operation.is_worker`, as a method body inside the enum.
pub fn emit_is_worker(w: anytype, registry: []const OperationEntry) !void {
    assert(registry.len > 0);
    assert(!registry[0].worker);
    try w.writeAll(
        \\    /// The operation is a worker: it has a [worker] phase, and is run
        \\    /// for a dispatch. A request never runs it. An operation with no
        \\    /// handler in the scan is not known to be one.
        \\    pub fn is_worker(op: Operation) bool {
        \\        return switch (op) {
        \\
    );
    for ([_]bool{ true, false }) |worker| {
        var count: u32 = 0;
        for (registry) |entry| {
            if (entry.worker != worker) continue;
            try w.print("            .{s},\n", .{entry.name});
            count += 1;
        }
        // An arm with no operations is not valid Zig. Root is never a
        // worker, so only the worker arm can be empty.
        if (count > 0) try w.print("            => {},\n", .{worker});
        if (count == 0) assert(worker);
    }
    try w.writeAll(
        \\        };
        \\    }
        \\
    );
}

fn emit_operations_section(
    allocator: std.mem.Allocator,
    w: anytype,
    registry: []const OperationEntry,
    statuses: []const []const u8,
) !void {
    assert(statuses.len >= statuses_framework.len);
    assert(statuses.len <= std.math.maxInt(u8));
    assert(registry.len > 0);
    assert(registry[0].value == registry_value_root);
    assert(!registry[0].mutation);

    try w.writeAll(
        \\/// The project's operations, from operations.json. A value stands for
        \\/// its operation on the wire and in every WAL entry, so it never
        \\/// changes and is never given to another name. New operations are
        \\/// assigned the next value by the scanner.
        \\pub const Operation = enum(u16) {
        \\
    );
    for (registry) |entry| {
        try w.print("    {s} = {d},\n", .{ entry.name, entry.value });
    }
    try w.writeAll(
        \\
        \\    /// Derived by the scanner from each [handle]: an operation is a
        \\    /// read only when its handler cannot write or dispatch. An
        \\    /// operation with no handler in the scan is a write.
        \\    pub fn is_mutation(op: Operation) bool {
        \\        return switch (op) {
        \\
    );
    for ([_]bool{ false, true }) |mutation| {
        var count: u32 = 0;
        for (registry) |entry| {
            if (entry.mutation != mutation) continue;
            try w.print("            .{s},\n", .{entry.name});
            count += 1;
        }
        // An arm with no operations is not valid Zig. Root is always a
        // read, so only the write arm can be empty.
        if (count > 0) try w.print("            => {},\n", .{mutation});
        if (count == 0) assert(mutation);
    }
    try w.writeAll(
        \\        };
        \\    }
        \\
        \\
    );
    try emit_is_worker(w, registry);
    try w.writeAll(
        \\
        \\    pub fn from_string(name: []const u8) ?Operation {
        \\        inline for (@typeInfo(Operation).@"enum".fields) |f| {
        \\            if (std.mem.eql(u8, f.name, name)) return @enumFromInt(f.value);
        \\        }
        \\        return null;
        \\    }
        \\};
        \\
        \\
    );
    try emit_status_enum(w, statuses);
    try w.writeAll(
        \\/// Checksum of the registry above, as the scanner computed it from
        \\/// operations.json. A sidecar reports the checksum of its registry
        \\/// in READY and the server refuses a different one. protocol.zig
        \\/// asserts at comptime that this equals the enum's own checksum.
        \\
    );
    try w.print(
        "pub const registry_checksum: u32 = 0x{x:0>8};\n",
        .{try registry_checksum(allocator, registry)},
    );
}

fn registry_write(
    allocator: std.mem.Allocator,
    path: []const u8,
    registry: []const OperationEntry,
) !void {
    var buf = std.ArrayList(u8).init(allocator);
    defer buf.deinit();

    const w = buf.writer();
    try w.writeAll("{\n");
    for (registry, 0..) |entry, index| {
        if (index > 0) try w.writeAll(",\n");
        try w.print("  \"{s}\": {d}", .{ entry.name, entry.value });
    }
    try w.writeAll("\n}\n");

    const file = try std.fs.cwd().createFile(path, .{});
    defer file.close();

    try file.writeAll(buf.items);
}

/// The annotation manifest as JSON, as it is hashed: the file written
/// has the build's digest besides (`manifest_file_text`).
/// This is the contract between the scanner and language adapters.
/// Annotations are sorted by file + line for deterministic output
/// regardless of filesystem directory walk order.
pub fn manifest_text(
    arena: std.mem.Allocator,
    annotations: []const Annotation,
    targets: []const WorkerTarget,
    op_statuses: []const OperationStatuses,
    body_max: ?u32,
) ![]const u8 {
    // Sort for deterministic output — filesystem walk order varies.
    const sorted = try arena.dupe(Annotation, annotations);
    std.mem.sort(Annotation, sorted, {}, struct {
        fn less(_: void, a: Annotation, b: Annotation) bool {
            const file_cmp = std.mem.order(u8, a.file, b.file);
            if (file_cmp != .eq) return file_cmp == .lt;
            return a.line < b.line;
        }
    }.less);

    var buf = std.ArrayList(u8).init(arena);
    const w = buf.writer();

    // The project's body limit, for the SDK to refuse at `route` what
    // the server refuses (codegen.ts). Only when set: without it the
    // SDK has the framework's default.
    try w.writeAll("{\n");
    if (body_max) |limit| try w.print("  \"body_max\": {d},\n", .{limit});
    try w.writeAll("  \"annotations\": [\n");
    for (sorted, 0..) |ann, i| {
        if (i > 0) try w.writeAll(",\n");
        // Line numbers are intentionally omitted from the committed manifest.
        // They churn on every unrelated handler edit and pollute the CI
        // `git diff --exit-code` drift check. Codegen locates function
        // bodies by searching for the `// [phase] .operation` annotation
        // marker, which is stable under line-number drift.
        // `runtime` is the language-runtime tag from the LanguageAdapter
        // that owns this file's extension. Recorded per-annotation so
        // downstream consumers (Phase 2's dispatcher table) can route
        // each operation to the right runtime.
        //
        // `find_adapter` is unreachable-null here: every collected
        // annotation came through `scan_file_content`, which only
        // proceeds if `find_adapter(path)` returned a value. By
        // construction `ann.file` matches an adapter's extension.
        const adapter = find_adapter(ann.file) orelse unreachable;
        try w.print("    {{ \"phase\": \"{s}\", \"operation\": \"{s}\", " ++
            "\"file\": \"{s}\", \"runtime\": \"{s}\", \"has_body\": {s}", .{
            @tagName(ann.phase),
            ann.operation,
            ann.file,
            @tagName(adapter.runtime),
            if (ann.binding == .function) "true" else "false",
        });
        try emit_manifest_function(w, ann);

        // Include route match for translate (route) phase annotations.
        if (ann.route_match) |rm| {
            try w.print(", \"route_match\": {{ \"method\": \"{s}\", \"pattern\": \"{s}\"", .{
                @tagName(rm.method), rm.pattern,
            });
            if (rm.query_params.len > 0) {
                try w.writeAll(", \"query_params\": [");
                for (rm.query_params, 0..) |name, qi| {
                    if (qi > 0) try w.writeAll(", ");
                    try w.print("\"{s}\"", .{name});
                }
                try w.writeAll("]");
            }
            try w.writeAll(" }");
        }
        // Whether a page of the operation held open is sent again (the
        // project file holds the same, `live_operations`).
        if (ann.phase == .translate) try w.print(", \"live\": {}", .{ann.live});

        // The queries the server runs itself for a sidecar operation
        // (one round trip), as the parameters each is given, in terms
        // of the routed message. The server runs them before `route`
        // has run, on parameters it took from the request; the sidecar
        // works out from this list what `route`'s result calls for and
        // refuses the server's rows if the two differ. Absent when the
        // operation takes two round trips.
        if (ann.phase == .prefetch and adapter.runtime == .sidecar and ann.two_trips == null) {
            try emit_manifest_queries(w, ann.prefetch_queries);
        }

        // The names a sidecar handler's prefetch returns its queries
        // under, in the order it makes them: how the sidecar names the
        // row sets it is given, whoever ran the queries.
        if (ann.phase == .prefetch and adapter.runtime == .sidecar) {
            try w.writeAll(", \"keys\": [");
            for (ann.prefetch_keys, 0..) |key, key_index| {
                if (key_index > 0) try w.writeAll(", ");
                try w.print("{{ \"key\": \"{s}\", \"mode\": \"{s}\" }}", .{
                    key.key,
                    switch (key.mode) {
                        .query => "query",
                        .query_all => "queryAll",
                    },
                });
            }
            try w.writeAll("]");
        }

        if (ann.phase == .worker) try emit_manifest_worker(w, ann, targets);
        if (ann.phase == .cron) try emit_manifest_cron(w, ann);

        // Include statuses for execute (handle) phase annotations.
        if (ann.phase == .execute) {
            for (op_statuses) |os| {
                if (std.mem.eql(u8, os.operation, ann.operation)) {
                    try w.writeAll(", \"statuses\": [");
                    for (os.statuses, 0..) |s, j| {
                        if (j > 0) try w.writeAll(", ");
                        try w.print("\"{s}\"", .{s});
                    }
                    try w.writeAll("]");
                    break;
                }
            }
        }

        try w.writeAll(" }");
    }
    try w.writeAll("\n  ]\n}\n");
    return buf.items;
}

/// The name of the function an annotation binds, in its manifest
/// entry, right after `has_body`: the name the adapter imports it by
/// (`Annotation.binding`). Only an annotation that binds a function has
/// one; a skipped handle and a cron have none.
pub fn emit_manifest_function(w: anytype, ann: Annotation) !void {
    switch (ann.binding) {
        .none => assert(ann.phase == .cron),
        .skipped => assert(ann.phase == .execute),
        .function => |function| {
            assert(ann.phase != .cron);
            assert(function.name.len > 0);
            assert(function.line > ann.line);
            try w.print(", \"function\": \"{s}\"", .{function.name});
        },
        // The build stops on a refusal before it writes the manifest.
        .refused => unreachable,
    }
}

/// A worker in its manifest entry: its timeout, what the server allows
/// a run of it; the operation that runs when it fails; and the
/// operations its body names, in the order it names them (`targets`).
/// The project file holds the same (`worker_timeouts_ms`,
/// `worker_failures`, `worker_operations`).
pub fn emit_manifest_worker(w: anytype, ann: Annotation, targets: []const WorkerTarget) !void {
    assert(ann.phase == .worker);
    try w.print(", \"timeout_ms\": {d}", .{worker_timeout_ms(ann)});
    try w.print(", \"failed\": \"{s}\"", .{ann.failed.?});
    try w.writeAll(", \"operations\": [");
    var count: u32 = 0;
    for (targets) |target| {
        if (target.failure) continue;
        if (!std.mem.eql(u8, target.worker, ann.operation)) continue;
        if (count > 0) try w.writeAll(", ");
        try w.print("\"{s}\"", .{target.operation});
        count += 1;
    }
    try w.writeAll("]");
}

/// A cron's interval in its manifest entry: what the server waits from
/// the end of one run to the start of the next (the project file holds
/// the same, `cron_intervals_ms`).
pub fn emit_manifest_cron(w: anytype, ann: Annotation) !void {
    assert(ann.phase == .cron);
    assert(ann.binding == .none);
    try w.print(", \"every_ms\": {d}", .{ann.every_ms.?});
}

fn emit_server_param(w: anytype, param: ServerParam) !void {
    switch (param) {
        .path_id => try w.writeAll(".{ .source = .id, .field = \"\", .int_val = 0 }"),
        .zero_id => try w.writeAll(".{ .source = .zero_id, .field = \"\", .int_val = 0 }"),
        .path_param => |name| try w.print(
            ".{{ .source = .path_param, .field = \"{s}\", .int_val = 0 }}",
            .{name},
        ),
        .body_field => |body_field| try w.print(
            ".{{ .source = .body_field, .field = \"{s}\", .int_val = 0, .absent = .{s} }}",
            .{ body_field.field, @tagName(body_field.absent) },
        ),
        .query_param => |query| try w.print(
            ".{{ .source = .query_param, .field = \"{s}\", .int_val = 0, " ++
                ".absent = .{s}, .fallback = \"{}\" }}",
            .{ query.name, @tagName(query.absent), std.zig.fmtEscapes(query.fallback) },
        ),
        .literal_int => |value| try w.print(
            ".{{ .source = .literal_int, .field = \"\", .int_val = {d} }}",
            .{value},
        ),
        .body_json_array => |array| try w.print(
            ".{{ .source = .body_json_array, " ++
                ".field = \"{s}\", .subfield = \"{s}\", .int_val = 0 }}",
            .{ array.field, array.subfield },
        ),
        .now => try w.writeAll(".{ .source = .now, .field = \"\", .int_val = 0 }"),
        .visitor => try w.writeAll(".{ .source = .visitor, .field = \"\", .int_val = 0 }"),
        .user => try w.writeAll(".{ .source = .user, .field = \"\", .int_val = 0 }"),
    }
}

pub fn emit_manifest_queries(w: anytype, queries: []const PrefetchQuery) !void {
    try w.writeAll(", \"queries\": [");
    for (queries, 0..) |query, query_index| {
        if (query_index > 0) try w.writeAll(", ");
        try w.writeAll("{ \"params\": [");
        for (query.params, 0..) |param, param_index| {
            if (param_index > 0) try w.writeAll(", ");
            switch (param.source) {
                .id => try w.writeAll("{ \"source\": \"id\" }"),
                .body_field => try w.print(
                    "{{ \"source\": \"body_field\", \"field\": \"{s}\" }}",
                    .{param.field},
                ),
                .literal_int => try w.print(
                    "{{ \"source\": \"literal_int\", \"value\": {d} }}",
                    .{param.int_val},
                ),
                .body_json_array => try w.print(
                    "{{ \"source\": \"body_json_array\", \"field\": \"{s}\", " ++
                        "\"subfield\": \"{s}\" }}",
                    .{ param.field, param.subfield },
                ),
                .now => try w.writeAll("{ \"source\": \"now\" }"),
                .visitor => try w.writeAll("{ \"source\": \"visitor\" }"),
                .user => try w.writeAll("{ \"source\": \"user\" }"),
            }
        }
        try w.writeAll("] }");
    }
    try w.writeAll("]");
}

/// The project's route table, from the `// match` directives. Sorted by
/// specificity: literal segments before parameters, longer patterns
/// before shorter. It is the single source of truth for routing in
/// every language.
pub fn emit_routes_section(
    allocator: std.mem.Allocator,
    w: anytype,
    annotations: []const Annotation,
) !void {
    // Collect route entries from translate-phase annotations.
    const RouteEntry = struct {
        operation: []const u8,
        method: []const u8,
        pattern: []const u8,
        query_params: []const []const u8,
    };
    var routes = std.ArrayList(RouteEntry).init(allocator);
    defer routes.deinit();

    for (annotations) |ann| {
        if (ann.phase != .translate) continue;
        const rm = ann.route_match orelse continue;
        // A route is data for every language: the method and pattern
        // that select an operation. Which runtime then serves the
        // operation is the dispatch table's business, not the route's.
        try routes.append(.{
            .operation = ann.operation,
            .method = @tagName(rm.method),
            .pattern = rm.pattern,
            .query_params = rm.query_params,
        });
    }

    // Sort by specificity: more specific patterns first.
    // Within same specificity, sort by operation name for determinism.
    const SortCtx = struct {
        fn specificity(pattern: []const u8) u32 {
            // Count literal segments (non-param). More literals = more specific.
            if (std.mem.eql(u8, pattern, "/")) return 0;
            var score: u32 = 0;
            const has_leading_slash = pattern.len > 0 and pattern[0] == '/';
            var rest: []const u8 = if (has_leading_slash) pattern[1..] else pattern;
            while (rest.len > 0) {
                const slash = std.mem.indexOfScalar(u8, rest, '/');
                const seg = if (slash) |s| rest[0..s] else rest;
                if (seg.len > 0 and seg[0] != ':') score += 1;
                score += 1; // total segment count for tiebreaking
                rest = if (slash) |s| rest[s + 1 ..] else "";
            }
            return score;
        }

        fn less_than(_: void, a: RouteEntry, b: RouteEntry) bool {
            const sa = specificity(a.pattern);
            const sb = specificity(b.pattern);
            if (sa != sb) return sa > sb; // more specific first
            return std.mem.order(u8, a.operation, b.operation) == .lt;
        }
    };
    std.mem.sort(RouteEntry, routes.items, {}, SortCtx.less_than);

    try w.writeAll(
        \\/// The routes, from the handlers' `// match` directives, most specific
        \\/// pattern first. `Route` is the framework's route type for this
        \\/// project's operations. Worker operations have no route.
        \\pub fn routes(comptime Route: type) []const Route {
        \\
    );
    if (routes.items.len == 0) {
        try w.writeAll("    return &.{};\n}\n");
        return;
    }
    try w.writeAll("    return &[_]Route{\n");

    for (routes.items) |route| {
        try w.print("        .{{ .operation = .{s}, .method = .{s}, " ++
            ".pattern = \"{s}\", .query_params = &.{{", .{
            route.operation, route.method, route.pattern,
        });
        // As `zig fmt` writes a list: spaces inside the braces once
        // there are two elements. The committed file must pass both
        // the format check and the freshness check.
        const names = route.query_params;
        if (names.len > 1) try w.writeAll(" ");
        for (names, 0..) |name, qi| {
            if (qi > 0) try w.writeAll(", ");
            try w.print("\"{s}\"", .{name});
        }
        if (names.len > 1) try w.writeAll(" ");
        try w.writeAll("} },\n");
    }

    try w.writeAll("    };\n}\n");
}

/// A phase of a native operation as the generated table names it: the
/// file its function is in, as `@import` takes it from the table's
/// directory, and the function's name in that file.
pub const BoundPhase = struct {
    import_path: []const u8,
    name: []const u8,
};

/// A native operation's phases, each the function under its
/// annotation, in whichever file and under whichever name. Null
/// `handle`: the request's `[handle]` has no function under it.
pub const HandlerBinding = struct {
    operation: []const u8,
    route: BoundPhase,
    prefetch: BoundPhase,
    handle: ?BoundPhase,
    render: BoundPhase,
};

/// The project's native (Zig) handlers, in registry order: every
/// operation whose phases run natively (an operation's phases share a
/// runtime, the check in `scan`). `out_dir` is the directory the table
/// is written to; import paths are relative to it, as `@import` wants
/// them.
pub fn handler_bindings_collect(
    arena: std.mem.Allocator,
    annotations: []const Annotation,
    registry: []const OperationEntry,
    targets: []const WorkerTarget,
    out_dir: []const u8,
) ![]const HandlerBinding {
    var bindings = std.ArrayList(HandlerBinding).init(arena);
    for (registry) |entry| {
        const first: Annotation = for (annotations) |ann| {
            if (std.mem.eql(u8, ann.operation, entry.name)) break ann;
        } else continue;
        // Every annotation came through the walk, from a file an
        // adapter claims.
        const adapter = find_adapter(first.file) orelse unreachable;
        if (adapter.runtime != .native) continue;

        // A native operation is a request: a `[worker]` and a `[cron]`
        // in a Zig file are refused (`phases_check`, `cron_check`), and
        // so is a worker that names one (`worker_targets_check`).
        const kind = annotation_binding.operation_kind(annotations, targets, entry.name);
        assert(kind == .request);
        const name = entry.name;
        const route = try handler_phase_bound(arena, annotations, name, .translate, out_dir);
        const prefetch = try handler_phase_bound(arena, annotations, name, .prefetch, out_dir);
        const handle = try handler_phase_bound(arena, annotations, name, .execute, out_dir);
        const render = try handler_phase_bound(arena, annotations, name, .render, out_dir);
        // A request's route, prefetch and render are functions; only its
        // handle may have none (`phase_need`).
        assert(route != null);
        assert(prefetch != null);
        assert(render != null);
        try bindings.append(.{
            .operation = entry.name,
            .route = route.?,
            .prefetch = prefetch.?,
            .handle = handle,
            .render = render.?,
        });
    }
    return bindings.items;
}

/// The function under `phase` of a native request, as the table names
/// it. Null: a `[handle]` with no function under it.
fn handler_phase_bound(
    arena: std.mem.Allocator,
    annotations: []const Annotation,
    operation: []const u8,
    phase: Phase,
    out_dir: []const u8,
) !?BoundPhase {
    // A request has each of its four phases once (`phases_check`,
    // `duplicate_check`): the build stops before it writes a table.
    const found: Annotation = for (annotations) |ann| {
        if (ann.phase == phase and std.mem.eql(u8, ann.operation, operation)) break ann;
    } else unreachable;
    const bound = switch (found.binding) {
        .function => |function| function,
        .skipped => {
            assert(phase == .execute);
            return null;
        },
        // Only a `[cron]` binds none; the build stops on a refusal
        // before it writes a table.
        .none, .refused => unreachable,
    };
    assert(bound.name.len > 0);

    const relative = try std.fs.path.relative(arena, out_dir, found.file);
    // `@import` takes forward slashes on every platform.
    std.mem.replaceScalar(u8, relative, std.fs.path.sep, '/');
    assert(std.mem.endsWith(u8, relative, ".zig"));
    return .{ .import_path = relative, .name = bound.name };
}

/// The table `framework/handler_dispatch.zig` derives dispatch from:
/// for each native operation, its four phases by the functions under
/// their annotations. Zig requires string literals for `@import`, so
/// this is the one part of dispatch that cannot be derived.
pub fn emit_handlers(w: anytype, bindings: []const HandlerBinding) !void {
    try w.writeAll(
        \\/// The project's native (Zig) handlers, by operation: each phase is the
        \\/// function under its annotation. An operation that is not here runs in
        \\/// the sidecar. The framework derives dispatch from this table.
        \\
    );
    if (bindings.len == 0) {
        // As `zig fmt` writes an empty struct.
        try w.writeAll("pub const handlers = struct {};\n");
        return;
    }
    try w.writeAll("pub const handlers = struct {\n");
    for (bindings) |binding| {
        try w.print("    pub const {s} = struct {{\n", .{binding.operation});
        try emit_handler_phase(w, "route", binding.route);
        try emit_handler_phase(w, "prefetch", binding.prefetch);
        if (binding.handle) |handle| {
            try emit_handler_phase(w, "handle", handle);
        } else {
            // No function: the framework answers `ok` and writes
            // nothing (`handler.handle_skipped`).
            try w.writeAll("        pub const handle = null;\n");
        }
        try emit_handler_phase(w, "render", binding.render);
        try w.writeAll("    };\n");
    }
    try w.writeAll("};\n");
}

fn emit_handler_phase(w: anytype, phase: []const u8, bound: BoundPhase) !void {
    try w.print(
        "        pub const {s} = @import(\"{s}\").{s};\n",
        .{ phase, bound.import_path, bound.name },
    );
}

/// Write the project file and the manifest, each with the digest of
/// both (`build_digest`). The project file is everything about a project
/// that is compiled into its server. It imports only `std` and the
/// project's own native handlers, so it is the same text wherever the
/// project lives; the framework supplies the types of its tables
/// (`framework/project.zig`). The manifest is what the language adapters
/// generate a sidecar's table from. One is never written without the
/// other: a server and a sidecar's table are of one build, or say not.
fn generated_write(
    allocator: std.mem.Allocator,
    project_zig_path: []const u8,
    manifest_path: []const u8,
    annotations: []const Annotation,
    registry: []const OperationEntry,
    targets: []const WorkerTarget,
    statuses: []const []const u8,
    op_statuses: []const OperationStatuses,
    body_max: ?u32,
    run_dir: ?[]const u8,
    /// The project file's text for the files it embeds: those the server
    /// serves (`annotation_files.project_text`) and the project's tables
    /// (`annotation_migrations.project_text`); empty when there is none.
    embedded_text: []const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const out_dir = std.fs.path.dirname(project_zig_path) orelse ".";
    const project_text = try std.mem.concat(arena, u8, &.{
        try project_zig_text(
            arena,
            annotations,
            registry,
            targets,
            statuses,
            body_max,
            out_dir,
        ),
        try annotation_statuses.project_text(arena, op_statuses, registry),
        embedded_text,
    });
    const manifest = try annotation_client.manifest_run_add(
        arena,
        try manifest_text(arena, annotations, targets, op_statuses, body_max),
        run_dir,
    );
    const digest = build_digest(project_text, manifest);

    var project_file = std.ArrayList(u8).init(arena);
    try project_file.appendSlice(project_text);
    try project_zig_digest_write(project_file.writer(), digest);
    const manifest_file = try manifest_file_text(arena, manifest, digest);

    // Pair assertions: each file is the text hashed and the digest, the
    // project file's after its text, the manifest's on its second line.
    assert(std.mem.startsWith(u8, project_file.items, project_text));
    const digest_line_end = std.mem.indexOfScalarPos(u8, manifest_file, 2, '\n').? + 1;
    assert(std.mem.eql(u8, manifest_file[0..2], manifest[0..2]));
    assert(std.mem.eql(u8, manifest_file[digest_line_end..], manifest[2..]));

    {
        const file = try std.fs.cwd().createFile(project_zig_path, .{});
        defer file.close();

        try file.writeAll(project_file.items);
    }
    {
        const file = try std.fs.cwd().createFile(manifest_path, .{});
        defer file.close();

        try file.writeAll(manifest_file);
    }
}

const build_digest_domain = "tiger-web build digest 1\n";

/// The digest of a build: the first 16 bytes (big-endian) of SHA-256
/// over the domain, then each text after its length (u64, little-
/// endian), the project file's text and the manifest's, as hashed
/// before the digest is written into either. A sidecar states in READY
/// the digest of the build its table was generated in, and the server
/// refuses another build's.
pub fn build_digest(project_text: []const u8, manifest: []const u8) u128 {
    assert(project_text.len > 0);
    assert(std.mem.startsWith(u8, manifest, "{\n"));
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(build_digest_domain);
    for ([_][]const u8{ project_text, manifest }) |text| {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, @intCast(text.len), .little);
        hasher.update(&length);
        hasher.update(text);
    }
    var hash: [32]u8 = undefined;
    hasher.final(&hash);
    return std.mem.readInt(u128, hash[0..16], .big);
}

/// The end of the project file, after its text: the build's digest.
/// As `zig fmt` would write it (the test of `project_zig_text`).
pub fn project_zig_digest_write(w: anytype, digest: u128) !void {
    try w.writeAll(
        \\
        \\/// The digest of this build: of this file's text above this comment
        \\/// and of the manifest written with it, as the scanner computed it.
        \\/// A sidecar states in READY the digest of the build its table was
        \\/// generated in, and the server refuses a sidecar of another build.
        \\
    );
    try w.print("pub const build_digest: u128 = 0x{x:0>32};\n", .{digest});
}

/// The manifest file: its text with the build's digest on the second
/// line, first of the object's fields, where the adapter's codegen
/// reads it.
pub fn manifest_file_text(
    arena: std.mem.Allocator,
    manifest: []const u8,
    digest: u128,
) ![]const u8 {
    assert(std.mem.startsWith(u8, manifest, "{\n"));
    return std.fmt.allocPrint(arena, "{{\n  \"build_digest\": \"{x:0>32}\",\n{s}", .{
        digest,
        manifest[2..],
    });
}

/// The project file's text, as `zig fmt` would write it: the file is
/// committed, and `zig fmt --check` reads every file of a repository
/// (a test renders it with `std.zig.Ast` and compares). `out_dir` is the
/// directory it is written to, for the native handlers' imports.
pub fn project_zig_text(
    arena: std.mem.Allocator,
    annotations: []const Annotation,
    registry: []const OperationEntry,
    targets: []const WorkerTarget,
    statuses: []const []const u8,
    body_max: ?u32,
    out_dir: []const u8,
) ![]const u8 {
    if (body_max) |limit| {
        assert(limit >= http.body_max_floor);
        assert(limit <= http.body_max_ceiling);
    }
    var buf = std.ArrayList(u8).init(arena);
    const w = buf.writer();

    try w.writeAll(
        \\// Auto-generated by annotation scanner — do not edit.
        \\//
        \\// This project as its server is compiled with it: operations,
        \\// statuses, routes, the queries the server runs itself, the
        \\// workers' timeouts, failure operations and the operations they
        \\// name, the crons' intervals, the live operations, and the native
        \\// handlers. The framework supplies the table types.
        \\
        \\const std = @import("std");
        \\
        \\
    );
    if (body_max) |limit| {
        // One number for both: the body of a request to a sidecar
        // handler is its message's on one trip (`src/app.zig`).
        try w.print(
            \\/// `body_max` in `.tigerweb`: the most bytes of a request's body,
            \\/// and of the data `route` returns, as JSON.
            \\pub const request_body_max = {d};
            \\pub const body_max = {d};
            \\
            \\
        , .{ limit, limit });
    }
    try emit_operations_section(arena, w, registry, statuses);
    try w.writeAll("\n");
    try emit_routes_section(arena, w, annotations);
    try w.writeAll("\n");
    try emit_prefetch_section(w, annotations, registry);
    try w.writeAll("\n");
    try emit_worker_timeouts_section(w, annotations, registry);
    try w.writeAll("\n");
    try emit_worker_failures_section(w, annotations, registry);
    try w.writeAll("\n");
    try emit_worker_operations_section(w, registry, targets);
    try w.writeAll("\n");
    try emit_cron_intervals_section(w, annotations, registry);
    try w.writeAll("\n");
    try emit_live_section(w, annotations, registry);
    try w.writeAll("\n");
    try emit_prefetch_keys_section(w, annotations, registry);
    try w.writeAll("\n");
    try emit_handlers(
        w,
        try handler_bindings_collect(arena, annotations, registry, targets, out_dir),
    );
    return buf.items;
}

/// Each worker's timeout, in milliseconds: its directive's. One entry
/// per operation value, as the prefetch table; null for an operation
/// that is not a worker, or a value no operation has.
pub fn emit_worker_timeouts_section(
    w: anytype,
    annotations: []const Annotation,
    registry: []const OperationEntry,
) !void {
    assert(registry.len > 0);
    const value_count: usize = @as(usize, registry[registry.len - 1].value) + 1;

    try w.writeAll(
        \\/// Each worker's timeout in milliseconds: how long the server waits
        \\/// for a run of it to answer. Its `// timeout` directive's. Indexed
        \\/// by operation value. Null: not a worker.
        \\
    );
    try w.print("pub const worker_timeouts_ms = [{d}]?u32{{\n", .{value_count});
    var registry_next: usize = 0;
    for (0..value_count) |value| {
        // Sorted by value, no value twice (`registry_parse`).
        if (registry[registry_next].value != value) {
            try w.print("    null, // unused value {d}\n", .{value});
            continue;
        }
        const entry = registry[registry_next];
        registry_next += 1;
        if (!entry.worker) {
            // Not `null, // .name`, which is how the prefetch table
            // marks an operation of two round trips.
            try w.print("    null, // not a worker: .{s}\n", .{entry.name});
            continue;
        }
        const worker = for (annotations) |ann| {
            if (ann.phase == .worker and std.mem.eql(u8, ann.operation, entry.name)) break ann;
        } else unreachable; // `registry_derive_mutations` found it.
        try w.print("    {d}, // .{s}\n", .{ worker_timeout_ms(worker), entry.name });
    }
    assert(registry_next == registry.len);
    try w.writeAll("};\n");
}

/// Each worker's failure operation: its `// failed` directive's, the
/// operation the framework submits when a run of the worker fails. One
/// entry per operation value, as the worker timeouts; null for an
/// operation that is not a worker, or a value no operation has.
pub fn emit_worker_failures_section(
    w: anytype,
    annotations: []const Annotation,
    registry: []const OperationEntry,
) !void {
    assert(registry.len > 0);
    const value_count: usize = @as(usize, registry[registry.len - 1].value) + 1;

    try w.writeAll(
        \\/// Each worker's failure operation: its `// failed` directive's, the
        \\/// operation the framework submits when a run of it fails. Indexed
        \\/// by operation value. Null: not a worker.
        \\
    );
    try w.print("pub const worker_failures = [{d}]?Operation{{\n", .{value_count});
    var registry_next: usize = 0;
    for (0..value_count) |value| {
        // Sorted by value, no value twice (`registry_parse`).
        if (registry[registry_next].value != value) {
            try w.print("    null, // unused value {d}\n", .{value});
            continue;
        }
        const entry = registry[registry_next];
        registry_next += 1;
        if (!entry.worker) {
            try w.print("    null, // not a worker: .{s}\n", .{entry.name});
            continue;
        }
        const worker = for (annotations) |ann| {
            if (ann.phase == .worker and std.mem.eql(u8, ann.operation, entry.name)) break ann;
        } else unreachable; // `registry_derive_mutations` found it.
        const failure = worker.failed.?;
        // An operation of the scan (`worker_targets_check`), so of the
        // registry (`registry_assign`), and submitted.
        const failure_entry = for (registry) |candidate| {
            if (std.mem.eql(u8, candidate.name, failure)) break candidate;
        } else unreachable;
        assert(failure_entry.submitted);
        assert(!failure_entry.worker);
        try w.print("    .{s}, // .{s}\n", .{ failure, entry.name });
    }
    assert(registry_next == registry.len);
    try w.writeAll("};\n");
}

/// The operations each worker's body names (`action.<name>(`), in
/// operation value order: the ones a run of it may submit. One entry
/// per operation value, as the worker failures; empty for an operation
/// that is not a worker, a worker that names none, or a value no
/// operation has.
pub fn emit_worker_operations_section(
    w: anytype,
    registry: []const OperationEntry,
    targets: []const WorkerTarget,
) !void {
    assert(registry.len > 0);
    const value_count: usize = @as(usize, registry[registry.len - 1].value) + 1;

    try w.writeAll(
        \\/// The operations each worker's body names, `action.<name>(`, in
        \\/// operation value order: the ones a run of it may submit. Indexed
        \\/// by operation value. Empty: not a worker, or one that names none.
        \\
    );
    try w.print("pub const worker_operations = [{d}][]const Operation{{\n", .{value_count});
    var registry_next: usize = 0;
    for (0..value_count) |value| {
        // Sorted by value, no value twice (`registry_parse`).
        if (registry[registry_next].value != value) {
            try w.print("    &.{{}}, // unused value {d}\n", .{value});
            continue;
        }
        const entry = registry[registry_next];
        registry_next += 1;
        if (!entry.worker) {
            try w.print("    &.{{}}, // not a worker: .{s}\n", .{entry.name});
            continue;
        }
        const count = worker_operations_count(entry.name, targets);
        // As `zig fmt` writes it: no spaces inside the braces of none or
        // one, a space inside those of several.
        const padding = if (count > 1) " " else "";
        try w.print("    &.{{{s}", .{padding});
        // In value order: the registry's.
        var written: u32 = 0;
        for (registry) |named| {
            if (!worker_names_operation(entry.name, named.name, targets)) continue;
            assert(named.submitted);
            assert(!named.worker);
            try w.print("{s}.{s}", .{ if (written == 0) "" else ", ", named.name });
            written += 1;
        }
        assert(written == count);
        try w.print("{s}}}, // .{s}\n", .{ padding, entry.name });
    }
    assert(registry_next == registry.len);
    try w.writeAll("};\n");
}

/// How many operations `worker`'s body names: `worker_targets` holds
/// each once per worker.
fn worker_operations_count(worker: []const u8, targets: []const WorkerTarget) u32 {
    var count: u32 = 0;
    for (targets) |target| {
        if (target.failure) continue;
        if (std.mem.eql(u8, target.worker, worker)) count += 1;
    }
    return count;
}

/// Whether `worker`'s body names `action` (`action.<name>(`).
fn worker_names_operation(
    worker: []const u8,
    operation: []const u8,
    targets: []const WorkerTarget,
) bool {
    for (targets) |target| {
        if (target.failure) continue;
        if (!std.mem.eql(u8, target.worker, worker)) continue;
        if (std.mem.eql(u8, target.operation, operation)) return true;
    }
    return false;
}

/// Each cron's interval, in milliseconds: its `// every` directive's.
/// One entry per operation value, as the worker timeouts; null for an
/// operation that is not a cron, or a value no operation has. The table
/// is the one statement of which operations are crons: the server's
/// build derives its schedule from it (`src/app.zig`).
pub fn emit_cron_intervals_section(
    w: anytype,
    annotations: []const Annotation,
    registry: []const OperationEntry,
) !void {
    assert(registry.len > 0);
    const value_count: usize = @as(usize, registry[registry.len - 1].value) + 1;

    try w.writeAll(
        \\/// Each cron's interval in milliseconds: its `// every` directive's,
        \\/// from the end of one run to the start of the next. Indexed by
        \\/// operation value. Null: not a cron.
        \\
    );
    try w.print("pub const cron_intervals_ms = [{d}]?u32{{\n", .{value_count});
    var registry_next: usize = 0;
    for (0..value_count) |value| {
        // Sorted by value, no value twice (`registry_parse`).
        if (registry[registry_next].value != value) {
            try w.print("    null, // unused value {d}\n", .{value});
            continue;
        }
        const entry = registry[registry_next];
        registry_next += 1;
        const cron: Annotation = for (annotations) |ann| {
            if (ann.phase == .cron and std.mem.eql(u8, ann.operation, entry.name)) break ann;
        } else {
            try w.print("    null, // not a cron: .{s}\n", .{entry.name});
            continue;
        };
        assert(!entry.worker); // `cron_check` refused a [worker] on a cron.
        try w.print("    {d}, // .{s}\n", .{ cron.every_ms.?, entry.name });
    }
    assert(registry_next == registry.len);
    try w.writeAll("};\n");
}

/// Whether each operation is live: its `[route]` has `// live`. One
/// entry per operation value, as the crons' intervals; false for an
/// operation that is not live, or a value no operation has. The table
/// is the one statement of which operations are live: the server reads
/// it (`src/app.zig`), and `live_check` refused every live route that
/// is not a read's GET with a page.
pub fn emit_live_section(
    w: anytype,
    annotations: []const Annotation,
    registry: []const OperationEntry,
) !void {
    assert(registry.len > 0);
    const value_count: usize = @as(usize, registry[registry.len - 1].value) + 1;

    try w.writeAll(
        \\/// Whether each operation is live: its `[route]` has `// live`, and a
        \\/// page of it that a browser holds open is sent again when a table
        \\/// it read is written. Indexed by operation value.
        \\
    );
    try w.print("pub const live_operations = [{d}]bool{{\n", .{value_count});
    var registry_next: usize = 0;
    for (0..value_count) |value| {
        // Sorted by value, no value twice (`registry_parse`).
        if (registry[registry_next].value != value) {
            try w.print("    false, // unused value {d}\n", .{value});
            continue;
        }
        const entry = registry[registry_next];
        registry_next += 1;
        const live = for (annotations) |ann| {
            if (ann.phase == .translate and std.mem.eql(u8, ann.operation, entry.name)) {
                break ann.live;
            }
        } else false;
        // `live_check` refused a live worker or mutation.
        if (live) assert(!entry.worker);
        if (live) assert(!entry.mutation);
        try w.print("    {}, // .{s}\n", .{ live, entry.name });
    }
    assert(registry_next == registry.len);
    try w.writeAll("};\n");
}

/// The names each sidecar operation's prefetch returns its queries
/// under, in the order it makes them: the names its handlers give the
/// row sets of a handle_render CALL, one per row set, whoever ran the
/// queries. The manifest's `keys` (the sidecar's `prefetchKeyMap`), from
/// the same `prefetch_keys`, so the two cannot disagree. The server does
/// not run a query by it; its CALL text names a CALL's rows by it
/// (`src/call_text.zig`). One entry per operation value, as the live
/// table; empty for an operation with no queries, a native handler's,
/// or a value no operation has.
pub fn emit_prefetch_keys_section(
    w: anytype,
    annotations: []const Annotation,
    registry: []const OperationEntry,
) !void {
    assert(registry.len > 0);
    const value_count: usize = @as(usize, registry[registry.len - 1].value) + 1;

    try w.writeAll(
        \\/// The names each operation's prefetch returns its queries under, in
        \\/// the order it makes them: the names its handlers give the row sets
        \\/// of a CALL. Indexed by operation value.
        \\
    );
    try w.print("pub const prefetch_keys = [{d}][]const []const u8{{\n", .{value_count});
    var registry_next: usize = 0;
    for (0..value_count) |value| {
        // Sorted by value, no value twice (`registry_parse`).
        if (registry[registry_next].value != value) {
            try w.print("    &.{{}}, // unused value {d}\n", .{value});
            continue;
        }
        const entry = registry[registry_next];
        registry_next += 1;
        const keys: []const PrefetchKey = for (annotations) |ann| {
            if (ann.phase == .prefetch and std.mem.eql(u8, ann.operation, entry.name)) {
                break ann.prefetch_keys;
            }
        } else &.{};
        // As `zig fmt` writes it: no spaces inside the braces of none or
        // one, a space inside those of several.
        const padding = if (keys.len > 1) " " else "";
        try w.print("    &.{{{s}", .{padding});
        for (keys, 0..) |key, index| {
            assert(key.key.len > 0);
            try w.print("{s}\"{}\"", .{
                if (index == 0) "" else ", ",
                std.zig.fmtEscapes(key.key),
            });
        }
        try w.print("{s}}}, // .{s}\n", .{ padding, entry.name });
    }
    assert(registry_next == registry.len);
    try w.writeAll("};\n");
}

/// The queries the server runs itself before a sidecar handler, so that
/// the request takes one round trip. One entry per operation value;
/// null means two round trips (or a native handler, which prefetches
/// for itself).
fn emit_prefetch_section(
    w: anytype,
    annotations: []const Annotation,
    registry: []const OperationEntry,
) !void {
    assert(registry.len > 0);

    // Emit specs indexed by operation VALUE. Values may have gaps (a
    // registry never reuses one), so the table is as long as the
    // highest value and unused values are null. The registry is sorted
    // by value.
    const spec_count: usize = @as(usize, registry[registry.len - 1].value) + 1;

    try w.writeAll(
        \\/// What the server may run itself before a sidecar handler, so that
        \\/// the request takes one round trip: the SQL of the handler's
        \\/// [prefetch], and where each parameter is found in the request.
        \\/// Indexed by operation value. Null: two round trips, or a native
        \\/// handler. `PrefetchSpec` is the framework's type.
        \\
    );
    try w.print(
        "pub fn prefetch_specs(comptime PrefetchSpec: type) [{d}]?PrefetchSpec {{\n",
        .{spec_count},
    );
    try w.writeAll("    return .{\n");

    var registry_next: usize = 0;
    for (0..spec_count) |val| {
        // The registry is sorted by value and no value is listed twice
        // (`registry_parse`), so one pass finds each value's name.
        var maybe_name: ?[]const u8 = null;
        if (registry[registry_next].value == val) {
            maybe_name = registry[registry_next].name;
            registry_next += 1;
        }
        if (maybe_name == null) {
            try w.print("        null, // unused value {d}\n", .{val});
            continue;
        }
        if (std.mem.eql(u8, maybe_name.?, "root")) {
            try w.print("        null, // .root\n", .{});
            continue;
        }

        const name = maybe_name.?;
        const native = for (annotations) |ann| {
            if (ann.phase != .execute) continue;
            if (!std.mem.eql(u8, ann.operation, name)) continue;
            break std.mem.endsWith(u8, ann.file, ".zig");
        } else false;
        if (native) {
            // A native handler prefetches for itself, in process.
            try w.print("        null, // .{s} — native\n", .{name});
            continue;
        }
        const prefetch_ann: ?Annotation = for (annotations) |ann| {
            if (ann.phase == .prefetch and std.mem.eql(u8, ann.operation, name)) break ann;
        } else null;

        if (prefetch_ann) |ann| {
            if (ann.two_trips != null) {
                // Extraction failed — use 2-RT.
                try w.print("        null, // .{s} — 2-RT\n", .{name});
                continue;
            }
            if (ann.prefetch_queries.len == 0) {
                // No SQL queries — 1-RT with no prefetch (handle_render only).
                try w.print("        .{{ .queries = &.{{}} }}, // .{s} — no SQL\n", .{name});
                continue;
            }

            // Emit the spec.
            try w.print("        .{{ .queries = &.{{\n", .{});
            assert(ann.prefetch_server_queries.len == ann.prefetch_queries.len);
            for (ann.prefetch_queries, ann.prefetch_server_queries) |q, server_params| {
                try w.print("            .{{\n", .{});
                // The SQL as the SDK sends it, written as Zig writes
                // a string: a template's line breaks, a quote.
                try w.print("                .sql = \"{}\",\n", .{std.zig.fmtEscapes(q.sql)});
                try w.print("                .mode = .{s},\n", .{@tagName(q.mode)});

                // Params, as the server takes them from the request. As
                // `zig fmt` writes a list, as the routes' query params
                // are: spaces inside the braces once there are two.
                try w.writeAll("                .params = &.{");
                if (server_params.len > 1) try w.writeAll(" ");
                for (server_params, 0..) |p, pi| {
                    if (pi > 0) try w.writeAll(", ");
                    try emit_server_param(w, p);
                }
                if (server_params.len > 1) try w.writeAll(" ");
                try w.writeAll("},\n");

                try w.print("                .key = \"{s}\",\n", .{q.key});
                try w.print("            }},\n", .{});
            }
            try w.print("        }} }}, // .{s}\n", .{name});
        } else {
            // No prefetch annotation — some operations have none (e.g., logout).
            // Emit a spec with no queries (framework skips prefetch).
            try w.print("        .{{ .queries = &.{{}} }}, // .{s} — no prefetch\n", .{name});
        }
    }

    try w.writeAll("    };\n}\n");
}
