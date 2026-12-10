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
//! The adapter reads the manifest, extracts function names from the
//! source files, and generates the dispatch file in the target language.
//!
//! ## Usage
//!
//!     zig build scan
//!     zig build scan -- --manifest=generated/manifest.json

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");

/// Phases the scanner recognizes.
const Phase = enum {
    translate,
    prefetch,
    execute,
    render,
    worker,
};

/// Parsed route match directive — `// match GET /products/:id`.
/// Optional query param names — `// query q` extracts ?q= into params.
const RouteMatch = struct {
    method: Method,
    pattern: []const u8,
    line: u32,
    query_params: QueryParams = .{},

    const max_query_params = 4;
    const QueryParams = struct {
        names: [max_query_params][]const u8 = .{&.{}} ** max_query_params,
        len: u8 = 0,

        fn add(self: *QueryParams, name: []const u8) void {
            assert(self.len < max_query_params);
            self.names[self.len] = name;
            self.len += 1;
        }
    };

    /// HTTP methods recognized in match directives. Superset of
    /// framework's http.Method — the scanner accepts PATCH even though
    /// the framework parser doesn't (yet). Comptime assertion below
    /// verifies the framework's methods are a subset.
    const Method = enum { get, post, put, delete, patch };

    /// Free the duped pattern. Single free site for the single dupe site.
    fn deinit(self: RouteMatch, allocator: std.mem.Allocator) void {
        allocator.free(self.pattern);
        // query param names are duped too
        for (self.query_params.names[0..self.query_params.len]) |name| {
            allocator.free(name);
        }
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
const PrefetchQuery = struct {
    sql: []const u8,
    mode: enum { query, query_all },
    params: []const ParamSpec,
    key: []const u8, // return key name e.g. "product", "products"
};

const ParamSpec = struct {
    source: enum { id, body_field, literal_int, body_json_array },
    field: []const u8, // body field name when source = .body_field or .body_json_array
    /// Nested field for body_json_array (e.g. "product_id" from items[].product_id).
    subfield: []const u8 = "",
    int_val: i64, // value when source = .literal_int
};

/// A registered annotation with its source location.
/// A scanned source file, kept for the passes that read handler bodies.
const FileRecord = struct { path: []const u8, content: []const u8 };

const Annotation = struct {
    phase: Phase,
    operation: []const u8,
    file: []const u8,
    line: u32,
    has_body: bool,
    route_match: ?RouteMatch = null,
    extraction_failed: bool = false, // SQL extraction attempted but failed
    prefetch_queries: []const PrefetchQuery = &.{},
    /// The same queries' parameters as the server takes them from the
    /// request, one list per query. See "Following `route`".
    prefetch_server_queries: []const []const ServerParam = &.{},
    /// The names a sidecar handler's prefetch returns its queries
    /// under, in the order it makes them. One or two round trips alike.
    prefetch_keys: []const PrefetchKey = &.{},
    param_hints: [max_annotation_param_hints]?ParamHint = .{null} ** max_annotation_param_hints,
    param_hint_count: u8 = 0,
};

const max_annotation_param_hints = 4;
const ParamHint = struct {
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
fn comment_prefix(path: []const u8) ?[]const u8 {
    const adapter = find_adapter(path) orelse return null;
    return adapter.comment_prefix;
}

/// Parse an annotation from a line. Returns the phase and operation name,
/// or null if the line is not a valid annotation.
/// Format: `{prefix} [{phase}] .{operation}`
fn parse_annotation(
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
fn is_comment(line: []const u8, prefix: []const u8) bool {
    var trimmed = line;
    while (trimmed.len > 0 and (trimmed[0] == ' ' or trimmed[0] == '\t')) {
        trimmed = trimmed[1..];
    }
    return std.mem.startsWith(u8, trimmed, prefix);
}

/// Returns true if a line is empty or whitespace-only.
fn is_empty(line: []const u8) bool {
    for (line) |ch| {
        if (ch != ' ' and ch != '\t' and ch != '\r' and ch != '\n') return false;
    }
    return true;
}

/// Parse a match directive from a comment line.
/// Format: `{prefix} match {METHOD} {/path/pattern}`
/// Returns null if the line is not a match directive.
fn parse_match_directive(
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
fn parse_query_directive(line: []const u8, prefix: []const u8) ?[]const u8 {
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

/// Validate a route pattern's structure. Returns an error message or null if valid.
/// Rules:
///   - Must start with /
///   - Segments between / must be non-empty (no //)
///   - Param names after : must be non-empty identifiers
///   - No trailing slash (except root /)
fn validate_route_pattern(pattern: []const u8) ?[]const u8 {
    if (pattern.len == 0) return "empty pattern";
    if (pattern[0] != '/') return "must start with /";
    if (pattern.len == 1) return null; // root "/" is valid

    // No trailing slash.
    if (pattern[pattern.len - 1] == '/') return "trailing slash";

    // Walk segments.
    var pos: usize = 1; // skip leading /
    while (pos < pattern.len) {
        const next_slash = std.mem.indexOfScalarPos(u8, pattern, pos, '/');
        const seg_end = next_slash orelse pattern.len;
        const segment = pattern[pos..seg_end];

        if (segment.len == 0) return "empty segment (double slash)";

        // If segment starts with :, validate param name.
        if (segment[0] == ':') {
            if (segment.len == 1) return "empty param name after :";
            for (segment[1..]) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and ch != '_') {
                    return "invalid character in param name";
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

fn user_phase_name(phase: Phase) []const u8 {
    return switch (phase) {
        .translate => "route",
        .prefetch => "prefetch",
        .execute => "handle",
        .render => "render",
        .worker => "worker",
    };
}

// =====================================================================
// Status extraction — language-adapter pattern matching
// =====================================================================

/// Maximum statuses one handler may return.
const max_statuses = 16;

/// Fixed-size set of status names, deduplicated.
const StatusSet = struct {
    names: [max_statuses][]const u8 = .{&.{}} ** max_statuses,
    len: u8 = 0,

    fn add(self: *StatusSet, name: []const u8) void {
        assert(name.len > 0);
        for (self.names[0..self.len]) |existing| {
            if (std.mem.eql(u8, existing, name)) return; // deduplicate
        }
        assert(self.len < max_statuses);
        self.names[self.len] = name;
        self.len += 1;
    }

    fn slice(self: *const StatusSet) []const []const u8 {
        return self.names[0..self.len];
    }
};

/// Per-operation status extraction result.
const OperationStatuses = struct {
    operation: []const u8,
    statuses: StatusSet,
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

const LanguageAdapter = struct {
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
    sql_quote: u8 = '"', // quote character for SQL string literals
    /// Runtime where handlers in this language execute. Recorded in the
    /// manifest per operation; used by the server's
    /// per-operation fork to route each request to the right runtime.
    runtime: Runtime,
};

/// Zig adapter.
/// handle: `{ .status = .not_found }` (HandleResult literal) → extracts status name
///   The `{ .status = .` prefix distinguishes struct literal init from field
///   assignment (`order_result.status = .pending` has no leading `{`).
///   Legacy patterns (`read_only(.`, `single(.`) kept for scanner test content.
/// render: `.not_found =>` (switch arm) → extracts status name
const zig_adapter = LanguageAdapter{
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
};

/// TypeScript adapter.
/// handle: `return "not_found"` or `status: "not_found"` → "not_found"
///   A handle returns its status as a bare string or as an object with
///   a `status` field; the runtime accepts both.
/// render: `case "not_found":` or `=== "not_found"` → status names
///
/// `!==` is deliberately excluded. `if (status !== "ok")` is a catch-all
/// that handles every non-ok status in one branch — the scanner can't
/// tell which statuses that branch covers. The developer must write
/// `if (status === "not_found")` for each status so the scanner can
/// verify each one exists.
const ts_adapter = LanguageAdapter{
    .extensions = &.{ ".ts", ".js" },
    .comment_prefix = "//",
    .handle_patterns = &.{
        .{ .prefix = "status: \"", .terminators = "\"" },
        .{ .prefix = "return \"", .terminators = "\"" },
    },
    .render_patterns = &.{
        .{ .prefix = "case \"", .terminators = "\"" },
        .{ .prefix = "=== \"", .terminators = "\"" },
    },
    .runtime = .sidecar,
};

const adapters = [_]LanguageAdapter{ zig_adapter, ts_adapter };

comptime {
    for (adapters) |a| {
        assert(a.extensions.len > 0);
        assert(a.comment_prefix.len > 0);
        assert(a.handle_patterns.len > 0);
        assert(a.render_patterns.len > 0);
        // Runtime is enum-typed (`Runtime`); the type system enforces
        // that it's a valid variant. No length check needed.
        for (a.handle_patterns) |p| assert(p.prefix.len > 0);
        for (a.render_patterns) |p| assert(p.prefix.len > 0);
    }
}

/// Select adapter based on file extension.
fn find_adapter(path: []const u8) ?LanguageAdapter {
    for (adapters) |a| {
        for (a.extensions) |ext| {
            if (std.mem.endsWith(u8, path, ext)) return a;
        }
    }
    return null;
}

// Aliases for tests.
const zig_status_patterns = zig_adapter.handle_patterns;
const ts_status_patterns = ts_adapter.handle_patterns;

/// Extract status literals from a function body.
///
/// Locates the function body by finding the first `{` at or after
/// `start_line` (1-based), then scans with brace-depth tracking
/// until the body closes. Within the body, applies each pattern
/// to extract status names.
///
/// Used for both handle and render extraction — patterns differ.
///
/// Known limitation: brace counting does not skip string literals or
/// comments. A `{` or `}` inside a string would throw off the depth.
/// In practice, handle/render bodies don't contain brace characters
/// in string literals. If they did, the scanner would extract too few
/// or too many statuses — self-correcting via the exhaustiveness check.
fn extract_statuses_from_body(
    content: []const u8,
    start_line: u32,
    patterns: []const StatusPattern,
) StatusSet {
    assert(start_line > 0); // 1-based
    var result = StatusSet{};

    // Advance to start_line (1-based).
    var pos: usize = 0;
    var line_num: u32 = 1;
    while (line_num < start_line and pos < content.len) {
        if (content[pos] == '\n') line_num += 1;
        pos += 1;
    }

    // Find the opening brace of the function body.
    const brace_start = std.mem.indexOfScalar(u8, content[pos..], '{') orelse return result;
    pos = pos + brace_start + 1;
    var depth: u32 = 1;

    // Scan through the function body.
    while (pos < content.len and depth > 0) {
        switch (content[pos]) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                pos += 1;
                continue;
            },
            else => {},
        }
        if (depth > 0) {
            for (patterns) |pat| {
                if (pos + pat.prefix.len <= content.len and
                    std.mem.eql(u8, content[pos..][0..pat.prefix.len], pat.prefix))
                {
                    const name_start = pos + pat.prefix.len;
                    var name_end = name_start;
                    while (name_end < content.len) {
                        if (is_terminator(content[name_end], pat.terminators)) break;
                        const c = content[name_end];
                        if (!std.ascii.isAlphanumeric(c) and c != '_') break;
                        name_end += 1;
                    }
                    if (name_end > name_start) {
                        // If pattern has a suffix, verify it follows the identifier.
                        if (pat.suffix) |suffix| {
                            var check = name_end;
                            while (check < content.len) : (check += 1) {
                                const c = content[check];
                                if (c != ' ' and c != '\t') break;
                            }
                            if (check + suffix.len <= content.len and
                                std.mem.eql(u8, content[check..][0..suffix.len], suffix))
                            {
                                result.add(content[name_start..name_end]);
                            }
                        } else {
                            result.add(content[name_start..name_end]);
                        }
                    }
                }
            }
        }
        pos += 1;
    }

    return result;
}

/// Extract statuses from a handle() body. Always includes "ok" because
/// HandlerContextType defaults status to .ok — the variant must exist.
/// Bodyless handles (read-only) return only ok, set by the caller.
fn extract_statuses_from_handle(
    content: []const u8,
    start_line: u32,
    patterns: []const StatusPattern,
) StatusSet {
    var result = extract_statuses_from_body(content, start_line, patterns);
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

/// Scan a single file's content for annotations. Returns the number of errors found.
/// Extracted from main() for testability.
///
/// All string fields on Annotation (operation, file, route_match.pattern)
/// are duped via the allocator. In main() this is an arena — no individual
/// frees needed. In tests, std.testing.allocator catches leaks.
fn scan_file_content(
    allocator: std.mem.Allocator,
    content: []const u8,
    prefix: []const u8,
    path: []const u8,
    annotations: *std.ArrayList(Annotation),
) !u32 {
    var errors: u32 = 0;
    const stderr = std.io.getStdErr().writer();

    var line_num: u32 = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var prev_annotation: ?struct { phase: Phase, operation: []const u8, line: u32 } = null;
    var pending_match: ?RouteMatch = null;
    var pending_params: [max_annotation_param_hints]?ParamHint =
        .{null} ** max_annotation_param_hints;
    var pending_param_count: u8 = 0;

    while (lines.next()) |line| {
        line_num += 1;

        if (prev_annotation) |ann| {
            if (!is_empty(line)) {
                const next_ann = parse_annotation(line, prefix);

                if (next_ann != null or is_comment(line, prefix)) {
                    // Check for `// match` directive between [route] and function body.
                    if (ann.phase == .translate and next_ann == null) {
                        if (parse_match_directive(line, prefix)) |m| {
                            if (pending_match != null) {
                                try stderr.print(
                                    "error: {s}:{d}: duplicate match directive for [route] .{s}\n",
                                    .{ path, line_num, ann.operation },
                                );
                                errors += 1;
                            } else if (validate_route_pattern(m.pattern)) |err| {
                                try stderr.print(
                                    "error: {s}:{d}: invalid route pattern '{s}': {s}\n",
                                    .{ path, line_num, m.pattern, err },
                                );
                                errors += 1;
                            } else {
                                pending_match = .{
                                    .method = m.method,
                                    .pattern = try allocator.dupe(u8, m.pattern),
                                    .line = line_num,
                                };
                            }
                            continue; // Stay in prev_annotation state, wait for function body.
                        }

                        // `// query <name>` — extract query param into RouteParams.
                        // Only valid after `// match`. Multiple allowed.
                        if (pending_match != null) {
                            if (parse_query_directive(line, prefix)) |name| {
                                const qp_full = pending_match.?.query_params.len >=
                                    RouteMatch.max_query_params;
                                if (qp_full) {
                                    try stderr.print(
                                        "error: {s}:{d}: too many query params (max {d})\n",
                                        .{ path, line_num, RouteMatch.max_query_params },
                                    );
                                    errors += 1;
                                } else {
                                    pending_match.?.query_params.add(try allocator.dupe(u8, name));
                                }
                                continue;
                            }
                        }
                    }

                    if (ann.phase == .prefetch and next_ann == null) {
                        // `// @param json_array field.subfield` — declares a
                        // body_json_array param for the next query.
                        if (parse_param_directive(line, prefix)) |pd| {
                            if (pending_param_count < pending_params.len) {
                                pending_params[pending_param_count] = .{
                                    .source = .json_array,
                                    .field = pd.field,
                                    .subfield = pd.subfield,
                                };
                                pending_param_count += 1;
                            }
                            continue;
                        }
                    }

                    // `// match` on non-route phases is an error.
                    if (ann.phase != .translate and ann.phase != .worker and next_ann == null) {
                        if (parse_match_directive(line, prefix) != null) {
                            try stderr.print(
                                "error: {s}:{d}: " ++
                                    "match directive only valid after [route], not [{s}]\n",
                                .{ path, line_num, user_phase_name(ann.phase) },
                            );
                            errors += 1;
                            prev_annotation = null;
                            pending_match = null;
                            continue;
                        }
                    }

                    // [handle] without function body = read-only, register it.
                    // Other phases without a body are warnings/errors.
                    if (ann.phase == .execute) {
                        try annotations.append(.{
                            .phase = ann.phase,
                            .operation = try allocator.dupe(u8, ann.operation),
                            .file = try allocator.dupe(u8, path),
                            .line = ann.line,
                            .has_body = false,
                        });
                    } else if (next_ann == null) {
                        try stderr.print(
                            "warning: {s}:{d}: annotation followed by comment, skipping\n",
                            .{ path, ann.line },
                        );
                    } else {
                        try stderr.print("error: {s}:{d}: [{s}] .{s} requires a function body\n", .{
                            path, ann.line, user_phase_name(ann.phase), ann.operation,
                        });
                        errors += 1;
                    }
                    prev_annotation = null;
                    if (pending_match) |rm| rm.deinit(allocator);
                    pending_match = null;

                    if (next_ann) |na| {
                        prev_annotation = .{
                            .phase = na.phase,
                            .operation = na.operation,
                            .line = line_num,
                        };
                    }
                } else {
                    // Non-empty, non-comment, non-annotation = code. Register.
                    // All annotated operations are valid — the scanner discovers
                    // the operation set, not validates against a pre-existing enum.
                    {
                        try annotations.append(.{
                            .phase = ann.phase,
                            .operation = try allocator.dupe(u8, ann.operation),
                            .file = try allocator.dupe(u8, path),
                            .line = ann.line,
                            .has_body = true,
                            .route_match = pending_match,
                            .param_hints = pending_params,
                            .param_hint_count = pending_param_count,
                        });
                    }
                    prev_annotation = null;
                    pending_match = null;
                    pending_param_count = 0;
                    pending_params = .{null} ** 4;
                    continue;
                }
            } else {
                continue;
            }
        } else {
            if (parse_annotation(line, prefix)) |ann| {
                prev_annotation = .{
                    .phase = ann.phase,
                    .operation = ann.operation,
                    .line = line_num,
                };
            } else if (parse_match_directive(line, prefix) != null) {
                // match directive outside any annotation.
                try stderr.print(
                    "error: {s}:{d}: match directive without preceding [route] annotation\n",
                    .{ path, line_num },
                );
                errors += 1;
            }
        }
    }

    // Handle annotation at EOF.
    if (prev_annotation) |ann| {
        if (ann.phase == .execute) {
            try annotations.append(.{
                .phase = ann.phase,
                .operation = try allocator.dupe(u8, ann.operation),
                .file = try allocator.dupe(u8, path),
                .line = ann.line,
                .has_body = false,
            });
        } else {
            try stderr.print(
                "warning: {s}:{d}: annotation at end of file, no code follows\n",
                .{ path, ann.line },
            );
        }
        // Free pending match if it was duped but never stored on an annotation.
        if (pending_match) |rm| rm.deinit(allocator);
        pending_match = null;
    }

    return errors;
}

/// Options for the scanner — used both by main() and by in-process callers (cli.zig).
pub const ScanOptions = struct {
    scan_dir: []const u8,
    manifest_path: ?[]const u8 = null,
    /// The project file (see `emit_project_zig`). Needs the registry.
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
};

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const allocator = arena.allocator();

    var args = std.process.args();
    _ = args.skip(); // binary name

    const scan_dir = args.next() orelse {
        std.debug.print("Usage: annotation-scanner <directory> [--manifest=<output.json>]\n", .{});
        std.process.exit(1);
    };

    var opts = ScanOptions{ .scan_dir = scan_dir };
    while (args.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--manifest=")) {
            opts.manifest_path = arg[11..];
        } else if (std.mem.startsWith(u8, arg, "--project-zig=")) {
            opts.project_zig_path = arg["--project-zig=".len..];
        } else if (std.mem.startsWith(u8, arg, "--registry=")) {
            opts.registry_path = arg[11..];
        } else if (std.mem.eql(u8, arg, "--registry-check")) {
            opts.registry_check = true;
        }
    }

    try scan(allocator, opts);
}

/// Run the annotation scanner with the given options.
/// Callable in-process from cli.zig (no process args dependency).
pub fn scan(allocator: std.mem.Allocator, opts: ScanOptions) !void {
    const scan_dir = opts.scan_dir;
    const manifest_path = opts.manifest_path;
    const project_zig_path = opts.project_zig_path;
    const registry_path = opts.registry_path;

    var annotations = std.ArrayList(Annotation).init(allocator);
    defer annotations.deinit();

    // File records — kept alive in the arena for status extraction pass.
    var files = std.ArrayList(FileRecord).init(allocator);
    defer files.deinit();

    var errors: u32 = 0;
    const stderr = std.io.getStdErr().writer();

    // Scan all files recursively.
    {
        var dir = std.fs.cwd().openDir(scan_dir, .{ .iterate = true }) catch |err| {
            try stderr.print("error: cannot open directory '{s}': {}\n", .{ scan_dir, err });
            std.process.exit(1);
        };
        defer dir.close();

        // Strip trailing slash from scan_dir to avoid double-slash in paths.
        const dir_name = if (scan_dir.len > 0 and scan_dir[scan_dir.len - 1] == '/')
            scan_dir[0 .. scan_dir.len - 1]
        else
            scan_dir;

        var walker = try dir.walk(allocator);
        defer walker.deinit();

        while (try walker.next()) |entry| {
            if (entry.kind != .file) continue;

            const prefix = comment_prefix(entry.basename) orelse continue;

            const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_name, entry.path });

            const content = dir.readFileAlloc(allocator, entry.path, 1024 * 1024) catch |err| {
                try stderr.print("error: cannot read '{s}': {}\n", .{ path, err });
                errors += 1;
                continue;
            };

            try files.append(.{ .path = path, .content = content });

            const scan_errors = try scan_file_content(
                allocator,
                content,
                prefix,
                path,
                &annotations,
            );
            errors += scan_errors;
        }
    }

    // Check for duplicates.
    for (annotations.items, 0..) |a, i| {
        for (annotations.items[i + 1 ..]) |b| {
            if (a.phase == b.phase and std.mem.eql(u8, a.operation, b.operation)) {
                try stderr.print("error: duplicate handler for [{s}] .{s}\n" ++
                    "  --> {s}:{d}\n  --> {s}:{d}\n", .{
                    user_phase_name(a.phase), a.operation, a.file, a.line, b.file, b.line,
                });
                errors += 1;
            }
        }
    }

    // Cross-handler runtime consistency: all phases of one operation must
    // share a runtime. Today this holds by construction (route/prefetch/
    // handle/render must live in one source file, so they share an
    // adapter), but the assumption is implicit and could silently break
    // if the scanner ever permits cross-file phase splitting. Validate
    // explicitly so Phase 2's dispatcher table can rely on the invariant.
    for (annotations.items, 0..) |a, i| {
        const a_adapter = find_adapter(a.file) orelse unreachable;
        for (annotations.items[i + 1 ..]) |b| {
            if (!std.mem.eql(u8, a.operation, b.operation)) continue;
            const b_adapter = find_adapter(b.file) orelse unreachable;
            if (a_adapter.runtime != b_adapter.runtime) {
                try stderr.print(
                    "error: .{s} phases span runtimes ({s} + {s})\n" ++
                        "  --> {s}:{d} ({s})\n  --> {s}:{d} ({s})\n",
                    .{
                        a.operation,                 @tagName(a_adapter.runtime),
                        @tagName(b_adapter.runtime), a.file,
                        a.line,                      @tagName(a_adapter.runtime),
                        b.file,                      b.line,
                        @tagName(b_adapter.runtime),
                    },
                );
                errors += 1;
            }
        }
    }

    // Check for shared route patterns — two operations claiming the same URL.
    // This is valid when handlers disambiguate by query params or body content
    // (e.g., GET /products: list_products vs search_products based on ?q=).
    // Runtime assertion in translate() catches true duplicates (two handlers
    // both claiming the same request). Warn here so developers are aware.
    for (annotations.items, 0..) |a, i| {
        const a_match = a.route_match orelse continue;
        for (annotations.items[i + 1 ..]) |b| {
            const b_match = b.route_match orelse continue;
            const same_method = a_match.method == b_match.method;
            const same_pattern = std.mem.eql(u8, a_match.pattern, b_match.pattern);
            if (same_method and same_pattern) {
                try stderr.print("warning: shared route pattern {s} {s} — " ++
                    "handlers must disambiguate\n" ++
                    "  --> {s}:{d} (.{s})\n  --> {s}:{d} (.{s})\n", .{
                    @tagName(a_match.method), a_match.pattern,
                    a.file,                   a_match.line,
                    a.operation,              b.file,
                    b_match.line,             b.operation,
                });
            }
        }
    }

    // Check exhaustiveness — two handler patterns:
    // HTTP operations: [route] + [prefetch] + [handle] + [render]
    // Worker operations: [worker] + [handle] + [render] (no route, no prefetch)
    //
    // An operation is a worker if it has a [worker] annotation.
    // The exhaustiveness check is per-operation, not per-enum-variant,
    // because the scanner discovers operations from annotations.

    // Collect all unique operation names from annotations.
    var all_ops = std.StringHashMap(bool).init(allocator); // value = is_worker
    defer all_ops.deinit();

    for (annotations.items) |ann| {
        if (ann.phase == .worker) {
            try all_ops.put(ann.operation, true);
        } else {
            const existing = all_ops.get(ann.operation);
            if (existing == null) try all_ops.put(ann.operation, false);
        }
    }

    // A worker completion is not reached by a request: a route or a
    // prefetch on it would never run.
    for (annotations.items) |ann| {
        if (!worker_phase_misplaced(annotations.items, ann)) continue;
        try stderr.print(
            "error: {s}:{d}: .{s} is a worker, it cannot have a [{s}] phase\n",
            .{ ann.file, ann.line, ann.operation, user_phase_name(ann.phase) },
        );
        errors += 1;
    }

    var op_iter = all_ops.iterator();
    while (op_iter.next()) |entry| {
        const op = entry.key_ptr.*;
        const is_worker = entry.value_ptr.*;

        if (is_worker) {
            // Worker: needs [worker] + [handle] + [render].
            const required = [_]Phase{ .worker, .execute, .render };
            for (required) |phase| {
                var found = false;
                for (annotations.items) |ann| {
                    if (ann.phase == phase and std.mem.eql(u8, ann.operation, op)) {
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    try stderr.print(
                        "error: worker .{s} missing [{s}] phase\n",
                        .{ op, user_phase_name(phase) },
                    );
                    errors += 1;
                }
            }
        } else {
            // HTTP: needs [route] + [prefetch] + [handle] + [render].
            const required = [_]Phase{ .translate, .prefetch, .execute, .render };
            for (required) |phase| {
                var found = false;
                for (annotations.items) |ann| {
                    if (ann.phase == phase and std.mem.eql(u8, ann.operation, op)) {
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    try stderr.print(
                        "error: missing handler for [{s}] .{s}\n",
                        .{ user_phase_name(phase), op },
                    );
                    errors += 1;
                }
            }
        }
    }

    // --- Status exhaustiveness check ---
    //
    // For each operation, extract status literals from [handle] body and
    // handled statuses from [render] body. Error if render doesn't cover
    // every status that handle can return. Same check for all languages.
    //
    // op_statuses collects handle statuses for the manifest only —
    // the exhaustiveness check uses local variables directly.
    var op_statuses = std.ArrayList(OperationStatuses).init(allocator);
    defer op_statuses.deinit();

    for (annotations.items) |ann| {
        if (ann.phase != .execute) continue;

        // find_adapter null is unreachable: annotations are only collected
        // through scan_file_content which proceeds only if comment_prefix(path)
        // returns non-null. The comptime check at adapters[] declaration
        // ensures comment_prefix-recognized extensions ⊆ adapter-recognized
        // extensions, so any file in `annotations` has a matching adapter.
        const adapter = find_adapter(ann.file) orelse unreachable;

        if (!ann.has_body) {
            // Bodyless handle — read-only, only status is ok.
            var ss = StatusSet{};
            ss.add("ok");
            try op_statuses.append(.{ .operation = ann.operation, .statuses = ss });
            continue;
        }

        // File content must exist — stored in the same scan pass that registered this annotation.
        const content = for (files.items) |f| {
            if (std.mem.eql(u8, f.path, ann.file)) break f.content;
        } else unreachable;

        const handle_statuses = extract_statuses_from_handle(
            content,
            ann.line,
            adapter.handle_patterns,
        );
        try op_statuses.append(.{ .operation = ann.operation, .statuses = handle_statuses });

        // Single-status handlers (just ok) don't need a switch in render —
        // there's only one outcome, so the render body handles it implicitly.
        if (handle_statuses.len <= 1) continue;

        // Find the matching [render] annotation for this operation.
        const render_ann = for (annotations.items) |r| {
            if (r.phase == .render and std.mem.eql(u8, r.operation, ann.operation)) break r;
        } else continue; // No render annotation — already caught by exhaustiveness check above.

        if (!render_ann.has_body) continue; // Bodyless render — nothing to check.

        // Render file content must exist — same scan pass stored all file contents.
        const render_content = for (files.items) |f| {
            if (std.mem.eql(u8, f.path, render_ann.file)) break f.content;
        } else unreachable;

        // find_adapter null is unreachable — see explanation at line 1198.
        const render_adapter = find_adapter(render_ann.file) orelse unreachable;
        const render_statuses = extract_statuses_from_body(
            render_content,
            render_ann.line,
            render_adapter.render_patterns,
        );

        // Check: every handle status must be handled in render.
        for (handle_statuses.slice()) |status| {
            if (!has_name(&render_statuses, status)) {
                try stderr.print("error: {s}:{d}: render for .{s} missing status: {s}\n", .{
                    render_ann.file, render_ann.line, ann.operation, status,
                });
                errors += 1;
            }
        }
    }

    // --- Worker handler validation ---
    //
    // Worker operations have three phases: [worker] + [handle] + [render].
    // The [handle] must read ctx.worker_failed: a completion handler
    // that never looks at the flag treats a failed worker as a success.
    for (annotations.items) |ann| {
        if (ann.phase != .worker) continue;

        // Find the [handle] annotation for this worker operation.
        const handle_ann = for (annotations.items) |h| {
            if (h.phase == .execute and std.mem.eql(u8, h.operation, ann.operation)) break h;
        } else continue;

        if (!handle_ann.has_body) continue;

        const handle_content = for (files.items) |f| {
            if (std.mem.eql(u8, f.path, handle_ann.file)) break f.content;
        } else continue;

        const line_comment = comment_prefix(handle_ann.file) orelse continue;
        const body = SqlStringIterator.init(handle_content, handle_ann.line, '`').body;
        if (!body_uses_identifier(body, "worker_failed", line_comment)) {
            try stderr.print("error: {s}:{d}: [handle] .{s} must check ctx.worker_failed\n", .{
                handle_ann.file, handle_ann.line, ann.operation,
            });
            errors += 1;
        }
    }

    // --- Dispatch validation ---
    //
    // A [handle] that calls `worker.<name>(` names a worker: there has
    // to be a `[worker] .<name>`. The call is the declaration; there is
    // no second list to keep in step with it. Only a [handle] can
    // dispatch: what it dispatches is committed with its writes, and no
    // other phase has writes. Where else the name `worker` appears in
    // a file is `worker_uses_check`'s.
    for (files.items) |file| {
        errors += try worker_uses_check(file, annotations.items, stderr);
    }
    for (annotations.items) |ann| {
        if (!ann.has_body) continue;
        if (ann.phase != .execute) continue;

        const content = for (files.items) |f| {
            if (std.mem.eql(u8, f.path, ann.file)) break f.content;
        } else continue;

        const line_comment = comment_prefix(ann.file) orelse continue;
        const body = SqlStringIterator.init(content, ann.line, '`').body;
        var calls = WorkerCallIterator{
            .tokens = .{ .body = body, .line_comment = line_comment },
        };
        while (calls.next()) |name| {
            if (worker_declared(annotations.items, name)) continue;
            try stderr.print(
                "error: {s}:{d}: [handle] .{s} calls worker.{s}, and no [worker] .{s} exists\n",
                .{ ann.file, ann.line, ann.operation, name, name },
            );
            errors += 1;
        }
    }

    // --- SQL validation ---
    //
    // Extract SQL string literals from prefetch/handle/render bodies.
    // Prefetch and render must be SELECT. Handle must be INSERT/UPDATE/DELETE.
    // Build-time enforcement of read/write separation — same guarantee as
    // Zig-native ReadView/WriteView but via source text scanning.
    for (annotations.items) |ann| {
        if (!ann.has_body) continue;

        const content = for (files.items) |f| {
            if (std.mem.eql(u8, f.path, ann.file)) break f.content;
        } else continue;

        // find_adapter null is unreachable — see explanation at line 1198.
        const adapter = find_adapter(ann.file) orelse unreachable;
        const quote = adapter.sql_quote;

        // Get function body for non-literal SQL detection.
        const body = SqlStringIterator.init(content, ann.line, quote).body;

        switch (ann.phase) {
            .prefetch => {
                // A sidecar handler's prefetch declares; it does not
                // read or wait.
                var declared_keys: []const PrefetchKey = &.{};
                var declared_ok = adapter.runtime == .sidecar;
                if (adapter.runtime == .sidecar) {
                    const header = function_header(content, ann.line);
                    if (prefetch_declared(header, body, adapter.comment_prefix)) |declared| {
                        declared_keys = try allocator.dupe(
                            PrefetchKey,
                            declared.keys[0..declared.count],
                        );
                    } else |err| {
                        try stderr.print("error: {s}:{d}: [prefetch] .{s} {s}\n", .{
                            ann.file,      ann.line,
                            ann.operation, prefetch_contract_message(err),
                        });
                        errors += 1;
                        declared_ok = false;
                    }
                }

                var sql_iter = SqlStringIterator.init(content, ann.line, quote);
                var found_sql = false;
                while (sql_iter.next()) |sql| {
                    found_sql = true;
                    if (!sql_starts_with_select(sql)) {
                        try stderr.print("error: {s}:{d}: [prefetch] .{s} " ++
                            "SQL must be SELECT: \"{s}...\"\n", .{
                            ann.file, ann.line, ann.operation, sql_preview(sql),
                        });
                        errors += 1;
                    }
                }
                if (!found_sql and body_references_sql(body, .prefetch)) {
                    try stderr.print("warning: {s}:{d}: [prefetch] .{s} has SQL reference " ++
                        "but no string literal — cannot validate\n", .{
                        ann.file, ann.line, ann.operation,
                    });
                }

                // One round trip if the server can run this prefetch's
                // queries itself, two if the sidecar has to declare them.
                // No error, no annotation needed — automatic detection.
                var plan = prefetch_plan(
                    allocator,
                    body,
                    arrow_returns_literal(function_header(content, ann.line)),
                    quote,
                    found_sql,
                    ann.param_hints,
                    ann.param_hint_count,
                );
                if (plan == .two_trips) {
                    try stderr.print("note: {s}:{d}: [prefetch] .{s} uses 2-RT dispatch " ++
                        "(SQL not statically extractable)\n", .{
                        ann.file, ann.line, ann.operation,
                    });
                }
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
                        plan = .two_trips;
                        try stderr.print("note: {s}:{d}: [prefetch] .{s} uses 2-RT dispatch " ++
                            "(a query parameter comes from the route function in a way " ++
                            "the build does not follow)\n", .{
                            ann.file, ann.line, ann.operation,
                        });
                    }
                }
                // The queries the server runs are named as the
                // sidecar will name their rows, or the server does not
                // run them.
                if (plan == .one_trip and declared_ok) {
                    if (!prefetch_keys_agree(plan.one_trip, declared_keys)) plan = .two_trips;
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
                            .two_trips => a.extraction_failed = true,
                        }
                        break;
                    }
                }
            },
            .execute => {
                var sql_iter = SqlStringIterator.init(content, ann.line, quote);
                var found_sql = false;
                while (sql_iter.next()) |sql| {
                    found_sql = true;
                    if (!sql_starts_with_write(sql)) {
                        try stderr.print("error: {s}:{d}: [handle] .{s} " ++
                            "SQL must be INSERT/UPDATE/DELETE: \"{s}...\"\n", .{
                            ann.file, ann.line, ann.operation, sql_preview(sql),
                        });
                        errors += 1;
                    }
                }
                if (!found_sql and body_references_sql(body, .execute)) {
                    try stderr.print("warning: {s}:{d}: [handle] .{s} has execute() call " ++
                        "but no SQL string literal — cannot validate\n", .{
                        ann.file, ann.line, ann.operation,
                    });
                }
            },
            .render => {
                var sql_iter = SqlStringIterator.init(content, ann.line, quote);
                var found_sql = false;
                while (sql_iter.next()) |sql| {
                    found_sql = true;
                    if (!sql_starts_with_select(sql)) {
                        try stderr.print("error: {s}:{d}: [render] .{s} " ++
                            "SQL must be SELECT: \"{s}...\"\n", .{
                            ann.file, ann.line, ann.operation, sql_preview(sql),
                        });
                        errors += 1;
                    }
                }
                if (!found_sql and body_references_sql(body, .render)) {
                    try stderr.print("warning: {s}:{d}: [render] .{s} has SQL reference " ++
                        "but no string literal — cannot validate\n", .{
                        ann.file, ann.line, ann.operation,
                    });
                }
            },
            .translate, .worker => {}, // Route/worker have no SQL.
        }
    }

    // Summary.
    const stdout = std.io.getStdOut().writer();
    if (errors > 0) {
        try stderr.print("\n{d} error(s) found.\n", .{errors});
        std.process.exit(1);
    }

    try stdout.print("OK: {d} annotations in {s}/\n", .{ annotations.items.len, scan_dir });

    // The project's operations: the saved registry plus anything new in
    // this scan. Without a registry path the numbering is not saved, so
    // nothing that depends on it is emitted.
    var registry = std.ArrayList(OperationEntry).init(allocator);
    defer registry.deinit();

    if (registry_path) |path| {
        registry = registry_load(allocator, path, stderr) catch |err| switch (err) {
            error.RegistryInvalid => std.process.exit(1),
            else => return err,
        };
        const added = registry_assign(
            allocator,
            &registry,
            annotations.items,
            stdout,
            stderr,
        ) catch |err| switch (err) {
            error.RegistryInvalid, error.RegistryFull => std.process.exit(1),
            else => return err,
        };
        if (opts.registry_check and added > 0) {
            try stderr.print("error: {s} would change ({d} new). Run the build without " ++
                "--check and commit the registry.\n", .{ path, added });
            std.process.exit(1);
        }
        registry_derive_mutations(registry.items, annotations.items, files.items);
        // Rewritten only when it grew: an unchanged registry is left
        // byte for byte as it was committed.
        if (added > 0) try registry_write(allocator, path, registry.items);
    }
    if (project_zig_path) |out_path| {
        if (registry_path == null) {
            try stderr.print("error: --project-zig needs --registry\n", .{});
            std.process.exit(1);
        }
        var statuses = statuses_collect(allocator, op_statuses.items, stderr) catch |err| {
            switch (err) {
                error.StatusInvalid => std.process.exit(1),
                else => return err,
            }
        };
        defer statuses.deinit();

        try emit_project_zig(
            allocator,
            out_path,
            annotations.items,
            registry.items,
            statuses.items,
            opts.body_max,
        );
        try stdout.print("Project: {s}\n", .{out_path});
    }

    // Write manifest if requested.
    if (manifest_path) |out_path| {
        try emit_manifest(
            allocator,
            out_path,
            annotations.items,
            op_statuses.items,
            opts.body_max,
        );
        try stdout.print("Manifest: {s}\n", .{out_path});
    }
}

// =====================================================================
// SQL string validation — extract SQL literals, check first keyword
// =====================================================================

/// Iterator over SQL string literals in a function body.
/// Scans for quoted strings that look like SQL — first keyword is
/// a SQL verb (SELECT, INSERT, etc.). Skips status names, HTML, etc.
/// Scoped to the function body (opening `{` to matching `}`).
const SqlStringIterator = struct {
    body: []const u8,
    pos: usize,
    quote: u8,

    fn init(content: []const u8, start_line: u32, quote: u8) SqlStringIterator {
        // Advance to start_line.
        var pos: usize = 0;
        var line: u32 = 1;
        while (pos < content.len and line < start_line) : (pos += 1) {
            if (content[pos] == '\n') line += 1;
        }
        const empty: SqlStringIterator = .{ .body = "", .pos = 0, .quote = quote };
        const brace_start = function_body_open(content, pos) orelse return empty;
        const body_start = brace_start + 1;
        // An unclosed body runs to the end of the file.
        const bpos = skip_balanced(content, brace_start, '{', '}') orelse content.len;
        return .{ .body = content[body_start..bpos], .pos = 0, .quote = quote };
    }

    fn next(self: *SqlStringIterator) ?[]const u8 {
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
fn body_uses_identifier(body: []const u8, identifier: []const u8, line_comment: []const u8) bool {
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
const CodeTokenIterator = struct {
    body: []const u8,
    line_comment: []const u8,
    pos: usize = 0,
    /// A template literal is skipped like any string, unless this is
    /// set: then it is returned whole, quotes included, for the one
    /// check that has to look inside (`worker_uses_check`).
    templates: bool = false,

    const Token = struct { start: usize, end: usize };

    fn next(self: *CodeTokenIterator) ?Token {
        assert(self.line_comment.len > 0);
        const body = self.body;
        while (self.pos < body.len) {
            const pos_before = self.pos;
            defer assert(self.pos > pos_before);

            const rest = body[self.pos..];
            if (std.mem.startsWith(u8, rest, self.line_comment) or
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
            } else if (is_identifier_char(body[self.pos])) {
                while (self.pos < body.len and is_identifier_char(body[self.pos])) self.pos += 1;
                return .{ .start = pos_before, .end = self.pos };
            } else {
                self.pos += 1;
            }
        }
        return null;
    }
};

fn worker_declared(annotations: []const Annotation, name: []const u8) bool {
    assert(name.len > 0);
    for (annotations) |ann| {
        if (ann.phase == .worker and std.mem.eql(u8, ann.operation, name)) return true;
    }
    return false;
}

/// The workers a `[handle]` body dispatches: each `worker.<name>(`
/// that is code, in order.
///
/// What this finds is the call as it is written in every handler: the
/// SDK's `worker`, a dot, a name, a parenthesis. That is the only form
/// a dispatch can take: `worker_uses_check` refuses every other use of
/// the name in a sidecar's files, so what this iterator does not see
/// does not build.
const WorkerCallIterator = struct {
    tokens: CodeTokenIterator,

    fn next(self: *WorkerCallIterator) ?[]const u8 {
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
fn worker_uses_check(file: FileRecord, annotations: []const Annotation, writer: anytype) !u32 {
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
/// every signature brace was before. What follows from a misread is a
/// build error that names the handler (a check finds nothing where it
/// requires something), not a check that passes.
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
fn arrow_returns_literal(header: []const u8) bool {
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
/// Naming one counts even when it is only passed to a helper: the
/// answer errs towards "writes", which costs a transaction and a WAL
/// entry. The other error would apply writes outside both, and the
/// server refuses those at run time.
///
/// Zig handlers take `db` whether they use it or not, and discard it
/// with `_ = db;`. That one statement does not count.
fn handle_may_write(body: []const u8, line_comment: []const u8) bool {
    var tokens = CodeTokenIterator{ .body = body, .line_comment = line_comment };
    while (tokens.next()) |token| {
        const name = body[token.start..token.end];
        if (std.mem.eql(u8, name, "worker")) return true;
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
fn is_identifier_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '$';
}

/// `start` is at an opening quote. Returns the position after the
/// closing quote. A `"` or `'` string that reaches the end of its line
/// unclosed ends there, so one stray quote cannot hide the rest of the
/// body; a backtick string may span lines.
fn skip_string_literal(body: []const u8, start: usize) usize {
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

/// Extract the first whitespace-delimited word from a SQL string.
fn sql_first_keyword(sql: []const u8) ?[]const u8 {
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

fn sql_starts_with_select(sql: []const u8) bool {
    const kw = sql_first_keyword(sql) orelse return false;
    return std.ascii.eqlIgnoreCase(kw, "SELECT");
}

fn sql_starts_with_write(sql: []const u8) bool {
    const kw = sql_first_keyword(sql) orelse return false;
    return std.ascii.eqlIgnoreCase(kw, "INSERT") or
        std.ascii.eqlIgnoreCase(kw, "UPDATE") or
        std.ascii.eqlIgnoreCase(kw, "DELETE");
}

/// Check if a function body references SQL execution without a string literal.
/// Used to warn when SQL is constructed dynamically (scanner can't validate).
fn body_references_sql(body: []const u8, phase: Phase) bool {
    return switch (phase) {
        .execute => std.mem.indexOf(u8, body, "db.execute(") != null,
        .prefetch => std.mem.indexOf(u8, body, "sql:") != null or
            std.mem.indexOf(u8, body, "sql =") != null or
            std.mem.indexOf(u8, body, "query(") != null or
            std.mem.indexOf(u8, body, "query_raw(") != null,
        .render => std.mem.indexOf(u8, body, "sql:") != null or
            std.mem.indexOf(u8, body, "query(") != null or
            std.mem.indexOf(u8, body, "query_raw(") != null,
        .translate, .worker => false,
    };
}

fn sql_preview(sql: []const u8) []const u8 {
    return sql[0..@min(sql.len, 40)];
}

// =====================================================================
// Following `route` — what the server may predict
// =====================================================================
//
// To answer in one round trip the server runs a sidecar operation's
// prefetch queries before the handler's `route` has run. The queries'
// parameters are written in terms of what `route` returns (`msg.id`,
// `msg.body.field`), so the server needs to know where `route` takes
// those from in the request. The scanner reads that off the route
// function's source, for the shapes below and no others.
//
// This is a prediction. The sidecar checks every one against what
// `route` actually returned and refuses the server's rows on a miss,
// so a shape read wrongly here costs a round trip, not a wrong row.
// A shape not read at all makes the operation take two round trips.

/// What the server does when a body field is not in the request (or is
/// not a JSON string), mirroring what `route` does with it.
const Absent = enum {
    /// `parsed.field`: the handler sees undefined, the query gets NULL.
    null_value,
    /// `String(parsed.field || "")`.
    empty,
    /// `String(parsed.field || "0".repeat(32))`: the zero id.
    zeros,
};

/// Where one value in `route`'s result comes from in the request.
const RouteValue = union(enum) {
    /// Not a shape the scanner follows.
    unknown,
    /// `req.params.name`, where `name` is in the route pattern.
    path_param: []const u8,
    /// A field of the JSON request body.
    body_field: struct { field: []const u8, absent: Absent },
    /// `"0".repeat(32)`, or no value at all where an id is expected.
    zero_id,
};

const RouteTrace = struct {
    id: RouteValue,
    body: Body,

    const Body = union(enum) {
        unknown,
        /// `route` returned no body: the handler sees the request's own.
        request,
        /// `route` built the body, field by field.
        fields: []const Field,
    };
    const Field = struct { name: []const u8, value: RouteValue };

    const unknown: RouteTrace = .{ .id = .unknown, .body = .unknown };

    /// What the server assumed before the scanner followed `route`:
    /// the id is the path's, the body is the request's. Still right for
    /// a handler language the scanner does not follow.
    const request_shaped: RouteTrace = .{ .id = .{ .path_param = "id" }, .body = .request };

    fn field(trace: *const RouteTrace, name: []const u8) RouteValue {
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
const ServerParam = union(enum) {
    /// The path's `:id`, as 32 hex digits (zero when absent or not one).
    path_id,
    path_param: []const u8,
    body_field: struct { field: []const u8, absent: Absent },
    zero_id,
    literal_int: i64,
    body_json_array: struct { field: []const u8, subfield: []const u8 },
};

/// Null when the server cannot predict the parameter.
fn server_param(spec: ParamSpec, trace: *const RouteTrace) ?ServerParam {
    const value: RouteValue = switch (spec.source) {
        .literal_int => return .{ .literal_int = spec.int_val },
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
    };
}

/// Every query's parameters as the server takes them, or null if any
/// one cannot be predicted.
fn server_queries(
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
/// its pattern.
///
/// Followed: one `return { id, body: { ... } }` (any other return must
/// be `null`), whose values are `req.params.name`, `"0".repeat(32)`,
/// `parsed.field`, `String(parsed.field || "")`,
/// `String(parsed.field || "0".repeat(32))`, or a `const` bound to one
/// of those, where `parsed` is a `const` bound to
/// `JSON.parse(req.body || "{}")`.
fn route_trace_ts(
    allocator: std.mem.Allocator,
    body: []const u8,
    request_name: []const u8,
    path_params: []const []const u8,
) RouteTrace {
    assert(request_name.len > 0);
    const follow: RouteFollow = .{
        .body = body,
        .request_name = request_name,
        .path_params = path_params,
    };
    const object = follow.returned_object() orelse return RouteTrace.unknown;

    var trace: RouteTrace = .{ .id = .zero_id, .body = .request };
    var entries = JsEntryIterator{ .text = object };
    while (entries.next()) |entry| {
        const property = js_property(entry) orelse return RouteTrace.unknown;
        if (std.mem.eql(u8, property.key, "id")) {
            trace.id = follow.value(property.value, 0);
        } else if (std.mem.eql(u8, property.key, "body")) {
            trace.body = follow.body_fields(allocator, property.value);
        }
        // `params` and anything else do not reach a query parameter.
    }
    return trace;
}

const RouteFollow = struct {
    body: []const u8,
    request_name: []const u8,
    path_params: []const []const u8,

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

        // `|| ""` or `|| "0".repeat(32)` after the source.
        var absent: ?Absent = null;
        if (js_index_top_level(text, "||")) |index| {
            const fallback = text[index + 2 ..];
            if (js_squeezed_equal(fallback, "\"\"")) {
                absent = .empty;
            } else if (js_squeezed_equal(fallback, "\"0\".repeat(32)")) {
                absent = .zeros;
            } else return .unknown;
            text = std.mem.trim(u8, text[0..index], " \t\r\n");
        }
        // String(undefined) is the text "undefined": not followed.
        if (stringified and absent == null) return .unknown;

        if (js_member(text)) |member| {
            if (follow.is_request_member(member.object, "params")) {
                for (follow.path_params) |name| {
                    if (std.mem.eql(u8, name, member.property)) return .{ .path_param = name };
                }
                return .unknown; // A query parameter.
            }
            if (!follow.is_parsed_body(member.object)) return .unknown;
            return .{ .body_field = .{
                .field = member.property,
                .absent = absent orelse .null_value,
            } };
        }

        // A const bound to one of the above. A fallback applied to the
        // name would stack on the binding's own: not followed.
        if (absent != null or stringified) return .unknown;
        if (!js_is_identifier(text)) return .unknown;
        const initializer = follow.const_initializer(text) orelse return .unknown;
        return follow.value(initializer, depth + 1);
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

/// The name a route function gives its request parameter: the first
/// identifier after the `(` that follows the annotation at `line`.
fn route_request_name(content: []const u8, line: u32) ?[]const u8 {
    var pos: usize = 0;
    var line_now: u32 = 1;
    while (pos < content.len and line_now < line) : (pos += 1) {
        if (content[pos] == '\n') line_now += 1;
    }
    const brace = std.mem.indexOfScalarPos(u8, content, pos, '{') orelse return null;
    const paren = std.mem.indexOfScalarPos(u8, content, pos, '(') orelse return null;
    if (paren > brace) return null;
    var start = paren + 1;
    while (start < brace and std.ascii.isWhitespace(content[start])) start += 1;
    var end = start;
    while (end < brace and is_identifier_char(content[end])) end += 1;
    if (end == start) return null;
    return content[start..end];
}

/// The `:name` segments of a route pattern.
fn pattern_path_params(allocator: std.mem.Allocator, pattern: []const u8) []const []const u8 {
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
    if (!ann.has_body) return RouteTrace.unknown;
    const match = ann.route_match orelse return RouteTrace.unknown;

    const content = for (files) |file| {
        if (std.mem.eql(u8, file.path, ann.file)) break file.content;
    } else return RouteTrace.unknown;
    const request_name = route_request_name(content, ann.line) orelse return RouteTrace.unknown;
    const body = SqlStringIterator.init(content, ann.line, adapter.sql_quote).body;
    return route_trace_ts(
        allocator,
        body,
        request_name,
        pattern_path_params(allocator, match.pattern),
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
    /// declares them at run time.
    two_trips,
};

/// Decide between them from a prefetch function's body. `found_sql` is
/// whether the body has an SQL string literal.
///
/// A body that calls the database with no SQL literal (the SQL is a
/// template, or built up in a variable) is two trips. It used to be
/// taken for a prefetch with no queries: the server ran none and the
/// handler was given no rows.
fn prefetch_plan(
    allocator: std.mem.Allocator,
    body: []const u8,
    /// The body is an arrow's object literal (`arrow_returns_literal`).
    literal_body: bool,
    quote: u8,
    found_sql: bool,
    param_hints: [max_annotation_param_hints]?ParamHint,
    hint_count: u8,
) PrefetchPlan {
    if (found_sql) {
        const queries = extract_prefetch_queries(
            allocator,
            body,
            literal_body,
            quote,
            param_hints,
            hint_count,
        );
        return if (queries) |extracted| .{ .one_trip = extracted } else .two_trips;
    }
    if (find_db_query_call(body, 0) != null) return .two_trips;
    return .{ .one_trip = &.{} };
}

/// Extract prefetch queries from a function body.
/// Scans for `db.query(` and `db.queryAll(` calls, extracts the SQL
/// string and parameter expressions. Returns null if extraction fails
/// (dynamic SQL, unrecognized param pattern, loop-based queries).
fn extract_prefetch_queries(
    allocator: std.mem.Allocator,
    body: []const u8,
    literal_body: bool,
    quote: u8,
    param_hints: [max_annotation_param_hints]?ParamHint,
    hint_count: u8,
) ?[]const PrefetchQuery {
    var queries: [max_prefetch_queries]PrefetchQuery = undefined;
    var query_count: usize = 0;

    // Detect loops — if the body contains `for ` or `while ` before a
    // db.query call, the query count is dynamic. Bail out.
    if (std.mem.indexOf(u8, body, "for ") != null or
        std.mem.indexOf(u8, body, "for(") != null)
    {
        return null;
    }

    // Scan for db.query( and db.queryAll( calls.
    var pos: usize = 0;
    while (pos < body.len) {
        // Find next db.query or db.queryAll call.
        const query_call = find_db_query_call(body, pos) orelse break;
        pos = query_call.after_paren;

        if (query_count >= max_prefetch_queries) return null;

        // Extract SQL string — the first quoted argument.
        const sql_start = std.mem.indexOfScalarPos(u8, body, pos, quote) orelse return null;
        var sql_end = sql_start + 1;
        while (sql_end < body.len) : (sql_end += 1) {
            if (body[sql_end] == '\\') {
                sql_end += 1;
                continue;
            }
            if (body[sql_end] == quote) break;
        }
        if (sql_end >= body.len) return null;

        const sql = body[sql_start + 1 .. sql_end];
        if (!sql_starts_with_select(sql)) return null;

        pos = sql_end + 1;

        // Extract params — everything between the SQL closing quote and the
        // closing ) of the db.query() call. Skip the comma after the SQL string.
        const params = extract_param_specs(
            allocator,
            body,
            pos,
            quote,
            param_hints,
            hint_count,
        ) orelse return null;
        pos = params.end_pos;

        queries[query_count] = .{
            .sql = sql,
            .mode = query_call.mode,
            .params = params.specs,
            .key = "", // filled in by extract_return_keys
        };
        query_count += 1;
    }

    if (query_count == 0) return &.{};

    // Extract return keys from `return { key1: ..., key2: ... }`.
    const keys = extract_return_keys(body, literal_body, query_count) orelse return null;
    for (0..query_count) |i| {
        queries[i].key = keys[i];
    }

    return allocator.dupe(PrefetchQuery, queries[0..query_count]) catch return null;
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
/// Parses: `, msg.id`, `, msg.body.field`, `, 50`, etc.
/// Returns null if any param is unrecognized.
fn extract_param_specs(
    allocator: std.mem.Allocator,
    body: []const u8,
    start: usize,
    quote: u8,
    param_hints: [max_annotation_param_hints]?ParamHint,
    hint_count: u8,
) ?ExtractedParams {
    var specs: [max_prefetch_params]ParamSpec = undefined;
    var count: usize = 0;
    const pos = start;

    // Find the closing ) — track depth for nested parens.
    var depth: u32 = 1;
    const call_end = blk: {
        var p = pos;
        while (p < body.len) : (p += 1) {
            if (body[p] == quote) {
                // Skip string literals.
                p += 1;
                while (p < body.len and body[p] != quote) : (p += 1) {
                    if (body[p] == '\\') p += 1;
                }
                continue;
            }
            if (body[p] == '(') depth += 1;
            if (body[p] == ')') {
                depth -= 1;
                if (depth == 0) break :blk p;
            }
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

        if (std.mem.eql(u8, param, "msg.id")) {
            specs[count] = .{ .source = .id, .field = "", .int_val = 0 };
        } else if (std.mem.startsWith(u8, param, "msg.body.")) {
            const field = param["msg.body.".len..];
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
        .specs = allocator.dupe(ParamSpec, specs[0..count]) catch return null,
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
const prefetch_declared_max = protocol.queries_max;

const PrefetchMode = @TypeOf(@as(PrefetchQuery, undefined).mode);

/// The name a prefetch returns a query under, and how the query reads.
const PrefetchKey = struct { key: []const u8, mode: PrefetchMode };

const PrefetchDeclared = struct {
    keys: [prefetch_declared_max]PrefetchKey = undefined,
    count: u8 = 0,
};

const PrefetchCallSite = struct { pos: usize, mode: PrefetchMode };

const PrefetchContractError = error{
    Async,
    Waits,
    ReturnsNoLiteral,
    ReturnsMore,
    ValueNotAQuery,
    QueryNotReturned,
    OrderDiffers,
    TooManyQueries,
};

fn prefetch_contract_message(err: PrefetchContractError) []const u8 {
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
fn prefetch_declared(
    header: []const u8,
    body: []const u8,
    line_comment: []const u8,
) PrefetchContractError!PrefetchDeclared {
    if (body_uses_identifier(header, "async", line_comment)) return error.Async;
    if (body_uses_identifier(header, "Promise", line_comment)) return error.Async;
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
fn prefetch_keys_agree(queries: []const PrefetchQuery, keys: []const PrefetchKey) bool {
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
fn function_header(content: []const u8, start_line: u32) []const u8 {
    var pos: usize = 0;
    var line: u32 = 1;
    while (pos < content.len and line < start_line) : (pos += 1) {
        if (content[pos] == '\n') line += 1;
    }
    const brace = function_body_open(content, pos) orelse return content[pos..];
    assert(brace >= pos);
    return content[pos..brace];
}

fn has_name(ss: *const StatusSet, name: []const u8) bool {
    for (ss.slice()) |s| {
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
const OperationEntry = struct {
    name: []const u8,
    value: OperationValue,
    /// False only when the scanned `[handle]` provably cannot write. An
    /// operation with no scanned handler (deleted, or served by another
    /// handler set) has nothing to prove it, so it stays a write.
    mutation: bool = true,
    /// The scan holds a `[worker]` phase for it: it is run to complete
    /// a worker dispatch, never by a request.
    worker: bool = false,
};

const registry_file_size_max = 64 * 1024;
const registry_value_root = 0;
/// What an operation's number is stored as: in the generated enum, in
/// a WAL entry, in a frame.
const OperationValue = u16;
const registry_value_max = std.math.maxInt(OperationValue);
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
                "error: {s}: cannot read the operation registry: {}\n",
                .{ path, err },
            );
            return error.RegistryInvalid;
        },
    };
    try registry_parse(allocator, path, content, &registry, stderr);
    return registry;
}

fn registry_parse(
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
            "error: {s}: the operation registry is not valid JSON: {}\n",
            .{ path, err },
        );
        return error.RegistryInvalid;
    };
    if (parsed != .object) {
        try stderr.print("error: {s}: the operation registry must be a JSON object\n", .{path});
        return error.RegistryInvalid;
    }

    const names_by_value = try allocator.alloc(?[]const u8, registry_value_max + 1);
    defer allocator.free(names_by_value);

    @memset(names_by_value, null);
    var entries = parsed.object.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        if (!operation_name_valid(name)) {
            try stderr.print("error: {s}: '{s}' is not an operation name\n", .{ path, name });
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
        try stderr.print("error: {s}: no '{s}' operation with value {d}\n", .{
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
    if (name.len == 0) return false;
    if (name.len > std.math.maxInt(u8)) return false;
    if (std.ascii.isDigit(name[0])) return false;
    for (name) |char| {
        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char) and char != '_') return false;
    }
    return true;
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
fn registry_assign(
    allocator: std.mem.Allocator,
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
        if (!operation_name_valid(name)) {
            try stderr.print(
                "error: '.{s}' is not an operation name: use a-z, 0-9 and _\n",
                .{name},
            );
            return error.RegistryInvalid;
        }
        if (value_last == registry_value_max) {
            try stderr.print("error: the operation registry is full: values 1..{d} are " ++
                "taken and a value is never reused. No room for '.{s}'.\n", .{
                registry_value_max,
                name,
            });
            return error.RegistryFull;
        }
        value_last += 1;
        try registry.append(.{ .name = try allocator.dupe(u8, name), .value = value_last });
        try stdout.print("note: new operation '.{s}' assigned value {d}\n", .{ name, value_last });
        added += 1;
    }
    return added;
}

/// Whether `ann` is a [route] or [prefetch] of an operation that the
/// scan also gives a [worker] phase. The server only ever runs a
/// worker operation to complete a dispatch, with the worker's result
/// as its input.
fn worker_phase_misplaced(annotations: []const Annotation, ann: Annotation) bool {
    if (ann.phase != .translate and ann.phase != .prefetch) return false;
    for (annotations) |other| {
        if (other.phase != .worker) continue;
        if (std.mem.eql(u8, other.operation, ann.operation)) return true;
    }
    return false;
}

/// Mark as reads the operations whose scanned `[handle]` cannot write,
/// and as workers those with a `[worker]` phase.
fn registry_derive_mutations(
    registry: []OperationEntry,
    annotations: []const Annotation,
    files: []const FileRecord,
) void {
    for (registry) |*entry| {
        assert(entry.mutation);
        assert(!entry.worker);
        if (entry.value == registry_value_root) {
            entry.mutation = false;
            continue;
        }
        var handle: ?Annotation = null;
        var is_worker = false;
        for (annotations) |ann| {
            if (!std.mem.eql(u8, ann.operation, entry.name)) continue;
            if (ann.phase == .execute) handle = ann;
            if (ann.phase == .worker) is_worker = true;
        }
        entry.worker = is_worker;
        // A worker completion is recorded in the WAL whatever it writes.
        if (is_worker) continue;
        const ann = handle orelse continue;
        if (!ann.has_body) {
            entry.mutation = false;
            continue;
        }
        const content = for (files) |file| {
            if (std.mem.eql(u8, file.path, ann.file)) break file.content;
        } else continue;
        const line_comment = comment_prefix(ann.file) orelse continue;
        const body = SqlStringIterator.init(content, ann.line, '`').body;
        entry.mutation = handle_may_write(body, line_comment);
    }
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
const statuses_framework = [_][]const u8{ "ok", "storage_error" };

/// The project's status list: the framework's, then every status a
/// scanned `[handle]` returns, by name. A status crosses the wire as
/// its name and its number is stored nowhere, so unlike operations the
/// numbers may change from build to build.
fn statuses_collect(
    allocator: std.mem.Allocator,
    op_statuses: []const OperationStatuses,
    stderr: anytype,
) !std.ArrayList([]const u8) {
    var statuses = std.ArrayList([]const u8).init(allocator);
    errdefer statuses.deinit();

    for (op_statuses) |operation| {
        for (operation.statuses.slice()) |name| {
            if (!operation_name_valid(name)) {
                try stderr.print("error: .{s} returns status '{s}': use a-z, 0-9 and _\n", .{
                    operation.operation, name,
                });
                return error.StatusInvalid;
            }
            const listed = for (statuses.items) |existing| {
                if (std.mem.eql(u8, existing, name)) break true;
            } else for (statuses_framework) |existing| {
                if (std.mem.eql(u8, existing, name)) break true;
            } else false;
            if (!listed) try statuses.append(name);
        }
    }
    std.mem.sort([]const u8, statuses.items, {}, string_less);
    try statuses.insertSlice(0, &statuses_framework);

    // Status is an enum(u8) numbered from 1.
    if (statuses.items.len > std.math.maxInt(u8)) {
        try stderr.print("error: {d} statuses; the limit is {d}\n", .{
            statuses.items.len, std.math.maxInt(u8),
        });
        return error.StatusInvalid;
    }
    return statuses;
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
fn emit_is_worker(w: anytype, registry: []const OperationEntry) !void {
    assert(registry.len > 0);
    assert(!registry[0].worker);
    try w.writeAll(
        \\    /// The operation completes a worker dispatch: it has a [worker]
        \\    /// phase, and no route. A request never runs it. An operation
        \\    /// with no handler in the scan is not known to be one.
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

/// Write the annotation manifest as JSON.
/// This is the contract between the scanner and language adapters.
/// Annotations are sorted by file + line for deterministic output
/// regardless of filesystem directory walk order.
fn emit_manifest(
    allocator: std.mem.Allocator,
    out_path: []const u8,
    annotations: []const Annotation,
    op_statuses: []const OperationStatuses,
    body_max: ?u32,
) !void {
    // Sort for deterministic output — filesystem walk order varies.
    const sorted = try allocator.dupe(Annotation, annotations);
    std.mem.sort(Annotation, sorted, {}, struct {
        fn less(_: void, a: Annotation, b: Annotation) bool {
            const file_cmp = std.mem.order(u8, a.file, b.file);
            if (file_cmp != .eq) return file_cmp == .lt;
            return a.line < b.line;
        }
    }.less);

    var buf = std.ArrayList(u8).init(allocator);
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
            if (ann.has_body) "true" else "false",
        });

        // Include route match for translate (route) phase annotations.
        if (ann.route_match) |rm| {
            try w.print(", \"route_match\": {{ \"method\": \"{s}\", \"pattern\": \"{s}\"", .{
                @tagName(rm.method), rm.pattern,
            });
            if (rm.query_params.len > 0) {
                try w.writeAll(", \"query_params\": [");
                for (rm.query_params.names[0..rm.query_params.len], 0..) |name, qi| {
                    if (qi > 0) try w.writeAll(", ");
                    try w.print("\"{s}\"", .{name});
                }
                try w.writeAll("]");
            }
            try w.writeAll(" }");
        }

        // The queries the server runs itself for a sidecar operation
        // (one round trip), as the parameters each is given, in terms
        // of the routed message. The server runs them before `route`
        // has run, on parameters it took from the request; the sidecar
        // works out from this list what `route`'s result calls for and
        // refuses the server's rows if the two differ. Absent when the
        // operation takes two round trips.
        if (ann.phase == .prefetch and adapter.runtime == .sidecar and !ann.extraction_failed) {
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

        // Include statuses for execute (handle) phase annotations.
        if (ann.phase == .execute) {
            for (op_statuses) |os| {
                if (std.mem.eql(u8, os.operation, ann.operation)) {
                    try w.writeAll(", \"statuses\": [");
                    for (os.statuses.slice(), 0..) |s, j| {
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

    const file = try std.fs.cwd().createFile(out_path, .{});
    defer file.close();

    try file.writeAll(buf.items);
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
        .literal_int => |value| try w.print(
            ".{{ .source = .literal_int, .field = \"\", .int_val = {d} }}",
            .{value},
        ),
        .body_json_array => |array| try w.print(
            ".{{ .source = .body_json_array, " ++
                ".field = \"{s}\", .subfield = \"{s}\", .int_val = 0 }}",
            .{ array.field, array.subfield },
        ),
    }
}

fn emit_manifest_queries(w: anytype, queries: []const PrefetchQuery) !void {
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
fn emit_routes_section(
    allocator: std.mem.Allocator,
    w: anytype,
    annotations: []const Annotation,
) !void {
    // Collect route entries from translate-phase annotations.
    const RouteEntry = struct {
        operation: []const u8,
        method: []const u8,
        pattern: []const u8,
        query_params: RouteMatch.QueryParams,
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
        const names = route.query_params.names[0..route.query_params.len];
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

/// One native handler: the operation and the path of its module as
/// the generated file imports it.
const HandlerImport = struct {
    operation: []const u8,
    import_path: []const u8,
};

/// The project's native (Zig) handlers, in registry order: every
/// operation whose `[handle]` is in a `.zig` file. `out_dir` is the
/// directory the table is written to; import paths are relative to it,
/// as `@import` wants them.
fn handler_imports_collect(
    arena: std.mem.Allocator,
    annotations: []const Annotation,
    registry: []const OperationEntry,
    out_dir: []const u8,
) ![]const HandlerImport {
    var imports = std.ArrayList(HandlerImport).init(arena);
    for (registry) |entry| {
        const handle: Annotation = for (annotations) |ann| {
            if (ann.phase != .execute) continue;
            if (std.mem.eql(u8, ann.operation, entry.name)) break ann;
        } else continue;
        if (!std.mem.endsWith(u8, handle.file, ".zig")) continue;

        const relative = try std.fs.path.relative(arena, out_dir, handle.file);
        // `@import` takes forward slashes on every platform.
        std.mem.replaceScalar(u8, relative, std.fs.path.sep, '/');
        try imports.append(.{ .operation = entry.name, .import_path = relative });
    }
    return imports.items;
}

/// The table `framework/handler_dispatch.zig` derives dispatch from.
/// Nothing but the imports: Zig requires string literals for @import,
/// so this is the one part of dispatch that cannot be derived.
fn emit_handler_imports(w: anytype, imports: []const HandlerImport) !void {
    try w.writeAll(
        \\/// The project's native (Zig) handlers, by operation. An operation
        \\/// that is not here runs in the sidecar. The framework derives
        \\/// dispatch from this table.
        \\
    );
    if (imports.len == 0) {
        // As `zig fmt` writes an empty struct.
        try w.writeAll("pub const handler_imports = struct {};\n");
        return;
    }
    try w.writeAll("pub const handler_imports = struct {\n");
    for (imports) |import| {
        try w.print(
            "    pub const {s} = @import(\"{s}\");\n",
            .{ import.operation, import.import_path },
        );
    }
    try w.writeAll("};\n");
}

/// Write the project file: everything about a project that is compiled
/// into its server. It imports only `std` and the project's own native
/// handlers, so it is the same text wherever the project lives; the
/// framework supplies the types of its tables (`framework/project.zig`).
fn emit_project_zig(
    allocator: std.mem.Allocator,
    out_path: []const u8,
    annotations: []const Annotation,
    registry: []const OperationEntry,
    statuses: []const []const u8,
    body_max: ?u32,
) !void {
    if (body_max) |limit| {
        assert(limit >= http.body_max_floor);
        assert(limit <= http.body_max_ceiling);
    }
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var buf = std.ArrayList(u8).init(arena);
    const w = buf.writer();

    try w.writeAll(
        \\// Auto-generated by annotation scanner — do not edit.
        \\//
        \\// This project as its server is compiled with it: operations,
        \\// statuses, routes, the queries the server runs itself, and the
        \\// native handlers. The framework supplies the table types.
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
            \\/// and of the body `route` returns.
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
    const out_dir = std.fs.path.dirname(out_path) orelse ".";
    try emit_handler_imports(
        w,
        try handler_imports_collect(arena, annotations, registry, out_dir),
    );

    const file = try std.fs.cwd().createFile(out_path, .{});
    defer file.close();

    try file.writeAll(buf.items);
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
            if (ann.extraction_failed) {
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
                try w.print("                .sql = \"{s}\",\n", .{q.sql});
                try w.print("                .mode = .{s},\n", .{@tagName(q.mode)});

                // Params, as the server takes them from the request.
                try w.print("                .params = &.{{", .{});
                for (server_params, 0..) |p, pi| {
                    if (pi > 0) try w.print(", ", .{});
                    try emit_server_param(w, p);
                }
                try w.print("}},\n", .{});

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

// =====================================================================
// Tests
// =====================================================================

test "parse_annotation valid" {
    const result = parse_annotation("// [handle] .create_product", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.phase, .execute);
    try std.testing.expect(std.mem.eql(u8, result.?.operation, "create_product"));
}

test "parse_annotation with leading whitespace" {
    const result = parse_annotation("  // [render] .get_product", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.phase, .render);
}

test "parse_annotation python style" {
    const result = parse_annotation("# [route] .list_products", "#");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.phase, .translate);
    try std.testing.expect(std.mem.eql(u8, result.?.operation, "list_products"));
}

test "parse_annotation all user-facing phases" {
    const route = parse_annotation("// [route] .create_product", "//");
    try std.testing.expect(route != null);
    try std.testing.expectEqual(route.?.phase, .translate);

    const prefetch = parse_annotation("// [prefetch] .create_product", "//");
    try std.testing.expect(prefetch != null);
    try std.testing.expectEqual(prefetch.?.phase, .prefetch);

    const handle = parse_annotation("// [handle] .get_product", "//");
    try std.testing.expect(handle != null);
    try std.testing.expectEqual(handle.?.phase, .execute);

    const render = parse_annotation("// [render] .list_products", "//");
    try std.testing.expect(render != null);
    try std.testing.expectEqual(render.?.phase, .render);
}

test "parse_annotation rejects internal prefetch name" {
    // "prefetch" is a valid user-facing name (unlike translate/execute).
    const result = parse_annotation("// [prefetch] .get_product", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.phase, .prefetch);
}

test "user_phase_name round-trips" {
    try std.testing.expect(std.mem.eql(u8, user_phase_name(.translate), "route"));
    try std.testing.expect(std.mem.eql(u8, user_phase_name(.prefetch), "prefetch"));
    try std.testing.expect(std.mem.eql(u8, user_phase_name(.execute), "handle"));
    try std.testing.expect(std.mem.eql(u8, user_phase_name(.render), "render"));
}

test "parse_annotation rejects internal phase names" {
    // Internal names belong to Zig framework, not handler annotations.
    try std.testing.expect(parse_annotation("// [translate] .foo", "//") == null);
    try std.testing.expect(parse_annotation("// [execute] .foo", "//") == null);
}

test "parse_annotation invalid phase" {
    try std.testing.expect(parse_annotation("// [unknown] .foo", "//") == null);
}

test "parse_annotation no dot" {
    try std.testing.expect(parse_annotation("// [execute] create_product", "//") == null);
}

test "parse_annotation not a comment" {
    try std.testing.expect(parse_annotation("export function foo()", "//") == null);
}

test "is_comment" {
    try std.testing.expect(is_comment("// hello", "//"));
    try std.testing.expect(is_comment("  // hello", "//"));
    try std.testing.expect(!is_comment("export function", "//"));
    try std.testing.expect(is_comment("# hello", "#"));
}

test "is_empty" {
    try std.testing.expect(is_empty(""));
    try std.testing.expect(is_empty("  \t  "));
    try std.testing.expect(!is_empty("code"));
}

test "comment_prefix by extension" {
    // Adapter-known extensions return the appropriate comment marker.
    try std.testing.expect(std.mem.eql(u8, comment_prefix("foo.ts").?, "//"));
    try std.testing.expect(std.mem.eql(u8, comment_prefix("bar.js").?, "//"));
    try std.testing.expect(std.mem.eql(u8, comment_prefix("baz.zig").?, "//"));
    // Unknown extensions return null. comment_prefix is constrained to
    // adapter-known extensions (comptime check in the adapters block);
    // adding a polyglot language extends both comment_prefix and adapters
    // atomically.
    try std.testing.expect(comment_prefix("foo.py") == null);
    try std.testing.expect(comment_prefix("foo.go") == null);
    try std.testing.expect(comment_prefix("readme.md") == null);
}

// --- parse_match_directive tests ---

test "match: valid GET" {
    const result = parse_match_directive("// match GET /products/:id", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .get);
    try std.testing.expect(std.mem.eql(u8, result.?.pattern, "/products/:id"));
}

test "match: valid POST with sub-resource" {
    const result = parse_match_directive("// match POST /orders/:id/complete", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .post);
    try std.testing.expect(std.mem.eql(u8, result.?.pattern, "/orders/:id/complete"));
}

test "match: valid DELETE" {
    const result = parse_match_directive("// match DELETE /products/:id", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .delete);
}

test "match: case insensitive method" {
    const result = parse_match_directive("// match get /products", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .get);
}

test "match: root path" {
    const result = parse_match_directive("// match GET /", "//");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?.pattern, "/"));
}

test "match: python style" {
    const result = parse_match_directive("# match GET /products/:id", "#");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .get);
}

test "match: rejects missing method" {
    try std.testing.expect(parse_match_directive("// match /products/:id", "//") == null);
}

test "match: rejects invalid method" {
    try std.testing.expect(parse_match_directive("// match TRACE /products", "//") == null);
}

test "match: rejects missing path" {
    try std.testing.expect(parse_match_directive("// match GET", "//") == null);
}

test "match: rejects path without leading slash" {
    try std.testing.expect(parse_match_directive("// match GET products/:id", "//") == null);
}

test "match: rejects non-match comment" {
    try std.testing.expect(parse_match_directive("// some comment", "//") == null);
}

test "match: rejects plain code" {
    try std.testing.expect(parse_match_directive("pub fn route() void {}", "//") == null);
}

test "match: leading whitespace" {
    const result = parse_match_directive("  // match GET /products", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .get);
}

// --- parse_query_directive tests ---

test "query: valid name" {
    const result = parse_query_directive("// query q", "//");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?, "q"));
}

test "query: underscore name" {
    const result = parse_query_directive("// query page_size", "//");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?, "page_size"));
}

test "query: leading whitespace" {
    const result = parse_query_directive("  // query q", "//");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?, "q"));
}

test "query: trailing whitespace" {
    const result = parse_query_directive("// query q  ", "//");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?, "q"));
}

test "query: python comment prefix" {
    const result = parse_query_directive("# query q", "#");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?, "q"));
}

test "query: rejects empty name" {
    try std.testing.expect(parse_query_directive("// query ", "//") == null);
}

test "query: rejects hyphenated name" {
    try std.testing.expect(parse_query_directive("// query q-name", "//") == null);
}

test "query: rejects dotted name" {
    try std.testing.expect(parse_query_directive("// query q.name", "//") == null);
}

test "query: rejects non-query comment" {
    try std.testing.expect(parse_query_directive("// some comment", "//") == null);
}

test "query: rejects match directive" {
    try std.testing.expect(parse_query_directive("// match GET /products", "//") == null);
}

test "query: rejects wrong prefix" {
    try std.testing.expect(parse_query_directive("# query q", "//") == null);
}

// --- validate_route_pattern tests ---

test "pattern: valid paths" {
    try std.testing.expect(validate_route_pattern("/") == null);
    try std.testing.expect(validate_route_pattern("/products") == null);
    try std.testing.expect(validate_route_pattern("/products/:id") == null);
    try std.testing.expect(validate_route_pattern("/orders/:id/complete") == null);
    try std.testing.expect(validate_route_pattern("/go/:slug") == null);
}

test "pattern: rejects empty" {
    try std.testing.expect(validate_route_pattern("") != null);
}

test "pattern: rejects no leading slash" {
    try std.testing.expect(validate_route_pattern("products") != null);
}

test "pattern: rejects trailing slash" {
    try std.testing.expect(validate_route_pattern("/products/") != null);
}

test "pattern: rejects double slash" {
    try std.testing.expect(validate_route_pattern("/products//list") != null);
}

test "pattern: rejects empty param name" {
    try std.testing.expect(validate_route_pattern("/products/:") != null);
}

test "pattern: rejects invalid param characters" {
    try std.testing.expect(validate_route_pattern("/products/:id-name") != null);
    try std.testing.expect(validate_route_pattern("/products/:id.format") != null);
}

test "pattern: accepts underscore in param" {
    try std.testing.expect(validate_route_pattern("/products/:product_id") == null);
}

test "match: PUT and PATCH" {
    const put = parse_match_directive("// match PUT /products/:id", "//");
    try std.testing.expect(put != null);
    try std.testing.expectEqual(put.?.method, .put);

    const patch = parse_match_directive("// match PATCH /products/:id", "//");
    try std.testing.expect(patch != null);
    try std.testing.expectEqual(patch.?.method, .patch);
}

// --- scan_file_content tests (match integration) ---

test "scan: route with match directive" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products/:id
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expectEqual(Phase.translate, result.annotations.items[0].phase);
    try std.testing.expect(result.annotations.items[0].has_body);
    try std.testing.expect(result.annotations.items[0].route_match != null);
    try std.testing.expectEqual(result.annotations.items[0].route_match.?.method, .get);
    const pat = result.annotations.items[0].route_match.?.pattern;
    try std.testing.expect(std.mem.eql(u8, pat, "/products/:id"));
}

test "scan: route without match directive" {
    var result = try test_scan(
        \\// [route] .get_product
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expect(result.annotations.items[0].route_match == null);
}

test "scan: match directive on non-route phase is error" {
    var result = try test_scan(
        \\// [handle] .get_product
        \\// match GET /products/:id
        \\pub fn handle() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 1), result.errors);
}

test "scan: match directive without annotation is error" {
    var result = try test_scan(
        \\// match GET /products/:id
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 1), result.errors);
}

test "scan: duplicate match directive is error" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products/:id
        \\// match POST /products
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 1), result.errors);
}

test "scan: invalid route pattern is error" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products//list
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 1), result.errors);
    // Invalid pattern — annotation registered without route_match.
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expect(result.annotations.items[0].route_match == null);
}

test "scan: route with match followed by another annotation does not leak" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products/:id
        \\// [prefetch] .get_product
        \\pub fn prefetch() void {}
    );
    defer free_test_scan(&result.annotations);

    // Route had no body — error. Match pattern must be freed.
    try std.testing.expect(result.errors > 0);
}

test "scan: route with match at EOF does not leak" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products/:id
    );
    defer free_test_scan(&result.annotations);

    // No function body follows — warning, no registration.
    // The duped pattern must be freed (std.testing.allocator catches leaks).
    try std.testing.expectEqual(@as(usize, 0), result.annotations.items.len);
}

// --- worker_failed check ---

/// The body of the first function at or after line 1, as the worker
/// validation extracts it.
fn test_handle_reads_worker_failed(content: []const u8) bool {
    const body = SqlStringIterator.init(content, 1, '`').body;
    assert(body.len > 0);
    return body_uses_identifier(body, "worker_failed", "//");
}

test "worker_failed: read as code is accepted" {
    try std.testing.expect(test_handle_reads_worker_failed(
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  if (ctx.worker_failed) {
        \\    db.execute("UPDATE orders SET payment_status = 'failed' WHERE id = ?", ctx.id);
        \\    return "failed";
        \\  }
        \\  return "ok";
        \\}
    ));
    // Negated, destructured, after a string and a comment on the same line.
    try std.testing.expect(test_handle_reads_worker_failed("function handle(ctx) {" ++
        " const s = \"it's fine\"; /* note */ if (!ctx.worker_failed) return \"ok\"; }"));
    try std.testing.expect(test_handle_reads_worker_failed(
        "function handle(ctx) { const { worker_failed } = ctx; return worker_failed ? 1 : 0; }",
    ));
    try std.testing.expect(test_handle_reads_worker_failed(
        "pub fn handle(ctx: Ctx) Status { return if (ctx.worker_failed) .failed else .ok; }",
    ));
}

test "worker_failed: mention in a comment is rejected" {
    try std.testing.expect(!test_handle_reads_worker_failed(
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  // TODO: check ctx.worker_failed
        \\  db.execute("UPDATE orders SET payment_status = 'paid' WHERE id = ?", ctx.id);
        \\  return "ok";
        \\}
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { /* ctx.worker_failed\n is handled elsewhere */ return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { return \"ok\"; // worker_failed\n}",
    ));
}

test "worker_failed: longer identifier is rejected" {
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { const worker_failed_count = 0; return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { if (ctx.is_worker_failed) return \"failed\"; return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { if (ctx.$worker_failed) return \"failed\"; return \"ok\"; }",
    ));
}

test "worker_failed: mention in a string literal is rejected" {
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { log(\"worker_failed\"); return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { log('ctx.worker_failed \\' still'); return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { log(`worker_failed\nworker_failed`); return \"ok\"; }",
    ));
    // A Zig multiline string line.
    try std.testing.expect(!test_handle_reads_worker_failed(
        "pub fn handle(ctx: Ctx) Status {\n    const sql =\n" ++
            "        \\\\UPDATE t SET worker_failed = 1\n    ;\n    return .ok;\n}",
    ));
}

test "worker_failed: an unclosed quote does not hide the rest of the body" {
    try std.testing.expect(test_handle_reads_worker_failed(
        "function handle(ctx) {\n  const re = /\"/;\n" ++
            "  if (ctx.worker_failed) return \"failed\";\n}",
    ));
}

// --- function body ---

fn test_body(content: []const u8) []const u8 {
    return SqlStringIterator.init(content, 1, '`').body;
}

test "function body: braces in the signature are not the body" {
    // An object type among the parameters. The body was taken to be
    // the type, so every check of the code checked nothing.
    const parameter = test_body(
        \\// [handle] .charge_payment
        \\export function handle(ctx: Completion<{ charge_id: string }>, db: WriteDb): string {
        \\  if (ctx.worker_failed) return "failed";
        \\  return "ok";
        \\}
    );
    try std.testing.expect(std.mem.startsWith(u8, parameter, "\n  if (ctx.worker_failed)"));
    try std.testing.expect(std.mem.indexOf(u8, parameter, "charge_id") == null);

    // A destructured parameter, and an object as the return type.
    const returned = test_body(
        \\// [handle] .a
        \\export function handle({ id, body }: HandleContext, db: WriteDb): { status: string } {
        \\  db.execute("UPDATE t SET a = 1 WHERE id = ?1", id);
        \\  return { status: "ok" };
        \\}
    );
    try std.testing.expect(std.mem.startsWith(u8, returned, "\n  db.execute("));

    // A promise of an object, and an arrow function.
    const promised = test_body(
        \\// [prefetch] .a
        \\export const prefetch = async (msg: Message, db: Db): Promise<{ a: number }> => {
        \\  return { a: 1 };
        \\};
    );
    try std.testing.expect(std.mem.startsWith(u8, promised, "\n  return { a: 1 };"));

    // An arrow whose body is the object it returns: the body is the
    // literal. It was read as a type, and the body search ran on into
    // the next function.
    const expression = test_body(
        \\// [prefetch] .a
        \\export const prefetch = (msg: Message, db: Db) => ({ a: db.query("SELECT 1") });
        \\
        \\// [handle] .a
        \\export function handle(ctx, db) { return "ok"; }
    );
    try std.testing.expectEqualStrings(" a: db.query(\"SELECT 1\") }", expression);

    // Zig: nothing to skip.
    const zig = test_body(
        \\// [handle] .a
        \\pub fn handle(ctx: Context, db: anytype) t.ExecuteResult {
        \\    _ = db;
        \\}
    );
    try std.testing.expect(std.mem.startsWith(u8, zig, "\n    _ = db;"));
}

test "function body: comments around and inside it do not move its ends" {
    // Between the annotation and the function.
    const before = test_body(
        \\// [handle] .a
        \\// Runs (later) when { the worker } has ended.
        \\export function handle(ctx) {
        \\  return "ok";
        \\}
    );
    try std.testing.expect(std.mem.startsWith(u8, before, "\n  return \"ok\";"));

    // An apostrophe or a brace in a comment inside the body: the body
    // ran on to the end of the file, into the next function.
    const inside = test_body(
        \\// [handle] .a
        \\export function handle(ctx) {
        \\  // don't count this { brace
        \\  /* nor this one: { */
        \\  return "ok";
        \\}
        \\
        \\// [render] .a
        \\export function render(ctx) { return "SELECT 1"; }
    );
    try std.testing.expect(std.mem.indexOf(u8, inside, "return \"ok\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, inside, "render") == null);

    // A brace in a string.
    const string = test_body(
        \\// [handle] .a
        \\export function handle(ctx, db) {
        \\  db.execute("UPDATE t SET doc = '{' WHERE id = ?1", ctx.id);
        \\  return "ok";
        \\}
        \\function after() {}
    );
    try std.testing.expect(std.mem.indexOf(u8, string, "return \"ok\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, string, "after") == null);
}

// --- worker call check ---

/// The workers the first function of `content` dispatches, joined by
/// commas.
fn test_worker_calls(content: []const u8, buffer: []u8) []const u8 {
    const body = SqlStringIterator.init(content, 1, '`').body;
    assert(body.len > 0);
    var calls = WorkerCallIterator{ .tokens = .{ .body = body, .line_comment = "//" } };
    var stream = std.io.fixedBufferStream(buffer);
    while (calls.next()) |name| {
        if (stream.pos > 0) stream.writer().writeByte(',') catch unreachable;
        stream.writer().writeAll(name) catch unreachable;
    }
    return stream.getWritten();
}

test "worker calls: each call in a handle body is found, in order" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("charge_payment,send_order_email", test_worker_calls(
        \\export function handle(ctx: HandleContext, db: WriteDb, worker: Workers): string {
        \\  db.execute("INSERT INTO orders (id) VALUES (?1)", ctx.id);
        \\  worker.charge_payment(ctx.id, { amount: 5 });
        \\  if (ctx.body.email) worker.send_order_email (ctx.id, { email: ctx.body.email });
        \\  return "ok";
        \\}
    , &buffer));
    // The same worker twice is two dispatches.
    try std.testing.expectEqualStrings("a,a", test_worker_calls(
        "function handle(ctx, db, worker) { worker.a(ctx.id); worker.a(ctx.id); return \"ok\"; }",
        &buffer,
    ));
}

test "worker calls: what is not a call of the worker argument is not one" {
    var buffer: [256]u8 = undefined;
    // A comment, a string, a template literal.
    try std.testing.expectEqualStrings("", test_worker_calls(
        \\export function handle(ctx: HandleContext, db: WriteDb, worker: Workers): string {
        \\  // worker.charge_payment(ctx.id) once payments exist
        \\  const note = "worker.send_order_email(id)";
        \\  /* worker.process_image(ctx.id) */
        \\  return "ok";
        \\}
    , &buffer));
    // A field of something else, a longer name, a property that is not
    // called, the argument on its own.
    try std.testing.expectEqualStrings("", test_worker_calls(
        "function handle(ctx, db, worker) { ctx.worker.a(1); my_worker.b(1); workers.c(1);" ++
            " const f = worker.d; helper(worker); return \"ok\"; }",
        &buffer,
    ));
}

test "worker calls: a call names a declared worker or it does not" {
    const annotations = [_]Annotation{
        .{
            .phase = .worker,
            .operation = "charge_payment",
            .file = "a.ts",
            .line = 1,
            .has_body = true,
        },
        .{
            .phase = .execute,
            .operation = "create_order",
            .file = "b.ts",
            .line = 1,
            .has_body = true,
        },
    };
    try std.testing.expect(worker_declared(&annotations, "charge_payment"));
    // An operation that is not a worker.
    try std.testing.expect(!worker_declared(&annotations, "create_order"));
    try std.testing.expect(!worker_declared(&annotations, "charge"));
}

/// The lines `worker_uses_check` reports for one TypeScript file, each
/// as `<line>:<first word of the reason>`, joined by commas.
fn test_worker_uses(content: []const u8, buffer: []u8) ![]const u8 {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    defer free_test_scan(&annotations);

    const scan_errors = try scan_file_content(
        std.testing.allocator,
        content,
        "//",
        "file.ts",
        &annotations,
    );
    try std.testing.expectEqual(@as(u32, 0), scan_errors);

    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    const file: FileRecord = .{ .path = "file.ts", .content = content };
    const errors = try worker_uses_check(file, annotations.items, report.writer());

    var stream = std.io.fixedBufferStream(buffer);
    var lines = std.mem.splitScalar(u8, report.items, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parts = std.mem.splitScalar(u8, line, ':');
        try std.testing.expectEqualStrings("error", parts.next().?);
        try std.testing.expectEqualStrings(" file.ts", parts.next().?);
        const number = parts.next().?;
        var words = std.mem.tokenizeScalar(u8, parts.next().?, ' ');
        try std.testing.expectEqualStrings("`worker`", words.next().?);
        _ = words.next().?;
        if (stream.pos > 0) try stream.writer().writeByte(',');
        try stream.writer().print("{s}:{s}", .{ number, words.next().? });
        count += 1;
    }
    try std.testing.expectEqual(errors, count);
    return stream.getWritten();
}

test "worker uses: the import and a call in a handle are what is allowed" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("", try test_worker_uses(
        \\import type { HandleContext, WriteDb } from "tigerweb-node";
        \\import {
        \\  worker,
        \\} from "tigerweb-node";
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  // worker is not code here, and "worker" is not either.
        \\  if (ctx.worker_failed) return "failed";
        \\  worker.charge_payment(ctx.id, { amount: 5 });
        \\  worker.send_order_email (ctx.id);
        \\  return `<p>the worker.charge_payment is on its way</p>`;
        \\}
    , &buffer));
}

test "worker uses: a helper cannot dispatch, in any of the ways it could be written" {
    var buffer: [256]u8 = undefined;
    // A helper that dispatches, called from the handle: the indirect
    // call. Refused where the helper names `worker`.
    try std.testing.expectEqualStrings("4:used", try test_worker_uses(
        \\import { worker } from "tigerweb-node";
        \\
        \\function charge(id: string) {
        \\  worker.charge_payment(id);
        \\}
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext): string {
        \\  charge(ctx.id);
        \\  return "ok";
        \\}
    , &buffer));
    // The handle hands `worker` to a helper, stores it, picks the name
    // at run time, or reaches it through something else.
    try std.testing.expectEqualStrings("5:only,6:only,7:only,8:only", try test_worker_uses(
        \\import { worker } from "tigerweb-node";
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext): string {
        \\  helper(worker, ctx.id);
        \\  const dispatch = worker;
        \\  worker[ctx.body.name](ctx.id);
        \\  sdk.worker.charge_payment(ctx.id);
        \\  return "ok";
        \\}
    , &buffer));
    // Another phase, and a file with no handler in it at all.
    try std.testing.expectEqualStrings("5:used", try test_worker_uses(
        \\import { worker } from "tigerweb-node";
        \\
        \\// [render] .create_order
        \\export function render(ctx: RenderContext): string {
        \\  worker.charge_payment(ctx.id);
        \\  return "";
        \\}
    , &buffer));
    try std.testing.expectEqualStrings("2:used", try test_worker_uses(
        \\import { worker } from "tigerweb-node";
        \\export const charge = (id: string) => worker.charge_payment(id);
    , &buffer));
}

test "worker uses: the name cannot be given to anything else" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("1:only", try test_worker_uses(
        \\import { worker as jobs } from "tigerweb-node";
    , &buffer));
    try std.testing.expectEqualStrings("1:only", try test_worker_uses(
        \\import { jobs as worker } from "./jobs.ts";
    , &buffer));
    // The old form: `worker` as a parameter of handle.
    try std.testing.expectEqualStrings("2:used", try test_worker_uses(
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext, db: WriteDb, worker: Workers): string {
        \\  return "ok";
        \\}
    , &buffer));
}

test "worker uses: a call inside a template literal is refused, not missed" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("5:called", try test_worker_uses(
        \\import { worker } from "tigerweb-node";
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext): string {
        \\  const note = `it's ${worker.charge_payment(ctx.id)}`;
        \\  return "ok";
        \\}
    , &buffer));
}

/// What `worker_uses_check` reports for one Zig file: the number of
/// errors and the report.
fn test_worker_uses_zig(content: []const u8, report: *std.ArrayList(u8)) !u32 {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    defer free_test_scan(&annotations);

    const scan_errors = try scan_file_content(
        std.testing.allocator,
        content,
        "//",
        "file.zig",
        &annotations,
    );
    try std.testing.expectEqual(@as(u32, 0), scan_errors);
    const file: FileRecord = .{ .path = "file.zig", .content = content };
    return worker_uses_check(file, annotations.items, report.writer());
}

test "worker uses: a Zig handler binds the name and calls it in its handle" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    try std.testing.expectEqual(@as(u32, 0), try test_worker_uses_zig(
        \\const t = @import("../prelude.zig");
        \\const worker = t.worker;
        \\
        \\// [handle] .create_order
        \\pub fn handle(ctx: Context, db: anytype) t.ExecuteResult {
        \\    // worker is not code here, and "worker" is not either.
        \\    _ = db;
        \\    worker.charge_payment(ctx.prefetched.order.id, .{ .amount = 5 });
        \\    return .{ .status = .ok };
        \\}
    , &report));
    try std.testing.expectEqualStrings("", report.items);
}

test "worker uses: in a Zig file too, only a handle dispatches, and only by that name" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    try std.testing.expectEqual(@as(u32, 4), try test_worker_uses_zig(
        \\const t = @import("../prelude.zig");
        \\const worker = t.worker;
        \\const other = t.worker;
        \\
        \\fn charge(id: u128) void {
        \\    worker.charge_payment(id, .{});
        \\}
        \\
        \\// [handle] .create_order
        \\pub fn handle(ctx: Context, db: anytype) t.ExecuteResult {
        \\    _ = db;
        \\    charge(ctx.prefetched.order.id);
        \\    const w = worker;
        \\    t.worker.charge_payment(1, .{});
        \\    return .{ .status = .ok };
        \\}
    , &report));
    try std.testing.expect(std.mem.indexOf(u8, report.items, "file.zig:3:") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.items, "file.zig:6:") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.items, "file.zig:13:") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.items, "file.zig:14:") != null);
}

// --- scan_file_content tests ---

fn test_scan(content: []const u8) !struct { annotations: std.ArrayList(Annotation), errors: u32 } {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    const errors = try scan_file_content(
        std.testing.allocator,
        content,
        "//",
        "test.zig",
        &annotations,
    );
    return .{ .annotations = annotations, .errors = errors };
}

fn free_test_scan(result: *std.ArrayList(Annotation)) void {
    for (result.items) |ann| {
        std.testing.allocator.free(ann.operation);
        std.testing.allocator.free(ann.file);
        if (ann.route_match) |rm| rm.deinit(std.testing.allocator);
    }
    result.deinit();
}

test "scan: annotation followed by code" {
    var result = try test_scan("// [route] .create_product\npub fn route() void {}\n");
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expectEqual(Phase.translate, result.annotations.items[0].phase);
    try std.testing.expect(result.annotations.items[0].has_body);
}

test "scan: bodyless handle followed by next annotation" {
    var result = try test_scan(
        \\// [handle] .get_product
        \\// [render] .get_product
        \\pub fn render() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 2), result.annotations.items.len);
    // First: handle, bodyless.
    try std.testing.expectEqual(Phase.execute, result.annotations.items[0].phase);
    try std.testing.expect(!result.annotations.items[0].has_body);
    // Second: render, with body.
    try std.testing.expectEqual(Phase.render, result.annotations.items[1].phase);
    try std.testing.expect(result.annotations.items[1].has_body);
}

test "scan: bodyless handle at EOF" {
    var result = try test_scan("// [handle] .get_product\n");
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expectEqual(Phase.execute, result.annotations.items[0].phase);
    try std.testing.expect(!result.annotations.items[0].has_body);
}

test "scan: non-handle without body followed by annotation is error" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// [prefetch] .get_product
        \\pub fn prefetch() void {}
    );
    defer free_test_scan(&result.annotations);

    // Route without body is an error, prefetch with body succeeds.
    try std.testing.expectEqual(@as(u32, 1), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expectEqual(Phase.prefetch, result.annotations.items[0].phase);
}

test "scan: all 4 phases with bodyless handle" {
    var result = try test_scan(
        \\// [route] .get_product
        \\pub fn route() void {}
        \\
        \\// [prefetch] .get_product
        \\pub fn prefetch() void {}
        \\
        \\// [handle] .get_product
        \\
        \\// [render] .get_product
        \\pub fn render() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 4), result.annotations.items.len);
    try std.testing.expectEqual(Phase.translate, result.annotations.items[0].phase);
    try std.testing.expect(result.annotations.items[0].has_body);
    try std.testing.expectEqual(Phase.prefetch, result.annotations.items[1].phase);
    try std.testing.expect(result.annotations.items[1].has_body);
    try std.testing.expectEqual(Phase.execute, result.annotations.items[2].phase);
    try std.testing.expect(!result.annotations.items[2].has_body);
    try std.testing.expectEqual(Phase.render, result.annotations.items[3].phase);
    try std.testing.expect(result.annotations.items[3].has_body);
}

test "scan: handle with body is mutation" {
    var result = try test_scan(
        \\// [handle] .create_product
        \\pub fn handle() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expect(result.annotations.items[0].has_body);
}

// --- Status extraction tests ---

test "status: extracts HandleResult literal patterns" {
    const content =
        \\// [handle] .get_product
        \\pub fn handle(ctx: Context, db: anytype) HandleResult {
        \\    _ = db;
        \\    if (ctx.prefetched.product == null)
        \\        return .{ .status = .not_found };
        \\    return .{};
        \\}
    ;
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
}

test "status: deduplicates same status" {
    const content =
        \\// [handle] .get_product
        \\pub fn handle(ctx: Context, db: anytype) HandleResult {
        \\    _ = db;
        \\    if (ctx.prefetched.product == null)
        \\        return .{ .status = .not_found };
        \\    if (!ctx.prefetched.product.?.active)
        \\        return .{ .status = .not_found };
        \\    return .{};
        \\}
    ;
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss.len);
}

test "status: always includes ok" {
    const content =
        \\// [handle] .cancel_order
        \\pub fn handle(ctx: Context, db: anytype) HandleResult {
        \\    _ = ctx; _ = db;
        \\    return .{ .status = .not_found };
        \\}
    ;
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
}

test "status: multiple distinct statuses" {
    const content =
        \\// [handle] .create_order
        \\pub fn handle(ctx: Context, db: anytype) HandleResult {
        \\    if (missing) return .{ .status = .not_found };
        \\    if (low) return .{ .status = .insufficient_inventory };
        \\    db.execute(sql.products.update, .{ params });
        \\    return .{};
        \\}
    ;
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expectEqual(@as(u8, 3), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
    try std.testing.expect(has_name(&ss, "insufficient_inventory"));
}

test "status: session_action variant still extracts ok" {
    const content =
        \\// [handle] .logout
        \\pub fn handle(ctx: Context, db: anytype) HandleResult {
        \\    _ = ctx; _ = db;
        \\    return .{ .session_action = .clear };
        \\}
    ;
    // .session_action = .clear doesn't match status patterns, but ok is always added.
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expectEqual(@as(u8, 1), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
}

test "status: TypeScript pattern" {
    const content =
        \\// [handle] .get_product
        \\export function handle(ctx) {
        \\    if (!ctx.prefetched.product)
        \\        return { status: "not_found", writes: [] };
        \\    return { status: "ok", writes: [] };
        \\}
    ;
    const ss = extract_statuses_from_handle(content, 1, ts_status_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
}

test "status: no body (no brace) still returns ok" {
    const content = "// [handle] .get_product\n";
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expectEqual(@as(u8, 1), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
}

test "status: StatusSet deduplication" {
    var ss = StatusSet{};
    ss.add("ok");
    ss.add("not_found");
    ss.add("ok"); // duplicate
    ss.add("not_found"); // duplicate
    try std.testing.expectEqual(@as(u8, 2), ss.len);
}

// --- Render extraction tests ---

test "render: extracts Zig switch arms" {
    const content =
        \\// [render] .get_product
        \\pub fn render(ctx: Context) []const u8 {
        \\    return switch (ctx.status) {
        \\        .ok => render_product(ctx),
        \\        .not_found => "<div>Not found</div>",
        \\    };
        \\}
    ;
    const ss = extract_statuses_from_body(content, 1, zig_adapter.render_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
}

test "render: extracts TS case statements" {
    const content =
        \\// [render] .get_product
        \\export function render(ctx) {
        \\    switch (ctx.status) {
        \\        case "ok": return renderProduct(ctx);
        \\        case "not_found": return "<div>Not found</div>";
        \\    }
        \\}
    ;
    const ss = extract_statuses_from_body(content, 1, ts_adapter.render_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
}

test "render: suffix rejects non-switch-arm dots" {
    const content =
        \\// [render] .get_product
        \\pub fn render(ctx: Context) []const u8 {
        \\    const product = ctx.prefetched.product;
        \\    return switch (ctx.status) {
        \\        .ok => render_product(ctx),
        \\    };
        \\}
    ;
    const ss = extract_statuses_from_body(content, 1, zig_adapter.render_patterns);
    // .product and .prefetched should NOT be extracted — no "=>" suffix.
    // Only .ok should match.
    try std.testing.expectEqual(@as(u8, 1), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
}

// --- Integration test: scanner vs real handlers ---
//
// Reads every handler file from disk, extracts handle statuses using the
// scanner's patterns, and verifies they match the declared Status enum.
// Catches pattern regressions that unit tests with synthetic content miss.

test "integration: extracted handle statuses match declared Status enum" {
    const allocator = std.testing.allocator;

    // Read handler directory.
    var dir = try std.fs.cwd().openDir("examples/ecommerce-zig/handlers", .{ .iterate = true });
    defer dir.close();

    var walker = try dir.walk(allocator);
    defer walker.deinit();

    var checked: u32 = 0;

    while (try walker.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;

        const content = try dir.readFileAlloc(allocator, entry.path, 1024 * 1024);
        defer allocator.free(content);

        // Find the [handle] annotation line.
        var handle_line: ?u32 = null;
        var line_num: u32 = 0;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            line_num += 1;
            if (parse_annotation(line, "//")) |ann| {
                if (ann.phase == .execute) handle_line = line_num;
            }
        }
        const start_line = handle_line orelse continue;

        // Extract statuses from handle body.
        const extracted = extract_statuses_from_handle(
            content,
            start_line,
            zig_adapter.handle_patterns,
        );

        // Parse declared Status enum from "pub const Status = enum { ... };".
        var declared = StatusSet{};
        var decl_lines = std.mem.splitScalar(u8, content, '\n');
        while (decl_lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (std.mem.startsWith(u8, trimmed, "pub const Status = enum {")) {
                // Extract variants from "pub const Status = enum { ok, not_found };"
                const start = std.mem.indexOf(u8, trimmed, "{").? + 1;
                const end = std.mem.indexOf(u8, trimmed, "}").?;
                var variants = std.mem.splitScalar(u8, trimmed[start..end], ',');
                while (variants.next()) |v| {
                    const name = std.mem.trim(u8, v, " \t");
                    if (name.len > 0) declared.add(name);
                }
                break;
            }
        }

        // declared must have at least ok.
        assert(declared.len >= 1);
        assert(has_name(&declared, "ok"));

        // Every declared status must be in the extracted set.
        for (declared.slice()) |status| {
            if (!has_name(&extracted, status)) {
                std.debug.panic(
                    "handler {s}: declared status '{s}' not found by scanner extraction",
                    .{ entry.basename, status },
                );
            }
        }

        // Every extracted status must be in the declared set.
        for (extracted.slice()) |status| {
            if (!has_name(&declared, status)) {
                std.debug.panic(
                    "handler {s}: scanner extracted '{s}' but it's not in declared Status enum",
                    .{ entry.basename, status },
                );
            }
        }

        // route_method/route_pattern constants removed — annotations are the
        // single source of truth. Cross-validation no longer needed.

        checked += 1;
    }

    // Must have checked all 24 handlers.
    try std.testing.expectEqual(@as(u32, 24), checked);
}

test "render: Zig multi-status with other switches" {
    const content =
        \\// [render] .complete_order
        \\pub fn render(ctx: Context, db: anytype) []const u8 {
        \\    switch (ctx.status) {
        \\        .not_found => return "<div>Not found</div>",
        \\        .ok => {},
        \\    }
        \\    pos += h.raw(buf[pos..], switch (order.status) {
        \\        .pending => "Pending",
        \\        .confirmed => "Confirmed",
        \\        .failed => "Failed",
        \\        .cancelled => "Cancelled",
        \\    });
        \\    return buf[0..pos];
        \\}
    ;
    const ss = extract_statuses_from_body(content, 1, zig_adapter.render_patterns);
    // Picks up all switch arms: ok, not_found, pending, confirmed, failed, cancelled.
    // The exhaustiveness check only looks for handle statuses in this set,
    // so extra statuses from other switches are harmless.
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
    try std.testing.expect(has_name(&ss, "pending"));
}

// =====================================================================
// SQL validation tests
// =====================================================================

test "sql: SqlStringIterator extracts SQL from TS prefetch" {
    const content =
        \\export function prefetch(msg) {
        \\  return {
        \\    product: { sql: "SELECT id, name FROM products WHERE id = ?1", params: [msg.id], mode: "one" },
        \\  };
        \\}
    ;
    var iter = SqlStringIterator.init(content, 1, '"');
    const sql1 = iter.next();
    try std.testing.expect(sql1 != null);
    try std.testing.expect(sql_starts_with_select(sql1.?));
    try std.testing.expect(iter.next() == null); // "one" is not SQL
}

test "sql: SqlStringIterator extracts SQL from TS handle" {
    const content =
        \\export function handle(ctx, db) {
        \\  db.execute("INSERT INTO products VALUES (?1, ?2)", [ctx.id, ctx.name]);
        \\  return "ok";
        \\}
    ;
    var iter = SqlStringIterator.init(content, 1, '"');
    const sql1 = iter.next();
    try std.testing.expect(sql1 != null);
    try std.testing.expect(sql_starts_with_write(sql1.?));
    try std.testing.expect(iter.next() == null); // "ok" is not SQL
}

test "sql: SqlStringIterator skips non-SQL strings" {
    const content =
        \\export function render(ctx) {
        \\  if (ctx.status === "ok") return "<div>Done</div>";
        \\  return "<div>Error</div>";
        \\}
    ;
    var iter = SqlStringIterator.init(content, 1, '"');
    // "ok", "<div>Done</div>", "<div>Error</div>" — none are SQL.
    try std.testing.expect(iter.next() == null);
}

test "sql: SqlStringIterator scoped to function body" {
    // Two functions — SQL in the second must not be found when scanning the first.
    const content =
        \\export function prefetch(msg) {
        \\  return { x: { sql: "SELECT 1", params: [], mode: "one" } };
        \\}
        \\export function handle(ctx, db) {
        \\  db.execute("INSERT INTO t VALUES (?1)", [1]);
        \\  return "ok";
        \\}
    ;
    // Scan from line 1 (prefetch) — should only find SELECT.
    var iter1 = SqlStringIterator.init(content, 1, '"');
    const sql1 = iter1.next();
    try std.testing.expect(sql1 != null);
    try std.testing.expect(sql_starts_with_select(sql1.?));
    try std.testing.expect(iter1.next() == null); // INSERT is in the next function

    // Scan from line 4 (handle) — should only find INSERT.
    var iter2 = SqlStringIterator.init(content, 4, '"');
    const sql2 = iter2.next();
    try std.testing.expect(sql2 != null);
    try std.testing.expect(sql_starts_with_write(sql2.?));
    try std.testing.expect(iter2.next() == null);
}

test "sql: sql_starts_with_select case insensitive" {
    try std.testing.expect(sql_starts_with_select("SELECT id FROM t"));
    try std.testing.expect(sql_starts_with_select("select id FROM t"));
    try std.testing.expect(sql_starts_with_select("  SELECT id FROM t"));
    try std.testing.expect(!sql_starts_with_select("INSERT INTO t VALUES (1)"));
    try std.testing.expect(!sql_starts_with_select("DELETE FROM t"));
    try std.testing.expect(!sql_starts_with_select(""));
}

test "sql: sql_starts_with_write" {
    try std.testing.expect(sql_starts_with_write("INSERT INTO t VALUES (1)"));
    try std.testing.expect(sql_starts_with_write("UPDATE t SET x = 1"));
    try std.testing.expect(sql_starts_with_write("DELETE FROM t WHERE id = 1"));
    try std.testing.expect(sql_starts_with_write("  insert into t values (1)"));
    try std.testing.expect(!sql_starts_with_write("SELECT id FROM t"));
    try std.testing.expect(!sql_starts_with_write(""));
}

test "sql: body_references_sql detects execute calls" {
    try std.testing.expect(body_references_sql("db.execute(sql, params)", .execute));
    // not db.execute
    try std.testing.expect(!body_references_sql("self.execute(callback)", .execute));
    try std.testing.expect(!body_references_sql("return \"ok\"", .execute));
    try std.testing.expect(body_references_sql("{ sql: variable }", .prefetch));
    try std.testing.expect(!body_references_sql("return {}", .prefetch));
}

test "sql: braces inside strings don't break body scoping" {
    const content =
        \\export function prefetch(msg) {
        \\  return { x: { sql: "SELECT json_col FROM t WHERE data = '{}'", params: [], mode: "one" } };
        \\}
        \\export function handle(ctx, db) {
        \\  db.execute("INSERT INTO t VALUES (?1)", [1]);
        \\  return "ok";
        \\}
    ;
    // Prefetch body should contain the SELECT but not the INSERT.
    var iter = SqlStringIterator.init(content, 1, '"');
    const sql1 = iter.next();
    try std.testing.expect(sql1 != null);
    try std.testing.expect(sql_starts_with_select(sql1.?));
    try std.testing.expect(iter.next() == null); // INSERT is in handle, not prefetch
}

test "sql: Zig handle with comptime SQL constant" {
    // Zig handlers use db.execute(t.sql.products.insert, ...) — no string literal.
    const content =
        \\pub fn handle(ctx: Context, db: anytype) t.HandleResult {
        \\    db.execute(t.sql.products.insert, .{ entity.id, entity.name });
        \\    return .{};
        \\}
    ;
    var iter = SqlStringIterator.init(content, 1, '"');
    // No SQL string literals found.
    try std.testing.expect(iter.next() == null);
    // But body references execute.
    const body = SqlStringIterator.init(content, 1, '"').body;
    try std.testing.expect(body_references_sql(body, .execute));
}

// --- Operation registry ---

fn test_registry_parse(content: []const u8) !std.ArrayList(OperationEntry) {
    var registry = std.ArrayList(OperationEntry).init(std.testing.allocator);
    errdefer registry.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try registry_parse(
        arena.allocator(),
        "operations.json",
        content,
        &registry,
        std.io.null_writer,
    );
    // Names live in the arena: keep only what the callers compare.
    for (registry.items) |*entry| entry.name = "";
    return registry;
}

test "registry: a valid file is read, sorted by value" {
    var registry = try test_registry_parse(
        \\{ "list_items": 2, "root": 0, "create_item": 7 }
    );
    defer registry.deinit();

    try std.testing.expectEqual(@as(usize, 3), registry.items.len);
    try std.testing.expectEqual(@as(OperationValue, 0), registry.items[0].value);
    try std.testing.expectEqual(@as(OperationValue, 2), registry.items[1].value);
    try std.testing.expectEqual(@as(OperationValue, 7), registry.items[2].value);
}

test "registry: a file that cannot be trusted is an error, never an empty registry" {
    const invalid = [_][]const u8{
        "", // empty file
        "{ \"root\": 0, ", // truncated
        "[0, 1]", // not an object
        "{ \"root\": 0, \"a\": \"1\" }", // value not an integer
        "{ \"root\": 0, \"a\": 65536 }", // value does not fit
        "{ \"root\": 0, \"a\": -1 }",
        "{ \"root\": 0, \"a\": 1, \"b\": 1 }", // one value, two names
        "{ \"root\": 0, \"a\": 1, \"a\": 2 }", // one name, two values
        "{ \"a\": 1 }", // no root
        "{ \"root\": 1 }", // root is not 0
        "{ \"a\": 0, \"root\": 1 }", // 0 is not root
        "{ \"root\": 0, \"Create-Item\": 1 }", // not an operation name
        "{ \"root\": 0, \"\": 1 }",
    };
    for (invalid) |content| {
        try std.testing.expectError(error.RegistryInvalid, test_registry_parse(content));
    }
}

fn test_annotation(phase: Phase, operation: []const u8) Annotation {
    return .{ .phase = phase, .operation = operation, .file = "t.ts", .line = 1, .has_body = true };
}

fn test_registry_assign(
    registry: *std.ArrayList(OperationEntry),
    annotations: []const Annotation,
) !u32 {
    return registry_assign(
        registry.allocator,
        registry,
        annotations,
        std.io.null_writer,
        std.io.null_writer,
    );
}

test "registry: new operations are numbered by name, not by scan order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const forward = [_]Annotation{
        test_annotation(.translate, "list_items"),
        test_annotation(.execute, "list_items"),
        test_annotation(.execute, "create_item"),
        test_annotation(.execute, "archive_item"),
    };
    const backward = [_]Annotation{
        test_annotation(.execute, "archive_item"),
        test_annotation(.execute, "create_item"),
        test_annotation(.execute, "list_items"),
    };
    for ([_][]const Annotation{ &forward, &backward }) |annotations| {
        var registry = std.ArrayList(OperationEntry).init(arena.allocator());
        try std.testing.expectEqual(@as(u32, 4), try test_registry_assign(&registry, annotations));
        try std.testing.expectEqualStrings("root", registry.items[0].name);
        try std.testing.expectEqualStrings("archive_item", registry.items[1].name);
        try std.testing.expectEqualStrings("create_item", registry.items[2].name);
        try std.testing.expectEqualStrings("list_items", registry.items[3].name);
        for (registry.items, 0..) |entry, index| {
            try std.testing.expectEqual(@as(OperationValue, @intCast(index)), entry.value);
        }
    }
}

test "registry: existing numbers are kept and a freed number is never reused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Value 1 was given out once and its operation is gone from the
    // file's point of view: there is a gap. `gone` has no handler.
    var registry = std.ArrayList(OperationEntry).init(arena.allocator());
    try registry.appendSlice(&.{
        .{ .name = "root", .value = 0 },
        .{ .name = "list_items", .value = 2 },
        .{ .name = "gone", .value = 5 },
    });
    const annotations = [_]Annotation{
        test_annotation(.execute, "list_items"),
        test_annotation(.execute, "create_item"),
    };
    try std.testing.expectEqual(@as(u32, 1), try test_registry_assign(&registry, &annotations));
    try std.testing.expectEqual(@as(usize, 4), registry.items.len);
    try std.testing.expectEqualStrings("list_items", registry.items[1].name);
    try std.testing.expectEqual(@as(OperationValue, 2), registry.items[1].value);
    try std.testing.expectEqualStrings("gone", registry.items[2].name);
    try std.testing.expectEqualStrings("create_item", registry.items[3].name);
    try std.testing.expectEqual(@as(OperationValue, 6), registry.items[3].value);

    // A second scan of the same handlers changes nothing.
    try std.testing.expectEqual(@as(u32, 0), try test_registry_assign(&registry, &annotations));
    try std.testing.expectEqual(@as(usize, 4), registry.items.len);
}

test "registry: an operation past the last number is an error, not a wrapped number" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var registry = std.ArrayList(OperationEntry).init(arena.allocator());
    try registry.appendSlice(&.{
        .{ .name = "root", .value = 0 },
        .{ .name = "last", .value = registry_value_max },
    });
    const annotations = [_]Annotation{test_annotation(.execute, "one_more")};
    try std.testing.expectError(
        error.RegistryFull,
        test_registry_assign(&registry, &annotations),
    );
    try std.testing.expectEqual(@as(usize, 2), registry.items.len);

    const bad_name = [_]Annotation{test_annotation(.execute, "Bad-Name")};
    registry.items[1].value = 1;
    try std.testing.expectError(
        error.RegistryInvalid,
        test_registry_assign(&registry, &bad_name),
    );
}

// --- Which operations write ---

fn test_handle_may_write(content: []const u8, line_comment: []const u8) bool {
    const body = SqlStringIterator.init(content, 1, '`').body;
    assert(body.len > 0);
    return handle_may_write(body, line_comment);
}

test "handle_may_write: a body that names neither db nor worker is a read" {
    try std.testing.expect(!test_handle_may_write(
        \\export function handle(_ctx: HandleContext): string {
        \\  return "ok";
        \\}
    , "//"));
    // Zig handlers take db and discard it.
    try std.testing.expect(!test_handle_may_write(
        \\pub fn handle(ctx: Context, db: anytype) t.HandleResult {
        \\    _ = db;
        \\    if (ctx.prefetched.product == null) return .{ .status = .not_found };
        \\    return .{};
        \\}
    , "//"));
    // Only in a comment, only in a string, only as part of a longer name.
    try std.testing.expect(!test_handle_may_write(
        \\function handle(ctx) {
        \\  // db.execute("DELETE FROM items") was here; worker too
        \\  const dbname = "db"; const coworker = `worker`;
        \\  return dbname + coworker;
        \\}
    , "//"));
}

test "handle_may_write: naming db or worker is a write" {
    try std.testing.expect(test_handle_may_write(
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  db.execute("INSERT INTO items (id) VALUES (?1)", ctx.id);
        \\  return "ok";
        \\}
    , "//"));
    // Passed to a helper: the scanner cannot see what the helper does.
    try std.testing.expect(test_handle_may_write(
        "function handle(ctx, db) { save(db, ctx); return \"ok\"; }",
        "//",
    ));
    // Dispatch only, no SQL.
    try std.testing.expect(test_handle_may_write(
        "function handle(ctx, db, worker) { worker.send_email(ctx.id, {}); return \"ok\"; }",
        "//",
    ));
    // An assignment that is not a discard.
    try std.testing.expect(test_handle_may_write(
        "pub fn handle(ctx: Context, db: anytype) R { const w = db; return run(w, ctx); }",
        "//",
    ));
    try std.testing.expect(test_handle_may_write(
        "pub fn handle(ctx: Context, db: anytype) R { value_ = db; return .{}; }",
        "//",
    ));
}

test "registry_derive_mutations: root, body-less, worker and unscanned operations" {
    var registry = [_]OperationEntry{
        .{ .name = "root", .value = 0 },
        .{ .name = "list_items", .value = 1 },
        .{ .name = "create_item", .value = 2 },
        .{ .name = "page", .value = 3 },
        .{ .name = "send_email", .value = 4 },
        .{ .name = "gone", .value = 5 },
    };
    const files = [_]FileRecord{
        .{ .path = "list.ts", .content = "function handle(_ctx) { return \"ok\"; }" },
        .{ .path = "create.ts", .content = "function handle(ctx, db) { db.execute(\"X\"); }" },
        // A worker completion that happens not to write.
        .{ .path = "email.ts", .content = "function handle(ctx) { return ctx.worker_failed; }" },
    };
    var annotations = [_]Annotation{
        test_annotation(.execute, "list_items"),
        test_annotation(.execute, "create_item"),
        test_annotation(.execute, "page"),
        test_annotation(.worker, "send_email"),
        test_annotation(.execute, "send_email"),
    };
    annotations[0].file = "list.ts";
    annotations[1].file = "create.ts";
    annotations[2].has_body = false;
    annotations[3].file = "email.ts";
    annotations[4].file = "email.ts";

    registry_derive_mutations(&registry, &annotations, &files);
    try std.testing.expect(!registry[0].mutation); // root
    try std.testing.expect(!registry[1].mutation); // cannot write
    try std.testing.expect(registry[2].mutation); // writes
    try std.testing.expect(!registry[3].mutation); // [handle] with no body
    try std.testing.expect(registry[4].mutation); // worker completion
    try std.testing.expect(registry[5].mutation); // no handler scanned

    // A worker is an operation with a [worker] phase in this scan. One
    // with no handler scanned is not known to be one.
    for (registry, 0..) |entry, index| {
        try std.testing.expectEqual(index == 4, entry.worker);
    }
}

test "handler imports: native handlers only, in registry order, paths from the output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const registry = [_]OperationEntry{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "get_item", .value = 1 },
        .{ .name = "send_email", .value = 2, .worker = true },
        .{ .name = "create_item", .value = 3 },
        .{ .name = "gone", .value = 4 },
    };
    var annotations = [_]Annotation{
        // Scan order is not registry order.
        test_annotation(.execute, "create_item"),
        test_annotation(.translate, "get_item"),
        test_annotation(.execute, "get_item"),
        test_annotation(.execute, "send_email"),
    };
    // A doubled separator, as a directory argument with a trailing
    // slash gives.
    annotations[0].file = "src/handlers//create_item.zig";
    annotations[1].file = "src/handlers/get_item.zig";
    annotations[2].file = "src/handlers/get_item.zig";
    annotations[3].file = "src/handlers/send_email.ts";

    const imports = try handler_imports_collect(arena, &annotations, &registry, "src/generated");
    try std.testing.expectEqual(@as(usize, 2), imports.len);
    try std.testing.expectEqualStrings("get_item", imports[0].operation);
    try std.testing.expectEqualStrings("../handlers/get_item.zig", imports[0].import_path);
    try std.testing.expectEqualStrings("create_item", imports[1].operation);
    try std.testing.expectEqualStrings("../handlers/create_item.zig", imports[1].import_path);

    var buf: [1024]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try emit_handler_imports(stream.writer(), imports);
    // (Spelled in pieces: tidy reads an import written out in full,
    // even in a string, as a file this one depends on.)
    const import = "@" ++ "import";
    try std.testing.expect(std.mem.endsWith(
        u8,
        stream.getWritten(),
        "pub const handler_imports = struct {\n" ++
            "    pub const get_item = " ++ import ++ "(\"../handlers/get_item.zig\");\n" ++
            "    pub const create_item = " ++ import ++ "(\"../handlers/create_item.zig\");\n" ++
            "};\n",
    ));

    // A project with no native handlers: an empty table, which
    // compiles, and every operation runs in the sidecar.
    stream.reset();
    try emit_handler_imports(stream.writer(), &.{});
    try std.testing.expect(std.mem.endsWith(
        u8,
        stream.getWritten(),
        "pub const handler_imports = struct {};\n",
    ));
}

test "emit_is_worker: one arm per answer, and no empty arm" {
    var buf: [1024]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try emit_is_worker(stream.writer(), &.{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "create_item", .value = 1 },
        .{ .name = "send_email", .value = 2, .worker = true },
    });
    try std.testing.expectEqualStrings(
        \\    /// The operation completes a worker dispatch: it has a [worker]
        \\    /// phase, and no route. A request never runs it. An operation
        \\    /// with no handler in the scan is not known to be one.
        \\    pub fn is_worker(op: Operation) bool {
        \\        return switch (op) {
        \\            .send_email,
        \\            => true,
        \\            .root,
        \\            .create_item,
        \\            => false,
        \\        };
        \\    }
        \\
    , stream.getWritten());

    // A project with no workers: a `=> true` arm with nothing before it
    // would not compile.
    stream.reset();
    try emit_is_worker(stream.writer(), &.{.{ .name = "root", .value = 0, .mutation = false }});
    try std.testing.expect(std.mem.indexOf(u8, stream.getWritten(), "=> true") == null);
    try std.testing.expect(std.mem.indexOf(u8, stream.getWritten(), "=> false") != null);
}

test "worker_phase_misplaced: a worker has no route and no prefetch" {
    const annotations = [_]Annotation{
        test_annotation(.worker, "send_email"),
        test_annotation(.execute, "send_email"),
        test_annotation(.render, "send_email"),
        test_annotation(.translate, "send_email"),
        test_annotation(.prefetch, "send_email"),
        test_annotation(.translate, "create_item"),
        test_annotation(.prefetch, "create_item"),
    };
    const expected = [_]bool{ false, false, false, true, true, false, false };
    for (annotations, expected) |ann, misplaced| {
        try std.testing.expectEqual(misplaced, worker_phase_misplaced(&annotations, ann));
    }
}

// --- Status list ---

test "ts handle: a status returned as a bare string is extracted" {
    const content =
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  if (ctx.worker_failed) return "failed";
        \\  if (!ctx.prefetched.item) return { status: "not_found" };
        \\  db.execute("DELETE FROM items WHERE id = ?1", ctx.id);
        \\  return "archived";
        \\}
    ;
    const statuses = extract_statuses_from_handle(content, 1, ts_adapter.handle_patterns);
    // `ok` is always present: every handler can return it.
    try std.testing.expectEqual(@as(u8, 4), statuses.len);
    try std.testing.expect(has_name(&statuses, "ok"));
    try std.testing.expect(has_name(&statuses, "failed"));
    try std.testing.expect(has_name(&statuses, "not_found"));
    try std.testing.expect(has_name(&statuses, "archived"));
}

test "statuses_collect: framework statuses first, the rest by name, each once" {
    var a = StatusSet{};
    a.add("ok");
    a.add("not_found");
    var b = StatusSet{};
    b.add("archived");
    b.add("not_found");
    b.add("storage_error");
    const op_statuses = [_]OperationStatuses{
        .{ .operation = "get_item", .statuses = a },
        .{ .operation = "archive_item", .statuses = b },
    };
    var statuses = try statuses_collect(std.testing.allocator, &op_statuses, std.io.null_writer);
    defer statuses.deinit();

    const expected = [_][]const u8{ "ok", "storage_error", "archived", "not_found" };
    try std.testing.expectEqual(expected.len, statuses.items.len);
    for (expected, statuses.items) |name_expected, name| {
        try std.testing.expectEqualStrings(name_expected, name);
    }

    // No handlers at all: the framework's statuses still exist.
    var none = try statuses_collect(std.testing.allocator, &.{}, std.io.null_writer);
    defer none.deinit();

    try std.testing.expectEqual(statuses_framework.len, none.items.len);
}

test "statuses_collect: a status that cannot be an enum field is an error" {
    var a = StatusSet{};
    a.add("Not Found");
    const op_statuses = [_]OperationStatuses{.{ .operation = "get_item", .statuses = a }};
    try std.testing.expectError(
        error.StatusInvalid,
        statuses_collect(std.testing.allocator, &op_statuses, std.io.null_writer),
    );
}

// --- Route table ---

test "routes: a TypeScript handler's route is in the table, with no handler module" {
    var list_items = test_annotation(.translate, "list_items");
    list_items.file = "src/list_items.ts";
    list_items.route_match = .{
        .method = .get,
        .pattern = "/items",
        .query_params = .{},
        .line = 1,
    };
    var get_item = test_annotation(.translate, "get_item");
    get_item.file = "src/handlers/get_item.zig";
    get_item.route_match = .{
        .method = .get,
        .pattern = "/items/:id",
        .query_params = .{},
        .line = 1,
    };

    var text = std.ArrayList(u8).init(std.testing.allocator);
    defer text.deinit();

    try emit_routes_section(std.testing.allocator, text.writer(), &.{ list_items, get_item });

    const expect = std.testing.expect;
    // Both languages, most specific pattern first.
    const zig_route = std.mem.indexOf(u8, text.items, ".operation = .get_item, .method = .get, " ++
        ".pattern = \"/items/:id\", .query_params = &.{} },") orelse return error.RouteMissing;
    const ts_route = std.mem.indexOf(u8, text.items, ".operation = .list_items, .method = .get, " ++
        ".pattern = \"/items\", .query_params = &.{} },") orelse return error.RouteMissing;
    try expect(zig_route < ts_route);
    // A route names no source file: the table is the same shape for
    // every language.
    try expect(std.mem.indexOf(u8, text.items, "@import(\"../handlers") == null);
    try expect(std.mem.indexOf(u8, text.items, ".handler =") == null);
    try expect(std.mem.indexOf(u8, text.items, "handler: type") == null);
    // And no framework type by name: the framework hands `Route` in.
    try expect(std.mem.indexOf(u8, text.items, "http") == null);

    // A project with no routes still compiles.
    text.clearRetainingCapacity();
    try emit_routes_section(std.testing.allocator, text.writer(), &.{});
    try expect(std.mem.endsWith(u8, text.items, "    return &.{};\n}\n"));
}

test "manifest: a sidecar operation's queries list each parameter's source" {
    // The sidecar reads this list to work out the parameters `route`'s
    // result calls for, and compares them with what the server used.
    const queries = [_]PrefetchQuery{
        .{
            .sql = "SELECT 1",
            .mode = .query,
            .params = &.{
                .{ .source = .id, .field = "", .int_val = 0 },
                .{ .source = .literal_int, .field = "", .int_val = 50 },
            },
            .key = "a",
        },
        .{
            .sql = "SELECT 2",
            .mode = .query_all,
            .params = &.{
                .{ .source = .body_field, .field = "target_id", .int_val = 0 },
                .{
                    .source = .body_json_array,
                    .field = "items",
                    .subfield = "product_id",
                    .int_val = 0,
                },
            },
            .key = "b",
        },
    };
    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();

    try emit_manifest_queries(buf.writer(), &queries);
    try std.testing.expectEqualStrings(
        ", \"queries\": [" ++
            "{ \"params\": [{ \"source\": \"id\" }, " ++
            "{ \"source\": \"literal_int\", \"value\": 50 }] }, " ++
            "{ \"params\": [{ \"source\": \"body_field\", \"field\": \"target_id\" }, " ++
            "{ \"source\": \"body_json_array\", \"field\": \"items\", " ++
            "\"subfield\": \"product_id\" }] }]",
        buf.items,
    );

    // No queries is still a list: the operation takes one round trip,
    // and the server sends a count of zero.
    buf.clearRetainingCapacity();
    try emit_manifest_queries(buf.writer(), &.{});
    try std.testing.expectEqualStrings(", \"queries\": []", buf.items);
}

test "prefetch_plan: a query with no SQL literal is two trips, not no queries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const hints: [max_annotation_param_hints]?ParamHint = .{null} ** max_annotation_param_hints;

    // The SQL is a template literal: no string literal to extract.
    const templated =
        \\{
        \\  const ids = msg.body.items.map(it => it.product_id);
        \\  return { products: db.queryAll(`SELECT id FROM products WHERE id IN (${ids})`, ...ids) };
        \\}
    ;
    const plan_templated =
        prefetch_plan(arena.allocator(), templated, false, '"', false, hints, 0);
    try std.testing.expect(plan_templated == .two_trips);

    // Asks for nothing: one trip, no queries.
    const nothing = "{ return {}; }";
    const plan_nothing = prefetch_plan(arena.allocator(), nothing, false, '"', false, hints, 0);
    try std.testing.expectEqual(@as(usize, 0), plan_nothing.one_trip.len);

    // A literal with parameters the scanner knows: one trip.
    const literal =
        \\{
        \\  const product = db.query("SELECT id FROM products WHERE id = ?1", msg.id);
        \\  return { product };
        \\}
    ;
    const plan_literal = prefetch_plan(arena.allocator(), literal, false, '"', true, hints, 0);
    try std.testing.expectEqual(@as(usize, 1), plan_literal.one_trip.len);
    try std.testing.expect(plan_literal.one_trip[0].params[0].source == .id);

    // A literal with a parameter it does not know: two trips.
    const computed =
        \\{
        \\  const rows = db.queryAll("SELECT id FROM products WHERE name LIKE ?1", q);
        \\  return { rows };
        \\}
    ;
    try std.testing.expect(prefetch_plan(arena.allocator(), computed, false, '"', true, hints, 0) ==
        .two_trips);

    // An arrow that is the object it returns: the same, one trip.
    const arrow = " product: db.query(\"SELECT id FROM products WHERE id = ?1\", msg.id) }";
    const plan_arrow = prefetch_plan(arena.allocator(), arrow, true, '"', true, hints, 0);
    try std.testing.expectEqual(@as(usize, 1), plan_arrow.one_trip.len);
    try std.testing.expectEqualStrings("product", plan_arrow.one_trip[0].key);
    try std.testing.expect(plan_arrow.one_trip[0].params[0].source == .id);
}

// --- Following `route` ---

fn test_route_trace(arena: std.mem.Allocator, body: []const u8, pattern: []const u8) RouteTrace {
    return route_trace_ts(arena, body, "req", pattern_path_params(arena, pattern));
}

test "route trace: the shapes the example app's routes take" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const expectEqualStrings = std.testing.expectEqualStrings;
    const expect = std.testing.expect;

    // The id is the path's; no body returned.
    const by_path = test_route_trace(arena,
        \\  return { id: req.params.id };
    , "/products/:id");
    try expectEqualStrings("id", by_path.id.path_param);
    try expect(by_path.body == .request);

    // Nothing returned: the zero id, the request's own body.
    const nothing = test_route_trace(arena, "  return {};", "/products");
    try expect(nothing.id == .zero_id);
    try expect(nothing.body == .request);
    try expectEqualStrings("name", nothing.field("name").body_field.field);
    try expect(nothing.field("name").body_field.absent == .null_value);

    // The id is in the body, zero when absent; a guard returns null.
    const by_body = test_route_trace(arena,
        \\  const parsed = JSON.parse(req.body || "{}");
        \\  const name = String(parsed.name || "");
        \\  if (name.length === 0) return null;
        \\  const id = String(parsed.id || "0".repeat(32));
        \\  return {
        \\    id,
        \\    body: {
        \\      id, name,
        \\      price_cents: Number(parsed.price_cents ?? 0),
        \\    },
        \\  };
    , "/products");
    try expectEqualStrings("id", by_body.id.body_field.field);
    try expect(by_body.id.body_field.absent == .zeros);
    try expectEqualStrings("name", by_body.field("name").body_field.field);
    try expect(by_body.field("name").body_field.absent == .empty);
    // Number(...) is not followed, and a field `route` did not return
    // is not guessed at.
    try expect(by_body.field("price_cents") == .unknown);
    try expect(by_body.field("description") == .unknown);

    // A body field that is another path parameter, and a constant id.
    const by_sub = test_route_trace(arena,
        \\  return { id: "0".repeat(32), body: { target_id: req.params.sub_id, quantity } };
    , "/products/:id/transfer-inventory/:sub_id");
    try expect(by_sub.id == .zero_id);
    try expectEqualStrings("sub_id", by_sub.field("target_id").path_param);
    try expect(by_sub.field("quantity") == .unknown);
}

test "route trace: a shape that is not followed is unknown, never guessed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const expect = std.testing.expect;

    // Two object returns: which one applies depends on the request.
    const two = test_route_trace(arena,
        \\  if (req.params.id) return { id: req.params.id };
        \\  return { id: "0".repeat(32) };
    , "/products/:id");
    try expect(two.id == .unknown);
    try expect(two.body == .unknown);

    // The result is built elsewhere.
    try expect(test_route_trace(arena, "  return build(req);", "/products").id == .unknown);

    // A spread could carry an id.
    try expect(test_route_trace(arena, "  return { ...base };", "/products").id == .unknown);

    // A query parameter is not a path parameter.
    const query = test_route_trace(arena,
        \\  const q = req.params.q || "";
        \\  return { id: "0".repeat(32), body: { query: q } };
    , "/products");
    try expect(query.field("query") == .unknown);

    // `parsed` is not the request body.
    const other = test_route_trace(arena,
        \\  const parsed = decode(req.body);
        \\  return { id: String(parsed.id || "") };
    , "/products");
    try expect(other.id == .unknown);

    // String(undefined) is the text "undefined", which the server
    // would not produce.
    const stringified = test_route_trace(arena,
        \\  const parsed = JSON.parse(req.body || "{}");
        \\  return { id: String(parsed.id) };
    , "/products");
    try expect(stringified.id == .unknown);

    // The body is not an object literal.
    const opaque_body = test_route_trace(arena,
        \\  const parsed = JSON.parse(req.body || "{}");
        \\  return { id: req.params.id, body: parsed };
    , "/products/:id");
    try expect(opaque_body.body == .unknown);

    // A name bound twice.
    const rebound = test_route_trace(arena,
        \\  const parsed = JSON.parse(req.body || "{}");
        \\  if (x) { const id = "a"; use(id); }
        \\  const id = String(parsed.id || "");
        \\  return { id };
    , "/products");
    try expect(rebound.id == .unknown);
}

test "server_queries: predicted from the trace, or not at all" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const expect = std.testing.expect;

    const queries = [_]PrefetchQuery{.{
        .sql = "SELECT 1",
        .mode = .query,
        .params = &.{
            .{ .source = .id, .field = "", .int_val = 0 },
            .{ .source = .body_field, .field = "target_id", .int_val = 0 },
            .{ .source = .literal_int, .field = "", .int_val = 50 },
        },
        .key = "a",
    }};

    const trace: RouteTrace = .{
        .id = .{ .path_param = "id" },
        .body = .{ .fields = &.{
            .{ .name = "target_id", .value = .{ .path_param = "sub_id" } },
        } },
    };
    const predicted = server_queries(arena, &queries, &trace) orelse return error.NotPredicted;
    try expect(predicted[0][0] == .path_id);
    try std.testing.expectEqualStrings("sub_id", predicted[0][1].path_param);
    try std.testing.expectEqual(@as(i64, 50), predicted[0][2].literal_int);

    // One parameter that cannot be predicted: no prediction at all.
    const partial: RouteTrace = .{ .id = .{ .path_param = "id" }, .body = .{ .fields = &.{} } };
    try expect(server_queries(arena, &queries, &partial) == null);
    try expect(server_queries(arena, &queries, &RouteTrace.unknown) == null);

    // A handler language the scanner does not follow keeps the old
    // assumption.
    const assumed = server_queries(arena, &queries, &RouteTrace.request_shaped) orelse
        return error.NotPredicted;
    try expect(assumed[0][0] == .path_id);
    try std.testing.expectEqualStrings("target_id", assumed[0][1].body_field.field);
}

test "route_request_name: the route function's own name for the request" {
    const source =
        \\// [route] .get_product
        \\// match GET /products/:id
        \\export function route(_request: RouteRequest): RouteResult | null {
        \\  return { id: _request.params.id };
        \\}
    ;
    try std.testing.expectEqualStrings("_request", route_request_name(source, 1).?);
    try std.testing.expect(route_request_name("export function route() {}", 1) == null);
}

// --- What a sidecar handler's prefetch may be ---

const test_prefetch_header = "export function prefetch(msg: PrefetchMessage, db: PrefetchDb) ";

var test_prefetch_keys_buffer: [512]u8 = undefined;

fn test_prefetch_keys(body: []const u8) PrefetchContractError![]const u8 {
    const declared = try prefetch_declared(test_prefetch_header, body, "//");
    var stream = std.io.fixedBufferStream(&test_prefetch_keys_buffer);
    for (declared.keys[0..declared.count]) |key| {
        stream.writer().print("{s}:{s} ", .{ key.key, @tagName(key.mode) }) catch unreachable;
    }
    return stream.getWritten();
}

test "prefetch_declared: queries are named in the order they are made" {
    try std.testing.expectEqualStrings("order:query ", try test_prefetch_keys(
        \\  return { order: db.query("SELECT id, total FROM orders WHERE id = ?1", msg.id) };
    ));
    const three = "source:query target:query all:query_all ";
    try std.testing.expectEqualStrings(three, try test_prefetch_keys(
        \\  const like = `%${msg.body.q}%`; // db.query( in a comment is no query
        \\  return {
        \\    source: db.query("SELECT a, b FROM t WHERE x IN (?1, ?2)", msg.id, like),
        \\    /* target: the other one */
        \\    target: db.query("SELECT ')' FROM t"),
        \\    all: db.queryAll("SELECT id FROM t LIMIT ?1", 50),
        \\  };
    ));
    // Held in a name first, returned by that name or another.
    try std.testing.expectEqualStrings("first:query rest:query_all ", try test_prefetch_keys(
        \\  const first = db.query("SELECT 1");
        \\  const rows = db.queryAll("SELECT 2");
        \\  return { first, rest: rows };
    ));
    try std.testing.expectEqualStrings("a:query b:query ", try test_prefetch_keys(
        \\  const a = db.query("SELECT 1");
        \\  return ({ a, b: db.query("SELECT 2") });
    ));
    // Nothing to read.
    try std.testing.expectEqualStrings("", try test_prefetch_keys("  return {};"));
    try std.testing.expectEqualStrings("", try test_prefetch_keys(""));
}

test "prefetch_declared: an arrow that is the object it returns" {
    const header = "export const prefetch = (msg: PrefetchMessage, db: PrefetchDb) => (";
    const declared = try prefetch_declared(header,
        \\ order: db.query("SELECT id FROM orders WHERE id = ?1", msg.id),
        \\  items: db.queryAll("SELECT id FROM items") }
    , "//");
    try std.testing.expectEqual(@as(u8, 2), declared.count);
    try std.testing.expectEqualStrings("order", declared.keys[0].key);
    try std.testing.expectEqual(PrefetchMode.query_all, declared.keys[1].mode);
    // Nothing to read.
    try std.testing.expectEqual(@as(u8, 0), (try prefetch_declared(header, " }", "//")).count);
    // The same rules: a value that is not a query, and a query not returned.
    try std.testing.expectError(error.ValueNotAQuery, prefetch_declared(
        header,
        " a: db.query(\"SELECT 1\"), b: 7 }",
        "//",
    ));
    try std.testing.expectError(error.Async, prefetch_declared(
        "export const prefetch = async (msg, db) => (",
        " a: db.query(\"SELECT 1\") }",
        "//",
    ));
}

test "prefetch_declared: async, and every other way to wait, is refused" {
    const body = "  return { a: db.query(\"SELECT 1\") };";
    try std.testing.expectError(error.Async, prefetch_declared(
        "export async function prefetch(msg: PrefetchMessage, db: PrefetchDb) ",
        body,
        "//",
    ));
    try std.testing.expectError(error.Async, prefetch_declared(
        "export const prefetch = async (msg: PrefetchMessage, db: PrefetchDb) => ",
        body,
        "//",
    ));
    try std.testing.expectError(error.Async, prefetch_declared(
        "export function prefetch(msg: Msg, db: Db): Promise<unknown> ",
        body,
        "//",
    ));
    // The word in a comment above the function is not the keyword.
    _ = try prefetch_declared("// not async\nexport function prefetch(msg, db) ", body, "//");

    try std.testing.expectError(error.Waits, test_prefetch_keys(
        \\  const a = await db.query("SELECT 1");
        \\  return { a };
    ));
    try std.testing.expectError(error.Waits, test_prefetch_keys(
        \\  const load = async () => db.query("SELECT 1");
        \\  return { a: load() };
    ));
    try std.testing.expectError(error.Waits, test_prefetch_keys(
        "  return Promise.resolve({ a: db.query(\"SELECT 1\") });",
    ));
    try std.testing.expectError(error.Waits, test_prefetch_keys(
        "  return helper(db).then((rows) => ({ rows }));",
    ));
    // Said in a comment or a string, it is not done.
    try std.testing.expectEqualStrings("a:query ", try test_prefetch_keys(
        \\  // no await here: the server reads it
        \\  return { a: db.query("SELECT 'await', 'then' FROM t") };
    ));
}

test "prefetch_declared: what is returned is the queries, each once, in order" {
    try std.testing.expectError(error.OrderDiffers, test_prefetch_keys(
        \\  const target = db.query("SELECT 2");
        \\  const source = db.query("SELECT 1");
        \\  return { source, target };
    ));
    try std.testing.expectError(error.OrderDiffers, test_prefetch_keys(
        \\  const a = db.query("SELECT 1");
        \\  return { b: db.query("SELECT 2"), a };
    ));
    try std.testing.expectError(error.OrderDiffers, test_prefetch_keys(
        \\  const a = db.query("SELECT 1");
        \\  return { a, again: a };
    ));
    try std.testing.expectError(error.QueryNotReturned, test_prefetch_keys(
        \\  const a = db.query("SELECT 1");
        \\  const unused = db.query("SELECT 2");
        \\  return { a };
    ));
    try std.testing.expectError(error.ValueNotAQuery, test_prefetch_keys(
        "  return { a: db.query(\"SELECT 1\"), limit: 50 };",
    ));
    try std.testing.expectError(error.ValueNotAQuery, test_prefetch_keys(
        \\  const rest = { limit: 50 };
        \\  return { a: db.query("SELECT 1"), ...rest };
    ));
    try std.testing.expectError(error.ValueNotAQuery, test_prefetch_keys(
        "  return { a: other.query(\"SELECT 1\"), b: db.query(\"SELECT 2\") };",
    ));
    try std.testing.expectError(error.ReturnsNoLiteral, test_prefetch_keys(
        \\  const queries = {};
        \\  queries.a = db.query("SELECT 1");
        \\  return queries;
    ));
    try std.testing.expectError(error.ReturnsNoLiteral, test_prefetch_keys(
        "  db.query(\"SELECT 1\");",
    ));
    try std.testing.expectError(error.ReturnsMore, test_prefetch_keys(
        \\  if (!msg.id) return {};
        \\  return { a: db.query("SELECT 1") };
    ));

    var many = std.ArrayList(u8).init(std.testing.allocator);
    defer many.deinit();

    try many.appendSlice("  return {");
    for (0..prefetch_declared_max) |index| {
        try many.writer().print(" k{d}: db.query(\"SELECT 1\"),", .{index});
    }
    const length_at_limit = many.items.len;
    try many.appendSlice(" };");
    const declared = try prefetch_declared(test_prefetch_header, many.items, "//");
    try std.testing.expectEqual(@as(u8, prefetch_declared_max), declared.count);
    many.shrinkRetainingCapacity(length_at_limit);
    try many.appendSlice(" one_more: db.query(\"SELECT 1\"), };");
    try std.testing.expectError(
        error.TooManyQueries,
        prefetch_declared(test_prefetch_header, many.items, "//"),
    );
}

test "function_header: from the annotation to the body, types and all" {
    const content =
        \\// [route] .get_thing
        \\export function route(req: Req): Result | null { return {}; }
        \\
        \\// [prefetch] .get_thing
        \\export async function prefetch(msg: { id: string }, db: Db): Promise<{ a: number }> {
        \\  return {};
        \\}
    ;
    const header = function_header(content, 4);
    try std.testing.expect(std.mem.indexOf(u8, header, "async function prefetch") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "Promise<{ a: number }>") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "route") == null);
    try std.testing.expect(std.mem.indexOf(u8, header, "return") == null);
}
