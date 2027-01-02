//! The lists of a scan (`compile_scan.zig`) made of a project's facts, for
//! what writes the generated files. What the facts lack is missing from the
//! lists, and so from what is written.
//!
//! Only `std` and its neighbours are imported: the application's actions
//! take this file too.

const std = @import("std");
const assert = std.debug.assert;

const facts = @import("compile_facts.zig");
const scan_lists = @import("compile_scan.zig");

const Absent = scan_lists.Absent;
const Annotation = scan_lists.Annotation;
const Fact = facts.Fact;
const OperationStatuses = scan_lists.OperationStatuses;
const ParamSpec = scan_lists.ParamSpec;
const PrefetchKey = scan_lists.PrefetchKey;
const PrefetchQuery = scan_lists.PrefetchQuery;
const RouteTrace = scan_lists.RouteTrace;
const RouteValue = scan_lists.RouteValue;
const ServerParam = scan_lists.ServerParam;
const Span = scan_lists.Span;
const TwoTrips = scan_lists.TwoTrips;
const WorkerTarget = scan_lists.WorkerTarget;

/// A whole project, as the emitters are given it.
pub const Scan = struct {
    /// In the order the scan read them: `Annotation.file_index` is of it.
    sources: []const Source,
    annotations: []const Annotation,
    /// What was read of each annotation's function, at its index.
    reads: []const Read,
    targets: []const WorkerTarget,
    /// Each with its places (`statuses_place`), in the annotations' order.
    statuses: []const OperationStatuses,
    registry: []const facts.Numbered,
    options: facts.Options,
};

pub const Source = struct {
    path: []const u8,
    bytes: u32,
    text_hash: u128,
    /// Bytes of the file whose lines are known, in order. Of a file that
    /// was read they are the first byte of every line; of one made of
    /// facts, where each fact is.
    lines: []const LineAt,

    pub const LineAt = struct { at: u32, line: u32 };

    /// The line of the byte `at`, which is one the lines are known for.
    pub fn line_of(source: *const Source, at: u32) u32 {
        const after = std.sort.upperBound(LineAt, source.lines, at, struct {
            fn order(wanted: u32, known: LineAt) std.math.Order {
                return std.math.order(wanted, known.at);
            }
        }.order);
        assert(after > 0);
        return source.lines[after - 1].line;
    }
};

/// What an emitter asks of a function's code, read of it once.
pub const Read = struct {
    /// Of a `[handle]`: whether it may write, as far as its code says. Else false.
    may_write: bool,
    /// Of a function in TypeScript. Else false.
    asynchronous: bool,
    /// Of a Zig action beside the server: `zig_phases.context_type`.
    context_type: ?[]const u8,
};

/// The lists of `project`, whose files are `paths` in the order the lists
/// are to have: the scan's, in which an output that is not sorted is
/// written. Of files' own facts alone (`facts.facts_own`) no prefetch has a
/// plan yet: `annotation_zig_plan.plans_join` makes it of these lists.
pub fn scan_of_project(
    arena: std.mem.Allocator,
    project: *const facts.Project,
    paths: []const []const u8,
) error{OutOfMemory}!Scan {
    assert(paths.len == project.files.len);
    facts.files_check(project.files);
    var lists: Lists = .{
        .arena = arena,
        .zig = project.options.zig,
        .annotations = std.ArrayList(Annotation).init(arena),
        .reads = std.ArrayList(Read).init(arena),
        .targets = std.ArrayList(WorkerTarget).init(arena),
        .statuses = std.ArrayList(OperationStatuses).init(arena),
    };
    const sources = try arena.alloc(Source, paths.len);
    for (paths, sources, 0..) |path, *source, index| {
        const file = for (project.files) |*file| {
            if (std.mem.eql(u8, file.path, path)) break file;
        } else unreachable; // They are as many, and no path is there twice.
        source.* = .{
            .path = file.path,
            .bytes = file.bytes,
            .text_hash = file.text_hash,
            .lines = try lines_of(arena, file.facts),
        };
        try lists.file_take(file, @intCast(index));
    }
    return .{
        .sources = sources,
        .annotations = lists.annotations.items,
        .reads = lists.reads.items,
        .targets = lists.targets.items,
        .statuses = lists.statuses.items,
        .registry = project.registry,
        .options = project.options,
    };
}

/// Where each fact is, in order.
fn lines_of(arena: std.mem.Allocator, list: []const Fact) ![]const Source.LineAt {
    const lines = try arena.alloc(Source.LineAt, list.len);
    for (list, lines) |fact, *line| line.* = .{ .at = fact.start, .line = fact.line };
    std.mem.sort(Source.LineAt, lines, {}, struct {
        fn less(_: void, a: Source.LineAt, b: Source.LineAt) bool {
            return a.at < b.at;
        }
    }.less);
    return lines;
}

const Lists = struct {
    arena: std.mem.Allocator,
    zig: @FieldType(facts.Options, "zig"),
    annotations: std.ArrayList(Annotation),
    reads: std.ArrayList(Read),
    targets: std.ArrayList(WorkerTarget),
    statuses: std.ArrayList(OperationStatuses),

    /// The annotations of one file, each with the facts that follow it up
    /// to the next one.
    fn file_take(lists: *Lists, file: *const facts.File, file_index: u16) !void {
        // All that is counted on below: what is taken out of a list with
        // `.?` or `unreachable` is there, or is not, because of this.
        assert(takeable(file.facts));
        const own = facts.facts_own(file.facts);
        var start: usize = 0;
        while (start < own.len) {
            if (own[start].kind != .annotation) {
                assert(listed_nowhere(own[start].kind));
                start += 1;
                continue;
            }
            var end = start + 1;
            while (end < own.len) : (end += 1) {
                if (own[end].kind == .annotation) break;
            }
            var taker: Taker = .{
                .lists = lists,
                .ann = lists.annotation_take(file, &own[start], file_index),
                .queries = std.ArrayList(Taker.Query).init(lists.arena),
                .keys = std.ArrayList(facts.Key).init(lists.arena),
                .statuses = std.ArrayList([]const u8).init(lists.arena),
                .places = std.ArrayList(Span).init(lists.arena),
                .fields = std.ArrayList(RouteTrace.Field).init(lists.arena),
            };
            for (own[start + 1 .. end], start + 1..) |*fact, seq| {
                try taker.take(file.facts, fact, @intCast(seq));
            }
            try taker.finish();
            start = end;
        }
    }

    fn annotation_take(
        lists: *const Lists,
        file: *const facts.File,
        fact: *const Fact,
        file_index: u16,
    ) Annotation {
        const annotation = facts.annotation_of(fact);
        return .{
            .phase = switch (fact.lifecycle) {
                .route => .translate,
                .prefetch => .prefetch,
                .handle => .execute,
                .render => .render,
                .worker => .worker,
                .cron => .cron,
                .none => unreachable,
            },
            .operation = fact.action,
            .file = file.path,
            .line = fact.line,
            .file_index = file_index,
            .span = span_of(fact),
            .binding = switch (annotation.binds) {
                // Its function's fact is next (`Taker.take`).
                .function, .none => .none,
                .skipped => .skipped,
                .refused => .refused,
            },
            .zig_in_process = switch (file.language) {
                .typescript, .sql => false,
                .zig => lists.zig == .process,
                .rust => true,
            },
            .directive_refused = annotation.comment_refused,
        };
    }
};

fn span_of(fact: *const Fact) Span {
    return .{ .start = fact.start, .end = fact.end };
}

/// One annotation, while its facts are read.
const Taker = struct {
    lists: *Lists,
    ann: Annotation,
    read: Read = .{ .may_write = false, .asynchronous = false, .context_type = null },
    queries: std.ArrayList(Query),
    keys: std.ArrayList(facts.Key),
    statuses: std.ArrayList([]const u8),
    places: std.ArrayList(Span),
    /// The fields of the data a route gives.
    fields: std.ArrayList(RouteTrace.Field),

    const Query = struct {
        query: PrefetchQuery,
        server_params: []const ServerParam,
    };

    fn take(taker: *Taker, list: []const Fact, fact: *const Fact, seq: u32) !void {
        const ann = &taker.ann;
        switch (fact.kind) {
            .directive => try taker.directive_take(fact),
            .mutation => taker.read.may_write = switch (facts.mutation_of(fact)) {
                .yes, .unknown => true,
                .no => false,
            },
            .function => {
                const function = facts.function_of(fact);
                const header_end = function.body_start - @intFromBool(!function.expression);
                taker.read.asynchronous = function.asynchronous;
                ann.binding = .{
                    .function = .{
                        .name = function.name,
                        .line = fact.line,
                        // The `;` after a body is not kept: nothing asks for it.
                        .declaration = span_of(fact),
                        .header = .{ .start = fact.start, .end = header_end },
                        .body = .{ .start = function.body_start, .end = fact.end },
                        .body_kind = if (function.expression) .expression else .block,
                    },
                };
                var plans = facts.facts_under(list, .plan, seq);
                if (plans.next()) |plan| {
                    ann.two_trips = switch (facts.plan_of(plan)) {
                        .one_trip => null,
                        inline else => |tag| @field(TwoTrips, @tagName(tag)),
                    };
                    var queries = facts.facts_under(list, .query, plans.seq());
                    while (queries.next()) |query| {
                        const taken = try taker.query_take(list, query, queries.seq());
                        try taker.queries.append(taken);
                    }
                }
            },
            .asked => try taker.asked_take(list, fact, seq),
            .route_value => try taker.route_value_take(list, fact),
            .declared => {
                const declared = facts.declared_of(fact);
                if (declared.what == .context_type) taker.read.context_type = declared.name;
            },
            .status => {
                try taker.statuses.append(facts.status_of(fact).name);
                try taker.places.append(span_of(fact));
            },
            .call => {
                const call = facts.call_of(fact);
                if (call.what != .action) return;
                try taker.target_add(call.name, false, span_of(fact));
            },
            .plan, .server_parameter => unreachable, // `facts_own`.
            .query, .parameter => {}, // Taken with what the prefetch asks.
            .key => switch (list[fact.under].kind) {
                .function => try taker.keys.append(facts.key_of(fact)),
                .query => {}, // Taken with its query.
                else => unreachable,
            },
            .annotation => unreachable, // `file_take` cut before it.
            .import, .use => {}, // `listed_nowhere`.
            .table, .column, .constraint, .index, .migration => {},
            .numbered => unreachable, // Of no file.
        }
    }

    fn asked_take(taker: *Taker, list: []const Fact, fact: *const Fact, seq: u32) !void {
        const ann = &taker.ann;
        ann.asked = switch (facts.asked_of(fact)) {
            .queries => queries: {
                var queries = std.ArrayList(PrefetchQuery).init(taker.lists.arena);
                var given = facts.facts_under(list, .query, seq);
                while (given.next()) |query| {
                    const taken = try taker.query_take(list, query, given.seq());
                    try queries.append(taken.query);
                }
                break :queries .{ .one_trip = queries.items };
            },
            inline else => |why| .{ .two_trips = @field(TwoTrips, @tagName(why)) },
        };
    }

    /// The id, or the value of the field it is under.
    fn route_value_take(taker: *Taker, list: []const Fact, fact: *const Fact) !void {
        const ann = &taker.ann;
        const value = route_value_from(facts.route_value_of(fact));
        const over = &list[fact.under];
        if (over.kind == .function) {
            ann.route_gives = .{ .id = value, .body = .{ .fields = &.{} } };
            return;
        }
        const field = facts.declared_of(over);
        try taker.fields.append(.{ .name = field.name, .value = value });
    }

    fn directive_take(taker: *Taker, fact: *const Fact) !void {
        const ann = &taker.ann;
        const directive = facts.directive_of(fact);
        switch (directive.what) {
            .match => ann.route_match = .{
                .method = std.meta.stringToEnum(
                    scan_lists.RouteMatch.Method,
                    directive.name,
                ).?,
                .pattern = directive.text,
                .span = span_of(fact),
            },
            .query => {
                const match = &ann.route_match.?;
                match.query_params = try std.mem.concat(taker.lists.arena, []const u8, &.{
                    match.query_params, &.{directive.name},
                });
            },
            .parameter_hint => {
                ann.param_hints[ann.param_hint_count] = .{
                    .source = .json_array,
                    .field = directive.name,
                    .subfield = directive.text,
                };
                ann.param_hint_count += 1;
            },
            .timeout => ann.timeout_ms = directive.duration_ms,
            .failed => {
                ann.failed = directive.name;
                ann.failed_span = span_of(fact);
                try taker.target_add(directive.name, true, span_of(fact));
            },
            .every => ann.every_ms = directive.duration_ms,
            .live => ann.live = true,
        }
    }

    fn target_add(taker: *Taker, operation: []const u8, failure: bool, site: Span) !void {
        try taker.lists.targets.append(.{
            .worker = taker.ann.operation,
            .operation = operation,
            .failure = failure,
            .site = site,
        });
    }

    fn query_take(taker: *Taker, list: []const Fact, fact: *const Fact, seq: u32) !Query {
        const arena = taker.lists.arena;
        const query = facts.query_of(fact);
        var params = std.ArrayList(ParamSpec).init(arena);
        var given = facts.facts_under(list, .parameter, seq);
        while (given.next()) |parameter| {
            try params.append(spec_of_parameter(facts.parameter_of(parameter)));
        }
        var server_params = std.ArrayList(ServerParam).init(arena);
        var taken = facts.facts_under(list, .server_parameter, seq);
        while (taken.next()) |parameter| {
            try server_params.append(server_of_parameter(facts.server_parameter_of(parameter)));
        }
        var keys = facts.facts_under(list, .key, seq);
        const key = facts.key_of(keys.next().?);
        return .{
            .query = .{
                .sql = query.sql,
                .mode = switch (query.gives) {
                    .row => .query,
                    .list => .query_all,
                    .write => unreachable, // A prefetch writes nothing.
                },
                .params = params.items,
                .key = key.name,
            },
            .server_params = server_params.items,
        };
    }

    fn finish(taker: *Taker) !void {
        const arena = taker.lists.arena;
        const ann = &taker.ann;
        const queries = try arena.alloc(PrefetchQuery, taker.queries.items.len);
        const server_queries = try arena.alloc([]const ServerParam, queries.len);
        for (taker.queries.items, queries, server_queries) |*from, *query, *server_query| {
            query.* = from.query;
            server_query.* = from.server_params;
        }
        ann.prefetch_queries = queries;
        ann.prefetch_server_queries = server_queries;
        const keys = try arena.alloc(PrefetchKey, taker.keys.items.len);
        for (taker.keys.items, keys) |from, *key| {
            key.* = .{ .key = from.name, .mode = switch (from.gives) {
                .row => .query,
                .list => .query_all,
            } };
        }
        ann.prefetch_keys = keys;
        if (ann.route_gives) |*gives| gives.body = .{ .fields = taker.fields.items };
        if (ann.phase == .execute) try taker.lists.statuses.append(.{
            .operation = ann.operation,
            .statuses = taker.statuses.items,
            .places = taker.places.items,
        });
        try taker.lists.annotations.append(ann.*);
        try taker.lists.reads.append(taker.read);
    }
};

fn spec_of_parameter(parameter: facts.Parameter) ParamSpec {
    return .{
        .source = switch (parameter.source) {
            .id => .id,
            .body_field => .body_field,
            .literal => .literal_int,
            .body_list => .body_json_array,
            .now => .now,
            .visitor => .visitor,
            .user => .user,
            .not_followed => unreachable, // Then it takes two trips.
        },
        .field = parameter.field,
        .subfield = parameter.subfield,
        .int_val = parameter.literal,
    };
}

fn server_of_parameter(parameter: facts.ServerParameter) ServerParam {
    return switch (parameter.source) {
        .path_id => .path_id,
        .path_parameter => .{ .path_param = parameter.name },
        .body_field => .{ .body_field = .{
            .field = parameter.name,
            .absent = absent_from(parameter.absent),
        } },
        .query_parameter => .{ .query_param = .{
            .name = parameter.name,
            .absent = absent_from(parameter.absent),
            .fallback = parameter.text,
        } },
        .no_id => .no_id,
        .literal => .{ .literal_int = parameter.literal },
        .body_list => .{ .body_json_array = .{
            .field = parameter.name,
            .subfield = parameter.text,
        } },
        .now => .now,
        .visitor => .visitor,
        .user => .user,
    };
}

fn route_value_from(value: facts.RouteValue) RouteValue {
    return switch (value.source) {
        .not_followed => .unknown,
        .path_parameter => .{ .path_param = value.name },
        .body_field => .{ .body_field = .{
            .field = value.name,
            .absent = absent_from(value.absent),
        } },
        .query_parameter => .{ .query_param = .{
            .name = value.name,
            .absent = absent_from(value.absent),
            .fallback = value.text,
        } },
        .no_id => .no_id,
    };
}

fn absent_from(absent: facts.ServerParameter.Absent) Absent {
    return switch (absent) {
        inline else => |tag| @field(Absent, @tagName(tag)),
    };
}

// =====================================================================
// What a list must be to be taken
// =====================================================================

/// Of a file's facts none of these is in any list: no emitter asks for them.
fn listed_nowhere(kind: facts.Kind) bool {
    return switch (kind) {
        .import, .use => true,
        .table, .column, .constraint, .index, .migration => true,
        else => false,
    };
}

/// Whether the lists can be made of one file's facts: everything the taker
/// counts on and `facts.json_read` does not ask. `list` is one that
/// `json_read` gave, or that a reader made. False is a list no reader makes,
/// which is refused where it comes in from outside, and a mistake here.
pub fn takeable(list: []const Fact) bool {
    if (!parts_takeable(list)) return false;
    var first: ?u32 = null;
    for (list, 0..) |*fact, at| {
        const seq: u32 = @intCast(at);
        if (listed_nowhere(fact.kind)) continue;
        if (fact.kind == .annotation) {
            // Its phase.
            if (fact.lifecycle == .none) return false;
            if (!annotation_takeable(list, seq)) return false;
            first = seq;
            continue;
        }
        // Everything else is of an annotation: under it or under a fact of
        // it. Of a plan's, which are after all annotations, that holds by
        // what it is under.
        if (fact.under == facts.none) return false;
        const over = &list[fact.under];
        if (!std.mem.eql(u8, fact.action, over.action)) return false;
        if (fact.under < (first orelse return false) and !of_plan(list, fact)) return false;
        if (!fact_takeable(list, fact, seq)) return false;
    }
    return true;
}

/// The project's part is after the file's own, and holds what a plan has
/// under it and nothing else (`facts.facts_own`).
fn parts_takeable(list: []const Fact) bool {
    const own = for (list, 0..) |*fact, seq| {
        if (fact.kind == .plan) break seq;
    } else list.len;
    for (list[0..own]) |*fact| if (fact.kind == .server_parameter) return false;
    for (list[own..]) |*fact| {
        if (fact.kind != .plan and !of_plan(list, fact)) return false;
    }
    return true;
}

/// A plan, a query under one, or what is under such a query.
fn of_plan(list: []const Fact, fact: *const Fact) bool {
    return switch (fact.kind) {
        .plan => true,
        .query => list[fact.under].kind == .plan,
        .parameter, .server_parameter, .key => {
            const over = &list[fact.under];
            return over.kind == .query and list[over.under].kind == .plan;
        },
        else => false,
    };
}

/// The phase a fact is of: its annotation's.
fn phase_of(list: []const Fact, fact: *const Fact) facts.Lifecycle {
    var over = fact;
    // Ends: each turn goes to an earlier fact (`facts.json_read`).
    while (over.under != facts.none) over = &list[over.under];
    return over.lifecycle;
}

/// What is under an annotation, of itself.
fn annotation_takeable(list: []const Fact, seq: u32) bool {
    // It binds a function exactly when it has one.
    const bound = facts.annotation_of(&list[seq]).binds == .function;
    if (count_under(list, .function, seq) != @intFromBool(bound)) return false;

    var directives = facts.facts_under(list, .directive, seq);
    var matched = false;
    var hints: u32 = 0;
    while (directives.next()) |fact| {
        const directive = facts.directive_of(fact);
        switch (directive.what) {
            .match => {
                if (matched) return false;
                matched = true;
                const Method = scan_lists.RouteMatch.Method;
                if (std.meta.stringToEnum(Method, directive.name) == null) return false;
            },
            // A `// query` is added to the match before it.
            .query => if (!matched) return false,
            .parameter_hint => {
                hints += 1;
                if (hints > scan_lists.max_annotation_param_hints) return false;
            },
            // It is the first action its worker names.
            .failed => {
                if (list[seq].lifecycle != .worker) return false;
                if (called_before(list, seq, directives.seq())) return false;
            },
            .timeout, .every, .live => {},
        }
    }
    return true;
}

/// Whether a worker names an action before the fact at `end`.
fn called_before(list: []const Fact, annotation: u32, end: u32) bool {
    for (list[annotation..end]) |*fact| {
        if (fact.kind != .call) continue;
        if (facts.call_of(fact).what == .action) return true;
    }
    return false;
}

fn fact_takeable(list: []const Fact, fact: *const Fact, seq: u32) bool {
    const phase = phase_of(list, fact);
    return switch (fact.kind) {
        .directive, .mutation => true,
        .function => count_under(list, .plan, seq) <= 1 and
            count_under(list, .asked, seq) <= 1 and
            count_under(list, .route_value, seq) <= 1 and
            keys_takeable(list, seq),
        .status => phase == .handle,
        .call => facts.call_of(fact).what != .action or phase == .worker,
        // Queries only where it says so.
        .plan => phase == .prefetch and
            (facts.plan_of(fact) == .one_trip or count_under(list, .query, seq) == 0),
        .asked => phase == .prefetch and
            (facts.asked_of(fact) == .queries or count_under(list, .query, seq) == 0),
        .query => query_takeable(list, fact, seq),
        // A prefetch that has one says so, and no query.
        .parameter => facts.parameter_of(fact).source != .not_followed,
        .server_parameter => of_plan(list, fact),
        .key => phase == .prefetch,
        .declared => facts.declared_of(fact).what != .data_field or
            (phase == .route and count_under(list, .route_value, seq) == 1),
        .route_value => phase == .route and route_value_takeable(list, fact, seq),
        .annotation => unreachable, // `takeable` asked it.
        .import, .use => unreachable, // `listed_nowhere`.
        .table, .column, .constraint, .index, .migration, .numbered => unreachable,
    };
}

/// The names a prefetch returns, in their order, none left out.
fn keys_takeable(list: []const Fact, function: u32) bool {
    var keys = facts.facts_under(list, .key, function);
    var order: u32 = 0;
    while (keys.next()) |key| : (order += 1) {
        if (facts.key_of(key).order != order) return false;
    }
    return true;
}

fn query_takeable(list: []const Fact, fact: *const Fact, seq: u32) bool {
    const query = facts.query_of(fact);
    // A prefetch writes nothing.
    if (query.gives == .write) return false;
    const values = query.values orelse return false;
    if (count_under(list, .parameter, seq) != values) return false;
    // Where the server takes each from is the plan's to say, of all of them.
    const planned = list[fact.under].kind == .plan;
    if (count_under(list, .server_parameter, seq) != if (planned) values else 0) return false;
    return count_under(list, .key, seq) == 1;
}

/// The id, or the value of a field of the data, which is after the id.
fn route_value_takeable(list: []const Fact, fact: *const Fact, seq: u32) bool {
    const over = &list[fact.under];
    if (over.kind == .function) return true;
    if (facts.declared_of(over).what != .data_field) return false;
    var ids = facts.facts_under(list, .route_value, over.under);
    _ = ids.next() orelse return false;
    return ids.seq() < seq;
}

fn count_under(list: []const Fact, kind: facts.Kind, under: u32) u32 {
    var count: u32 = 0;
    var given = facts.facts_under(list, kind, under);
    while (given.next()) |_| count += 1;
    return count;
}
