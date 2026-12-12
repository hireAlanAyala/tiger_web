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
    pub fn deinit(self: RouteMatch, allocator: std.mem.Allocator) void {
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
pub const PrefetchQuery = struct {
    sql: []const u8,
    mode: enum { query, query_all },
    params: []const ParamSpec,
    key: []const u8, // return key name e.g. "product", "products"
};

const ParamSpec = struct {
    /// `now` is `msg.now`, the operation's time, used as it is: no
    /// arithmetic on it (`msg.now - 1000` is not read, and the
    /// operation takes two round trips, where the sidecar runs the
    /// prefetch and the arithmetic is the handler's own). `visitor`
    /// and `user` are `msg.visitor` and `msg.user`, who is asking, used
    /// as they are, in the same way.
    source: enum { id, body_field, literal_int, body_json_array, now, visitor, user },
    field: []const u8, // body field name when source = .body_field or .body_json_array
    /// Nested field for body_json_array (e.g. "product_id" from items[].product_id).
    subfield: []const u8 = "",
    int_val: i64, // value when source = .literal_int
};

/// A registered annotation with its source location.
/// A scanned source file, kept for the passes that read handler bodies.
pub const FileRecord = struct { path: []const u8, content: []const u8 };

pub const Annotation = struct {
    phase: Phase,
    operation: []const u8,
    file: []const u8,
    line: u32,
    has_body: bool,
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
    /// A worker's `// timeout` directive, in milliseconds. Null: none,
    /// and the worker has the default (`worker_timeout_ms`).
    timeout_ms: ?u32 = null,
    /// A cron's `// every` directive, in milliseconds. Null on every
    /// other phase; a cron without one is refused when it is read.
    every_ms: ?u32 = null,
    /// A `[route]`'s `// live` directive: a page of the operation that
    /// a browser holds open is sent again when what it read changes.
    /// False on every other phase.
    live: bool = false,
};

/// A worker's timeout: its directive's, or the default.
pub fn worker_timeout_ms(ann: Annotation) u32 {
    assert(ann.phase == .worker);
    return ann.timeout_ms orelse protocol.worker_timeout_default_ms;
}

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

/// Validate a route pattern's structure. Returns an error message or null if valid.
/// Rules:
///   - Must start with /
///   - Segments between / must be non-empty (no //)
///   - Param names after : must be non-empty identifiers
///   - No trailing slash (except root /)
pub fn validate_route_pattern(pattern: []const u8) ?[]const u8 {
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

// =====================================================================
// A worker's timeout: `// timeout 2m`
//
// On the line(s) after a worker's `[worker]` annotation: a whole
// number and its unit, `s` (seconds) or `m` (minutes), with no space
// between them, from 1 second to 10 minutes (`protocol.zig` says why
// those). At most one per worker; none gives the default, 30 seconds.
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

/// What the build says of a timeout directive it refuses, after
/// "[worker] .name ". The range, in the directive's words.
pub fn timeout_message(err: TimeoutError) []const u8 {
    const range = std.fmt.comptimePrint("from {d}s to {d}m", .{
        protocol.worker_timeout_min_ms / std.time.ms_per_s,
        protocol.worker_timeout_max_ms / std.time.ms_per_min,
    });
    return switch (err) {
        error.NotADuration => "is not a duration. Write a whole number and its unit with " ++
            "no space between them, " ++ range ++ ": `// timeout 30s`, `// timeout 2m`",
        error.Unit => "has a unit that is not s (seconds) or m (minutes). A timeout is " ++
            range ++ ": `// timeout 30s`, `// timeout 2m`",
        error.Zero => "is zero. A timeout is " ++ range,
        error.OverMax => std.fmt.comptimePrint(
            "is over the most a worker may have, {d} minutes. A running worker holds " ++
                "one of the server's {d} places for workers for as long as it runs, " ++
                "and while every place is held no other worker runs",
            .{
                protocol.worker_timeout_max_ms / std.time.ms_per_min,
                protocol.in_flight_workers_max,
            },
        ),
    };
}

/// What the build says of a timeout directive after a request
/// handler's annotation, after "[phase] .name ".
pub const timeout_not_worker_message = std.fmt.comptimePrint(
    "cannot have a timeout: only a [worker] can. Request handlers have one limit, " ++
        "{d} seconds; work that takes longer belongs in a worker",
    .{protocol.sidecar_response_timeout_ms / std.time.ms_per_s},
);

/// Take a timeout directive read after the annotation `ann` into
/// `pending`, or report why it is refused. Returns the errors found.
pub fn timeout_directive_take(
    writer: anytype,
    path: []const u8,
    line: u32,
    ann_phase: Phase,
    ann_operation: []const u8,
    directive: TimeoutDirective,
    pending: *PendingTimeout,
) !u32 {
    if (ann_phase != .worker) {
        try writer.print("error: {s}:{d}: [{s}] .{s} {s}\n", .{
            path, line, user_phase_name(ann_phase), ann_operation, timeout_not_worker_message,
        });
        return 1;
    }
    if (pending.seen) {
        try writer.print("error: {s}:{d}: [worker] .{s} has a second timeout. " ++
            "A worker has one\n", .{ path, line, ann_operation });
        return 1;
    }
    pending.seen = true;
    pending.timeout_ms = directive.timeout_ms catch |err| {
        try writer.print("error: {s}:{d}: [worker] .{s} timeout `{s}` {s}\n", .{
            path, line, ann_operation, directive.text, timeout_message(err),
        });
        return 1;
    };
    return 0;
}

/// The timeout directive read since the annotation: whether there was
/// one (also one refused), and what it said.
pub const PendingTimeout = struct {
    seen: bool = false,
    timeout_ms: ?u32 = null,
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
/// Null if the line is not one. After a `[cron]` (`strict`) any such
/// comment is the directive, so that a mistyped one is refused, not
/// skipped. After any other annotation only `every` and one word is:
/// a sentence that begins with "every" is a comment there, and
/// `// every 1m` is refused as a directive that phase cannot have.
pub fn parse_every_directive(line: []const u8, prefix: []const u8, strict: bool) ?EveryDirective {
    const trimmed = std.mem.trimLeft(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const after_prefix = std.mem.trimLeft(u8, trimmed[prefix.len..], " \t");
    const word = "every";
    if (!std.mem.startsWith(u8, after_prefix, word)) return null;
    const rest = after_prefix[word.len..];
    // `everything`, `every_ms`: another word, a comment.
    if (rest.len > 0 and is_identifier_char(rest[0])) return null;
    const text = std.mem.trim(u8, rest, " \t\r");
    if (!strict) {
        if (text.len == 0) return null;
        if (std.mem.indexOfAny(u8, text, " \t") != null) return null;
    }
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

/// What the build says of an `every` directive it refuses, after
/// "[cron] .name every `text` ". The range, in the directive's words.
pub fn every_message(err: EveryError) []const u8 {
    const range = std.fmt.comptimePrint("from {d}s to {d}h", .{
        protocol.cron_interval_min_ms / std.time.ms_per_s,
        protocol.cron_interval_max_ms / std.time.ms_per_hour,
    });
    const examples = "`// every 30s`, `// every 5m`, `// every 1h`";
    return switch (err) {
        error.NotADuration => "is not a duration. Write a whole number and its unit with " ++
            "no space between them, " ++ range ++ ": " ++ examples,
        error.Unit => "has a unit that is not s (seconds), m (minutes) or h (hours). An " ++
            "interval is " ++ range ++ ": " ++ examples,
        error.Zero => "is zero. An interval is " ++ range,
        error.OverMax => std.fmt.comptimePrint(
            "is over the most a cron may have, {d} hours. The schedule is not kept " ++
                "across a restart: work due at a time of day belongs in a table with a " ++
                "time column, read by a cron that runs more often",
            .{protocol.cron_interval_max_ms / std.time.ms_per_hour},
        ),
    };
}

/// What the build says of an `every` directive after an annotation that
/// is not a `[cron]`, after "[phase] .name ".
pub const every_not_cron_message = "cannot have an `every`: only a [cron] can. A cron is " ++
    "`// [cron] .name` and `// every 1m`, above the operation's [prefetch] and [handle]";

/// What the build says of a `[cron]` with no `every`, after
/// "[cron] .name ".
pub const every_missing_message = std.fmt.comptimePrint(
    "has no `every`. Write its interval on the line after the annotation, " ++
        "from {d}s to {d}h: `// every 1m`",
    .{
        protocol.cron_interval_min_ms / std.time.ms_per_s,
        protocol.cron_interval_max_ms / std.time.ms_per_hour,
    },
);

/// Take an `every` directive read after the annotation `ann` into
/// `pending`, or report why it is refused. Returns the errors found.
pub fn every_directive_take(
    writer: anytype,
    path: []const u8,
    line: u32,
    ann_phase: Phase,
    ann_operation: []const u8,
    directive: EveryDirective,
    pending: *PendingEvery,
) !u32 {
    if (ann_phase != .cron) {
        try writer.print("error: {s}:{d}: [{s}] .{s} {s}\n", .{
            path, line, user_phase_name(ann_phase), ann_operation, every_not_cron_message,
        });
        return 1;
    }
    if (pending.seen) {
        try writer.print("error: {s}:{d}: [cron] .{s} has a second `every`. " ++
            "A cron has one\n", .{ path, line, ann_operation });
        return 1;
    }
    pending.seen = true;
    pending.every_ms = directive.every_ms catch |err| {
        try writer.print("error: {s}:{d}: [cron] .{s} every `{s}` {s}\n", .{
            path, line, ann_operation, directive.text, every_message(err),
        });
        return 1;
    };
    return 0;
}

/// The `every` directive read since a `[cron]` annotation: whether
/// there was one (also one refused), and what it said.
pub const PendingEvery = struct {
    seen: bool = false,
    every_ms: ?u32 = null,
};

/// A `[cron]` annotation is complete: the next annotation follows it.
/// Registers it, with its interval, and reports when it has none (only
/// when no directive was read: one refused was reported already). It is
/// registered either way, so that the operation is known to be a cron
/// and its other phases are checked as a cron's, not as a request's;
/// the build stops on the error before anything is written. Returns the
/// errors found.
pub fn cron_take(
    allocator: std.mem.Allocator,
    writer: anytype,
    path: []const u8,
    line: u32,
    operation: []const u8,
    pending: PendingEvery,
    annotations: *std.ArrayList(Annotation),
) !u32 {
    if (pending.every_ms != null) assert(pending.seen);
    try annotations.append(.{
        .phase = .cron,
        .operation = try allocator.dupe(u8, operation),
        .file = try allocator.dupe(u8, path),
        .line = line,
        .has_body = false,
        .every_ms = pending.every_ms,
    });
    if (pending.seen) return 0;
    try writer.print("error: {s}:{d}: [cron] .{s} {s}\n", .{
        path, line, operation, every_missing_message,
    });
    return 1;
}

/// What the build says of a `[cron]` followed by anything but its
/// `every` and the next annotation, after "[cron] .name is followed by
/// <what>: ".
pub const cron_not_followed_message = "a [cron] annotates no function of its own. Write " ++
    "`// every 1m` on the next line, then the operation's [prefetch] and [handle]";

// =====================================================================
// A live page: `// live`
//
// On a line of a `[route]`'s block, beside its `// match`: a page of
// the operation that a browser holds open (a Datastar GET) is sent
// again when a table it read is written. The word alone, once. Only a
// read with a GET match and a [render] may be live (`live_check`).
// =====================================================================

/// What a `live` directive says: the text after the word, which is
/// refused when there is any.
pub const LiveDirective = struct {
    text: []const u8,
};

/// Parse a `live` directive: a comment whose first word is `live`.
/// Null if the line is not one. After a `[route]` (`strict`) any such
/// comment is the directive, so that `// live 5s` is refused, not
/// skipped. After any other annotation only `live` alone is: a sentence
/// that begins with "live" is a comment there, and `// live` is refused
/// as a directive that phase cannot have.
pub fn parse_live_directive(line: []const u8, prefix: []const u8, strict: bool) ?LiveDirective {
    const trimmed = std.mem.trimLeft(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const after_prefix = std.mem.trimLeft(u8, trimmed[prefix.len..], " \t");
    const word = "live";
    if (!std.mem.startsWith(u8, after_prefix, word)) return null;
    const rest = after_prefix[word.len..];
    // `lively`, `live_count`: another word, a comment.
    if (rest.len > 0 and is_identifier_char(rest[0])) return null;
    const text = std.mem.trim(u8, rest, " \t\r");
    if (!strict and text.len > 0) return null;
    return .{ .text = text };
}

/// What the build says of a `live` directive after an annotation that
/// is not a `[route]`, after "[phase] .name ".
pub const live_not_route_message = "cannot be live: `// live` is written in a [route]'s " ++
    "block, under its `// match GET /path`";

/// Take a `live` directive read after the annotation `ann` into
/// `pending`, or report why it is refused. Returns the errors found.
pub fn live_directive_take(
    writer: anytype,
    path: []const u8,
    line: u32,
    ann_phase: Phase,
    ann_operation: []const u8,
    directive: LiveDirective,
    pending: *PendingLive,
) !u32 {
    if (ann_phase != .translate) {
        try writer.print("error: {s}:{d}: [{s}] .{s} {s}\n", .{
            path, line, user_phase_name(ann_phase), ann_operation, live_not_route_message,
        });
        return 1;
    }
    if (pending.seen) {
        try writer.print("error: {s}:{d}: [route] .{s} has a second `// live`. " ++
            "A route has one\n", .{ path, line, ann_operation });
        return 1;
    }
    pending.seen = true;
    if (directive.text.len > 0) {
        try writer.print("error: {s}:{d}: [route] .{s} `// live {s}`: `// live` " ++
            "takes nothing after it\n", .{ path, line, ann_operation, directive.text });
        return 1;
    }
    pending.live = true;
    return 0;
}

/// The `live` directive read since a `[route]` annotation: whether
/// there was one (also one refused), and whether it was taken.
pub const PendingLive = struct {
    seen: bool = false,
    live: bool = false,
};

/// Every live route against its operation: the server reads it as a
/// GET from its own route table, it renders a page, it is a read (its
/// [handle] cannot write or dispatch), and it is not a worker or a
/// cron. A two-trip operation (the sidecar runs its prefetch) may be
/// live as well as a one-trip one: a stream is sent again by running
/// its request through the ordinary pipeline, either way. Returns the
/// errors found, each reported to `writer`.
pub fn live_check(
    writer: anytype,
    annotations: []const Annotation,
    files: []const FileRecord,
) !u32 {
    var errors: u32 = 0;
    for (annotations) |route| {
        if (!route.live) continue;
        assert(route.phase == .translate);
        const refusal: ?[]const u8 = refusal: {
            if (cron_declared(annotations, route.operation)) break :refusal "is a cron: it has " ++
                "no request and no page";
            if (worker_declared(annotations, route.operation)) break :refusal "is a worker: its " ++
                "completion is not a page a browser holds open";
            const match = route.route_match orelse break :refusal "has no `// match`: the " ++
                "server must know from its route table that the request is a GET";
            if (match.method != .get) break :refusal "does not match a GET: a stream is " ++
                "opened by a GET, and sent again as one";
            const render = for (annotations) |ann| {
                if (ann.phase == .render and std.mem.eql(u8, ann.operation, route.operation)) {
                    break ann;
                }
            } else null;
            if (render == null) break :refusal "has no [render]: what is sent again is the page";
            if (operation_may_write(annotations, files, route.operation)) break :refusal "is " ++
                "not a read: its [handle] may write or dispatch a worker, and a page sent " ++
                "again runs it again";
            break :refusal null;
        };
        const said = refusal orelse continue;
        try writer.print("error: {s}:{d}: [route] .{s} is live and {s}\n", .{
            route.file, route.line, route.operation, said,
        });
        errors += 1;
    }
    return errors;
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

/// Fixed-size set of status names, deduplicated.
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

    pub fn slice(self: *const StatusSet) []const []const u8 {
        return self.names[0..self.len];
    }
};

/// Per-operation status extraction result.
pub const OperationStatuses = struct {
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
pub const ts_adapter = LanguageAdapter{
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
pub const zig_status_patterns = zig_adapter.handle_patterns;
pub const ts_status_patterns = ts_adapter.handle_patterns;

/// Extract status literals from a function body.
///
/// The body is the one `function_body` finds, as for every other check
/// of a phase's body: past the signature, whose braces (an object type
/// among the parameters) are not the body's. Within the body, applies
/// each pattern to extract status names.
///
/// Used for both handle and render extraction — patterns differ.
pub fn extract_statuses_from_body(
    content: []const u8,
    start_line: u32,
    patterns: []const StatusPattern,
) StatusSet {
    assert(start_line > 0); // 1-based
    var result = StatusSet{};
    const body = function_body(content, start_line);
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
pub fn scan_file_content(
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
    var pending_timeout: PendingTimeout = .{};
    var pending_every: PendingEvery = .{};
    var pending_live: PendingLive = .{};

    while (lines.next()) |line| {
        line_num += 1;

        if (prev_annotation) |ann| {
            if (!is_empty(line)) {
                const next_ann = parse_annotation(line, prefix);

                if (next_ann != null or is_comment(line, prefix)) {
                    // `// timeout 2m` — a worker's timeout.
                    if (next_ann == null) {
                        if (parse_timeout_directive(line, prefix)) |directive| {
                            errors += try timeout_directive_take(
                                stderr,
                                path,
                                line_num,
                                ann.phase,
                                ann.operation,
                                directive,
                                &pending_timeout,
                            );
                            continue;
                        }
                        // `// every 1m` — a cron's interval.
                        const strict = ann.phase == .cron;
                        if (parse_every_directive(line, prefix, strict)) |directive| {
                            errors += try every_directive_take(
                                stderr,
                                path,
                                line_num,
                                ann.phase,
                                ann.operation,
                                directive,
                                &pending_every,
                            );
                            continue;
                        }
                        // `// live` — a route's page is sent again.
                        const route = ann.phase == .translate;
                        if (parse_live_directive(line, prefix, route)) |directive| {
                            errors += try live_directive_take(
                                stderr,
                                path,
                                line_num,
                                ann.phase,
                                ann.operation,
                                directive,
                                &pending_live,
                            );
                            continue;
                        }
                    }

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
                            pending_timeout = .{};
                            pending_every = .{};
                            pending_live = .{};
                            continue;
                        }
                    }

                    // A [cron] annotates no function: after its `every`
                    // comes the operation's next annotation.
                    if (ann.phase == .cron) {
                        if (next_ann == null) {
                            try stderr.print("error: {s}:{d}: [cron] .{s} is followed by a " ++
                                "comment: {s}\n", .{
                                path, ann.line, ann.operation, cron_not_followed_message,
                            });
                            errors += 1;
                        } else {
                            errors += try cron_take(
                                allocator,
                                stderr,
                                path,
                                ann.line,
                                ann.operation,
                                pending_every,
                                annotations,
                            );
                        }
                        prev_annotation = null;
                        pending_timeout = .{};
                        pending_every = .{};
                        pending_live = .{};
                        if (next_ann) |na| {
                            prev_annotation = .{
                                .phase = na.phase,
                                .operation = na.operation,
                                .line = line_num,
                            };
                        }
                        continue;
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
                    pending_timeout = .{};
                    pending_every = .{};
                    pending_live = .{};

                    if (next_ann) |na| {
                        prev_annotation = .{
                            .phase = na.phase,
                            .operation = na.operation,
                            .line = line_num,
                        };
                    }
                } else if (ann.phase == .cron) {
                    try stderr.print("error: {s}:{d}: [cron] .{s} is followed by code: " ++
                        "{s}\n", .{ path, ann.line, ann.operation, cron_not_followed_message });
                    errors += 1;
                    prev_annotation = null;
                    pending_timeout = .{};
                    pending_every = .{};
                    pending_live = .{};
                    continue;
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
                            .timeout_ms = pending_timeout.timeout_ms,
                            .live = pending_live.live,
                        });
                    }
                    prev_annotation = null;
                    pending_match = null;
                    pending_timeout = .{};
                    pending_every = .{};
                    pending_live = .{};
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
        if (ann.phase == .cron) {
            try stderr.print("error: {s}:{d}: [cron] .{s} is followed by the end of the " ++
                "file: {s}\n", .{ path, ann.line, ann.operation, cron_not_followed_message });
            errors += 1;
        } else if (ann.phase == .execute) {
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

    // Check exhaustiveness — three handler patterns:
    // HTTP operations: [route] + [prefetch] + [handle] + [render]
    // Worker operations: [worker] + [handle] (`worker_check`)
    // Cron operations: [cron] + [prefetch] + [handle] (`cron_check`)
    //
    // An operation is a worker if it has a [worker] annotation.
    // The exhaustiveness check is per-operation, not per-enum-variant,
    // because the scanner discovers operations from annotations.

    // Collect all unique operation names from annotations: a cron's
    // phases are checked by `cron_check`, a worker's by `worker_check`,
    // a request's below.
    const OperationKind = enum { request, worker, cron };
    var all_ops = std.StringHashMap(OperationKind).init(allocator);
    defer all_ops.deinit();

    for (annotations.items) |ann| {
        const existing = all_ops.get(ann.operation) orelse .request;
        const kind: OperationKind = switch (ann.phase) {
            .cron => .cron,
            .worker => if (existing == .cron) .cron else .worker,
            .translate, .prefetch, .execute, .render => existing,
        };
        try all_ops.put(ann.operation, kind);
    }
    errors += try cron_check(stderr, annotations.items);
    errors += try worker_check(stderr, annotations.items);

    var op_iter = all_ops.iterator();
    while (op_iter.next()) |entry| {
        const op = entry.key_ptr.*;
        switch (entry.value_ptr.*) {
            .request => {},
            .cron, .worker => continue, // `cron_check`, `worker_check`.
        }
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

        // Find the matching [render] annotation for this operation. A
        // worker's and a cron's handle have none (`worker_check`,
        // `cron_check`), and no other phase that must cover their
        // statuses. A request's missing render is caught by the exhaustiveness
        // check above.
        const render_ann = for (annotations.items) |r| {
            if (r.phase == .render and std.mem.eql(u8, r.operation, ann.operation)) break r;
        } else continue;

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
    // Worker operations have two phases: [worker] + [handle].
    // The [handle] must test each way a worker can end, as the string
    // `ctx.outcome` holds (`worker_outcome_check`): a completion handler
    // that never tests one treats it as another.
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
        errors += try worker_outcome_check(stderr, handle_ann, body, line_comment);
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

    // --- Synchronous phases ---
    //
    // A sidecar handler's route, handle and render are not `async`
    // ("What a sidecar handler's `route`, `handle` and `render` may
    // be"). A prefetch is checked with its declarations, below; a
    // worker is async and is not one of them.
    for (annotations.items) |ann| {
        if (!ann.has_body) continue;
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

        const header = function_header(content, ann.line);
        if (!declaration_async(header, adapter.comment_prefix)) continue;
        try stderr.print("error: {s}:{d}: [{s}] .{s} {s}\n", .{
            ann.file,      ann.line,                       user_phase_name(ann.phase),
            ann.operation, synchronous_message(ann.phase),
        });
        errors += 1;
    }

    // --- Deterministic phases ---
    //
    // A sidecar handler's route, prefetch, handle and render call
    // nothing that differs between two runs of the operation ("What a
    // sidecar handler may not call").
    for (files.items) |file| {
        errors += try nondeterminism_check(file, annotations.items, stderr);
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
                    errors += try sql_reserved_error(stderr, &ann, "prefetch", sql);
                }
                if (!found_sql and body_references_sql(body, .prefetch)) {
                    try stderr.print("warning: {s}:{d}: [prefetch] .{s} has SQL reference " ++
                        "but no string literal — cannot validate\n", .{
                        ann.file, ann.line, ann.operation,
                    });
                }

                // One round trip if the server can run this prefetch's
                // queries itself, two if the sidecar has to declare them.
                // No error, no annotation needed — automatic detection;
                // the build lists those of two, with why
                // (`two_trips_report`).
                var plan = try prefetch_plan(
                    allocator,
                    body,
                    arrow_returns_literal(function_header(content, ann.line)),
                    quote,
                    adapter.comment_prefix,
                    found_sql,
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
                    errors += try sql_reserved_error(stderr, &ann, "handle", sql);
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
                    errors += try sql_reserved_error(stderr, &ann, "render", sql);
                }
                if (!found_sql and body_references_sql(body, .render)) {
                    try stderr.print("warning: {s}:{d}: [render] .{s} has SQL reference " ++
                        "but no string literal — cannot validate\n", .{
                        ann.file, ann.line, ann.operation,
                    });
                }
            },
            .translate, .worker, .cron => {}, // Route/worker/cron have no SQL.
        }
    }
    // What the server can run of a cron's prefetch: known only once
    // the queries are extracted, above.
    errors += try cron_prefetch_check(stderr, annotations.items);
    errors += try live_check(stderr, annotations.items, files.items);

    // Summary.
    const stdout = std.io.getStdOut().writer();
    if (errors > 0) {
        try stderr.print("\n{d} error(s) found.\n", .{errors});
        std.process.exit(1);
    }

    try stdout.print("OK: {d} annotations in {s}/\n", .{ annotations.items.len, scan_dir });
    try two_trips_report(allocator, stdout, annotations.items);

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

    try writer.print("One round trip: {d} operation(s).\n", .{one_count});
    if (two.items.len == 0) return;
    try writer.print("Two round trips: {d} operation(s), whose queries the server " ++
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

    pub fn init(content: []const u8, start_line: u32, quote: u8) SqlStringIterator {
        return .{ .body = function_body(content, start_line), .pos = 0, .quote = quote };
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
const CodeTokenIterator = struct {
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

    fn next(self: *CodeTokenIterator) ?Token {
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

pub fn worker_declared(annotations: []const Annotation, name: []const u8) bool {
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

/// Check if a function body references SQL execution without a string literal.
/// Used to warn when SQL is constructed dynamically (scanner can't validate).
pub fn body_references_sql(body: []const u8, phase: Phase) bool {
    return switch (phase) {
        .execute => std.mem.indexOf(u8, body, "db.execute(") != null,
        .prefetch => std.mem.indexOf(u8, body, "sql:") != null or
            std.mem.indexOf(u8, body, "sql =") != null or
            std.mem.indexOf(u8, body, "query(") != null or
            std.mem.indexOf(u8, body, "query_raw(") != null,
        .render => std.mem.indexOf(u8, body, "sql:") != null or
            std.mem.indexOf(u8, body, "query(") != null or
            std.mem.indexOf(u8, body, "query_raw(") != null,
        .translate, .worker, .cron => false,
    };
}

fn sql_preview(sql: []const u8) []const u8 {
    return sql[0..@min(sql.len, 40)];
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

/// A build error for SQL that names a reserved table, or 0.
fn sql_reserved_error(
    stderr: anytype,
    ann: *const Annotation,
    phase: []const u8,
    sql: []const u8,
) !u32 {
    if (!sql_names_reserved(sql)) return 0;
    try stderr.print("error: {s}:{d}: [{s}] .{s} SQL names a table whose name begins with " ++
        protocol.table_name_reserved_prefix ++ ", reserved for the framework's own: " ++
        "\"{s}...\"\n", .{ ann.file, ann.line, phase, ann.operation, sql_preview(sql) });
    return 1;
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

pub const RouteTrace = struct {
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
    zero_id,
    literal_int: i64,
    body_json_array: struct { field: []const u8, subfield: []const u8 },
    /// The operation's time: not the request's, and not `route`'s to
    /// change, so whatever `route` does it is known.
    now,
    /// Who is asking (`msg.visitor`, `msg.user`): the server's, from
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
/// its pattern.
///
/// Followed: one `return { id, body: { ... } }` (any other return must
/// be `null`), whose values are `req.params.name`, `"0".repeat(32)`,
/// `parsed.field`, `String(parsed.field || "")`,
/// `String(parsed.field || "0".repeat(32))`, or a `const` bound to one
/// of those, where `parsed` is a `const` bound to
/// `JSON.parse(req.body || "{}")`.
pub fn route_trace_ts(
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
pub fn route_request_name(content: []const u8, line: u32) ?[]const u8 {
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
    /// A query whose SQL is not one SELECT string literal, its first
    /// argument: a template, or SQL built up in a variable.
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
            .sql_built => "SQL built at run time: a query's SQL is not one SELECT string literal",
            .queries_many => std.fmt.comptimePrint(
                "more than {d} queries, the most the server runs ahead of a handler",
                .{max_prefetch_queries},
            ),
            .parameter => "a parameter that is not msg.id, msg.body.<field>, msg.now, " ++
                "msg.visitor, msg.user or a number, as it is",
            .returned_object => "the object it returns could not be read",
            .route => "a parameter comes from `route` in a way the build does not follow",
            .keys => "the names it returns its queries under are not the ones the build read",
        };
    }
};

/// Decide between them from a prefetch function's body. `found_sql` is
/// whether the body has an SQL string literal.
///
/// A body that calls the database with no SQL literal (the SQL is a
/// template, or built up in a variable) is two trips. It used to be
/// taken for a prefetch with no queries: the server ran none and the
/// handler was given no rows.
///
/// Comments are not code: the body is read with each comment replaced
/// by a space (`comments_blank`), so that a comment cannot change how a
/// request runs. Before, the word "for" in a comment, or a comment in
/// the object a prefetch returns, made it two trips.
pub fn prefetch_plan(
    allocator: std.mem.Allocator,
    body_source: []const u8,
    /// The body is an arrow's object literal (`arrow_returns_literal`).
    literal_body: bool,
    quote: u8,
    line_comment: []const u8,
    found_sql: bool,
    param_hints: [max_annotation_param_hints]?ParamHint,
    hint_count: u8,
) !PrefetchPlan {
    const body = try comments_blank(allocator, body_source, line_comment);
    assert(body.len == body_source.len);
    if (found_sql) {
        return extract_prefetch_queries(
            allocator,
            body,
            literal_body,
            quote,
            param_hints,
            hint_count,
        );
    }
    if (find_db_query_call(body, 0) != null) return .{ .two_trips = .sql_built };
    return .{ .one_trip = &.{} };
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
/// Scans for `db.query(` and `db.queryAll(` calls, extracts the SQL
/// string and parameter expressions. Two trips, with the reason, if
/// extraction fails (dynamic SQL, unrecognized param pattern,
/// loop-based queries).
fn extract_prefetch_queries(
    allocator: std.mem.Allocator,
    body: []const u8,
    literal_body: bool,
    quote: u8,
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

        // Extract SQL string — the first quoted argument.
        const sql_start = std.mem.indexOfScalarPos(u8, body, pos, quote) orelse
            return .{ .two_trips = .sql_built };
        var sql_end = sql_start + 1;
        while (sql_end < body.len) : (sql_end += 1) {
            if (body[sql_end] == '\\') {
                sql_end += 1;
                continue;
            }
            if (body[sql_end] == quote) break;
        }
        if (sql_end >= body.len) return .{ .two_trips = .sql_built };

        const sql = body[sql_start + 1 .. sql_end];
        if (!sql_starts_with_select(sql)) return .{ .two_trips = .sql_built };

        pos = sql_end + 1;

        // Extract params — everything between the SQL closing quote and the
        // closing ) of the db.query() call. Skip the comma after the SQL string.
        const params = try extract_param_specs(
            allocator,
            body,
            pos,
            quote,
            param_hints,
            hint_count,
        ) orelse return .{ .two_trips = .parameter };
        pos = params.end_pos;

        queries[query_count] = .{
            .sql = sql,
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
/// Parses: `, msg.id`, `, msg.body.field`, `, 50`, etc.
/// Returns null if any param is unrecognized.
fn extract_param_specs(
    allocator: std.mem.Allocator,
    body: []const u8,
    start: usize,
    quote: u8,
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
        } else if (std.mem.eql(u8, param, "msg.now")) {
            specs[count] = .{ .source = .now, .field = "", .int_val = 0 };
        } else if (std.mem.eql(u8, param, "msg.visitor")) {
            specs[count] = .{ .source = .visitor, .field = "", .int_val = 0 };
        } else if (std.mem.eql(u8, param, "msg.user")) {
            specs[count] = .{ .source = .user, .field = "", .int_val = 0 };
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
const PrefetchKey = struct { key: []const u8, mode: PrefetchMode };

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

pub fn has_name(ss: *const StatusSet, name: []const u8) bool {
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
pub const OperationEntry = struct {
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
                "error: {s}: cannot read the operation registry: {}\n",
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
pub fn registry_assign(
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

/// Every worker against the other phases of its operation: a `[handle]`,
/// and no `[route]`, `[prefetch]` or `[render]`. The server runs a
/// worker operation only to complete a dispatch, with the worker's
/// result as its input: no request reaches it, and no browser is
/// answered. A page that shows what the worker did updates because the
/// completion's writes committed (live updates), not because the
/// completion renders. A `[worker]` on a cron is `cron_check`'s. Returns
/// the errors found, each reported to `writer`.
pub fn worker_check(writer: anytype, annotations: []const Annotation) !u32 {
    var errors: u32 = 0;
    for (annotations) |worker| {
        if (worker.phase != .worker) continue;
        if (cron_declared(annotations, worker.operation)) continue;
        var handle_found = false;
        for (annotations) |other| {
            if (!std.mem.eql(u8, other.operation, worker.operation)) continue;
            const why: []const u8 = switch (other.phase) {
                // A second [worker] is reported as a duplicate handler.
                .worker => continue,
                .execute => {
                    handle_found = true;
                    continue;
                },
                // Not a worker: `cron_declared` above.
                .cron => unreachable,
                .translate, .prefetch => "Its [handle] completes the worker, given its " ++
                    "result, and no request runs it",
                .render => "Its completion has no browser to answer: pages update because " ++
                    "its writes committed",
            };
            try writer.print("error: {s}:{d}: .{s} is a worker: it cannot have a [{s}]. " ++
                "{s}\n", .{
                other.file, other.line, other.operation, user_phase_name(other.phase), why,
            });
            errors += 1;
        }
        if (handle_found) continue;
        try writer.print("error: {s}:{d}: worker .{s} missing [handle] phase: a worker's " ++
            "[handle] commits what the worker returned\n", .{
            worker.file, worker.line, worker.operation,
        });
        errors += 1;
    }
    return errors;
}

/// Whether the scan gives operation `name` a `[cron]` phase.
pub fn cron_declared(annotations: []const Annotation, name: []const u8) bool {
    for (annotations) |ann| {
        if (ann.phase != .cron) continue;
        if (std.mem.eql(u8, ann.operation, name)) return true;
    }
    return false;
}

/// What the build says of a project with more crons than the server's
/// table holds.
pub const crons_max_message = std.fmt.comptimePrint(
    "a project may have at most {d} crons. The server runs one at a time, and the last " ++
        "of {d} due together waits for the other {d}; one cron can serve several kinds " ++
        "of work (each its own query for what is due)",
    .{ protocol.crons_max, protocol.crons_max, protocol.crons_max - 1 },
);

/// Every cron against the other phases of its operation: a `[prefetch]`
/// and a `[handle]`, in the cron's file, and no `[route]`, `[render]` or
/// `[worker]`; in a TypeScript file; at most `protocol.crons_max` of
/// them. Returns the errors found, each reported to `writer`. What its
/// prefetch's queries may take is `cron_prefetch_check`'s.
pub fn cron_check(writer: anytype, annotations: []const Annotation) !u32 {
    var errors: u32 = 0;
    var cron_count: u32 = 0;
    for (annotations) |cron| {
        if (cron.phase != .cron) continue;
        assert(!cron.has_body);
        cron_count += 1;
        // Every collected annotation's file has an adapter
        // (`scan_file_content`).
        const adapter = find_adapter(cron.file) orelse unreachable;
        if (adapter.runtime != .sidecar) {
            try writer.print("error: {s}:{d}: [cron] .{s} is in a Zig handler: crons are " ++
                "written in TypeScript for now\n", .{ cron.file, cron.line, cron.operation });
            errors += 1;
        }
        var prefetch_found = false;
        var handle_found = false;
        for (annotations) |other| {
            if (!std.mem.eql(u8, other.operation, cron.operation)) continue;
            switch (other.phase) {
                // A second [cron] is reported as a duplicate handler.
                .cron => continue,
                .prefetch => prefetch_found = true,
                .execute => handle_found = true,
                .translate, .render, .worker => {
                    try writer.print("error: {s}:{d}: .{s} is a cron: it cannot have a " ++
                        "[{s}]. A cron has no request and no page: it has a [prefetch] " ++
                        "and a [handle]\n", .{
                        other.file, other.line, other.operation, user_phase_name(other.phase),
                    });
                    errors += 1;
                    continue;
                },
            }
            if (!std.mem.eql(u8, other.file, cron.file)) {
                try writer.print("error: {s}:{d}: [{s}] .{s} is not in the file of its " ++
                    "[cron], {s}: a cron and its phases are written in one file\n", .{
                    other.file,      other.line, user_phase_name(other.phase),
                    other.operation, cron.file,
                });
                errors += 1;
            }
        }
        for ([_]struct { found: bool, phase: Phase }{
            .{ .found = prefetch_found, .phase = .prefetch },
            .{ .found = handle_found, .phase = .execute },
        }) |required| {
            if (required.found) continue;
            try writer.print("error: {s}:{d}: cron .{s} missing [{s}] phase: a cron has a " ++
                "[prefetch] and a [handle]\n", .{
                cron.file, cron.line, cron.operation, user_phase_name(required.phase),
            });
            errors += 1;
        }
    }
    if (cron_count > protocol.crons_max) {
        try writer.print("error: {d} crons: {s}\n", .{ cron_count, crons_max_message });
        errors += 1;
    }
    return errors;
}

/// What the build says of a cron's prefetch whose queries the server
/// cannot run with no request, after "[prefetch] .name ".
pub const cron_prefetch_message = "is a cron's: the server runs it with no request, so each " ++
    "query's parameters must be exactly `msg.now` or a number. Do any arithmetic in SQL: " ++
    "`WHERE created_at < ? - 86400000`, given `msg.now`";

/// A cron's prefetch is run by the server, always: the sidecar is called
/// once, for the handle. So its queries must be ones the build extracted
/// (`prefetch_plan`, one trip), and each parameter one the server has
/// with no request: the operation's time, `msg.now` as it is, or a
/// number. Run after the queries are extracted. Returns the errors
/// found, each reported to `writer`.
pub fn cron_prefetch_check(writer: anytype, annotations: []const Annotation) !u32 {
    var errors: u32 = 0;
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
        try writer.print("error: {s}:{d}: [prefetch] .{s} {s}\n", .{
            prefetch.file, prefetch.line, prefetch.operation, cron_prefetch_message,
        });
        errors += 1;
    }
    return errors;
}

/// Mark as reads the operations whose scanned `[handle]` cannot write,
/// and as workers those with a `[worker]` phase.
pub fn registry_derive_mutations(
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
        entry.worker = worker_declared(annotations, entry.name);
        // A worker completion is recorded in the WAL whatever it writes.
        if (entry.worker) continue;
        entry.mutation = operation_may_write(annotations, files, entry.name);
    }
}

/// Whether operation `name`'s scanned `[handle]` may write or dispatch.
/// A bodyless `[handle]` cannot. An operation with no `[handle]` in the
/// scan, or one whose body cannot be read, is taken to.
pub fn operation_may_write(
    annotations: []const Annotation,
    files: []const FileRecord,
    name: []const u8,
) bool {
    const handle: Annotation = for (annotations) |ann| {
        if (ann.phase == .execute and std.mem.eql(u8, ann.operation, name)) break ann;
    } else return true;
    if (!handle.has_body) return false;
    const content = for (files) |file| {
        if (std.mem.eql(u8, file.path, handle.file)) break file.content;
    } else return true;
    const line_comment = comment_prefix(handle.file) orelse return true;
    const body = SqlStringIterator.init(content, handle.line, '`').body;
    return handle_may_write(body, line_comment);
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
/// numbers may change from build to build.
pub fn statuses_collect(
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
pub fn emit_is_worker(w: anytype, registry: []const OperationEntry) !void {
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

        if (ann.phase == .worker) try emit_manifest_worker(w, ann);
        if (ann.phase == .cron) try emit_manifest_cron(w, ann);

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

/// A worker's timeout in its manifest entry, its directive's or the
/// default: what the server allows a run of it (the project file holds
/// the same, `worker_timeouts_ms`).
pub fn emit_manifest_worker(w: anytype, ann: Annotation) !void {
    assert(ann.phase == .worker);
    try w.print(", \"timeout_ms\": {d}", .{worker_timeout_ms(ann)});
}

/// A cron's interval in its manifest entry: what the server waits from
/// the end of one run to the start of the next (the project file holds
/// the same, `cron_intervals_ms`).
pub fn emit_manifest_cron(w: anytype, ann: Annotation) !void {
    assert(ann.phase == .cron);
    assert(!ann.has_body);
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
pub fn handler_imports_collect(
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
pub fn emit_handler_imports(w: anytype, imports: []const HandlerImport) !void {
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
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const out_dir = std.fs.path.dirname(out_path) orelse ".";
    const text = try project_zig_text(arena, annotations, registry, statuses, body_max, out_dir);

    const file = try std.fs.cwd().createFile(out_path, .{});
    defer file.close();

    try file.writeAll(text);
}

/// The project file's text, as `zig fmt` would write it: the file is
/// committed, and `zig fmt --check` reads every file of a repository
/// (a test renders it with `std.zig.Ast` and compares). `out_dir` is the
/// directory it is written to, for the native handlers' imports.
pub fn project_zig_text(
    arena: std.mem.Allocator,
    annotations: []const Annotation,
    registry: []const OperationEntry,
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
        \\// workers' timeouts, the crons' intervals, the live operations,
        \\// and the native handlers. The framework supplies the table
        \\// types.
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
    try emit_worker_timeouts_section(w, annotations, registry);
    try w.writeAll("\n");
    try emit_cron_intervals_section(w, annotations, registry);
    try w.writeAll("\n");
    try emit_live_section(w, annotations, registry);
    try w.writeAll("\n");
    try emit_handler_imports(
        w,
        try handler_imports_collect(arena, annotations, registry, out_dir),
    );
    return buf.items;
}

/// Each worker's timeout, in milliseconds: its directive's, or the
/// default written out, so that the file states every worker's. One
/// entry per operation value, as the prefetch table; null for an
/// operation that is not a worker, or a value no operation has.
pub fn emit_worker_timeouts_section(
    w: anytype,
    annotations: []const Annotation,
    registry: []const OperationEntry,
) !void {
    assert(registry.len > 0);
    const value_count: usize = @as(usize, registry[registry.len - 1].value) + 1;

    try w.writeAll(
        \\/// Each worker's timeout in milliseconds: how long the server waits
        \\/// for a run of it to answer. Its `// timeout` directive's, or the
        \\/// default for a worker that declares none. Indexed by operation
        \\/// value. Null: not a worker.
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
        const default = if (worker.timeout_ms == null) " (the default)" else "";
        try w.print("    {d}, // .{s}{s}\n", .{ worker_timeout_ms(worker), entry.name, default });
    }
    assert(registry_next == registry.len);
    try w.writeAll("};\n");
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
                try w.print("                .sql = \"{s}\",\n", .{q.sql});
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
