//! Tests of a build's generated files made of its facts
//! (`packages/compiler/src/compile_files.zig`): they are the scan's, byte
//! for byte, and whatever comes in from outside is an answer or is written,
//! and never stops what makes them.

const std = @import("std");
const testing = std.testing;
const PRNG = @import("stdx").PRNG;

const annotation_emit = @import("annotation_emit.zig");
const compile = @import("compile");
const compile_facts_scan = @import("compile_facts_scan.zig");
const scan_test = @import("compile_facts_scan_test.zig");
const take_test = @import("compile_take_test.zig");

const emit = compile.emit;
const facts = compile.facts;
const files = compile.files;
const scan = compile.scan;
const take = compile.take;
const Annotation = scan.Annotation;
const OperationEntry = scan.OperationEntry;

/// A project of the repository, by its folder of actions, and where its Zig
/// runs.
const Sample = struct { path: []const u8, zig: @FieldType(facts.Options, "zig") };

const samples = [_]Sample{
    .{ .path = "examples/ecommerce-zig/handlers", .zig = .server },
    .{ .path = "examples/first-app/src", .zig = .process },
    .{ .path = "examples/first-app-zig/src", .zig = .process },
    .{ .path = "packages/zig/kit_app/src", .zig = .process },
    .{ .path = "src/testdata/zig_workers/src", .zig = .process },
};

/// A sample as a build is given it.
const Whole = struct {
    sample: Sample,
    scan: compile_facts_scan.Scan,
    /// Sorted by path, with the plans after each file's own facts.
    read: []const facts.File,
    /// A number for every action.
    registry: []const facts.Numbered,

    fn of(arena: std.mem.Allocator, sample: Sample) !Whole {
        var reading = scan_test.Reading.init(arena);
        try reading.folder_add(sample.path);
        const held = try reading.scan(switch (sample.zig) {
            .server => .server,
            .process => .process,
        });
        var registry = std.ArrayList(facts.Numbered).init(arena);
        try registry.append(.{ .name = "root", .value = 0 });
        for (held.annotations) |*ann| {
            for (registry.items) |*before| {
                if (std.mem.eql(u8, before.name, ann.operation)) break;
            } else try registry.append(.{
                .name = ann.operation,
                .value = @intCast(registry.items.len + 1),
            });
        }
        const project = try compile_facts_scan.project_of_scan(arena, &held);
        return .{
            .sample = sample,
            .scan = held,
            .read = project.files,
            .registry = registry.items,
        };
    }

    /// As `:operations` has them.
    fn operations(whole: *const Whole, arena: std.mem.Allocator) ![]const facts.Fact {
        const list = try arena.alloc(facts.Fact, whole.registry.len);
        for (list, whole.registry) |*fact, numbered| {
            fact.* = facts.numbered_fact(facts.place_none, numbered);
        }
        return list;
    }

    fn given(whole: *const Whole, arena: std.mem.Allocator) !files.Given {
        const own = try arena.dupe(facts.File, whole.read);
        for (own) |*file| file.facts = facts.facts_own(file.facts);
        var plans = std.ArrayList(files.Plan).init(arena);
        for (whole.read) |*file| {
            const apart = try facts.plan_apart(arena, file.facts);
            if (apart.len > 0) try plans.append(.{ .path = file.path, .facts = apart });
        }
        return .{
            .files = own,
            .zig = whole.sample.zig,
            .operations = try whole.operations(arena),
            .options = "{\"body_max\":8192,\"folder\":\"examples/out/framework\"}",
            .plans = plans.items,
        };
    }
};

test "compile files: they are the scan's, byte for byte" {
    for (samples) |sample| {
        errdefer std.debug.print("{s}\n", .{sample.path});
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        const whole = try Whole.of(arena, sample);
        const made = try files.files_make(arena, &try whole.given(arena));
        try testing.expect(made == .made);

        const registry = try arena.alloc(OperationEntry, whole.registry.len);
        for (whole.registry, registry) |*from, *entry| {
            entry.* = .{ .name = from.name, .value = from.value };
        }
        const given = &whole.scan;
        emit.registry_derive_mutations(registry, given.annotations, given.reads, given.targets);
        var refused = std.ArrayList(emit.StatusRefused).init(arena);
        const statuses = try emit.statuses_collect(arena, &refused, given.statuses);
        try testing.expectEqual(0, refused.items.len);
        const project = try annotation_emit.project_zig_text(
            arena,
            given.annotations,
            registry,
            given.targets,
            statuses.items,
            8192,
            "examples/out/framework",
        );
        const tables = try emit.operation_statuses_text(arena, given.statuses, registry);
        try testing.expectEqualStrings(
            try std.mem.concat(arena, u8, &.{ project, tables }),
            made.made.project,
        );
        try testing.expectEqualStrings(
            try annotation_emit.manifest_text(
                arena,
                given.annotations,
                given.targets,
                given.statuses,
                8192,
            ),
            made.made.manifest,
        );
    }
}

// What `save_file` lets in is any list that is takeable, whoever made it. A
// few facts of one file are damaged, and the rest of the project is as it was.
test "compile files: a project that is let in is refused or written" {
    var prng = PRNG.from_seed_testing();
    var bases_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer bases_state.deinit();

    var bases: [samples.len]Whole = undefined;
    for (samples, &bases) |sample, *base| base.* = try Whole.of(bases_state.allocator(), sample);

    var refused = std.EnumArray(emit.Unemittable, u32).initFill(0);
    var written: u32 = 0;
    for (0..1500) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        const base = &bases[prng.index(bases)];
        const changed = try arena.dupe(facts.File, base.read);
        const file = &changed[prng.index(changed)];
        const text = try take_test.list_text(
            arena,
            try take_test.damaged(arena, &prng, file.facts),
        );
        file.facts = facts.json_read(arena, &.{text}) catch |err| switch (err) {
            error.FactsDamaged => continue,
            error.OutOfMemory => return err,
        };
        if (!take.takeable(file.facts)) continue;
        // Where its handlers run, and its language, follow from no fact.
        if (prng.chance(.{ .numerator = 1, .denominator = 8 })) {
            file.language = prng.enum_uniform(facts.Language);
        }
        errdefer std.debug.print("{s}: {s}\n", .{ file.path, text });
        const paths = try arena.alloc([]const u8, changed.len);
        for (changed, paths) |*one, *path| path.* = one.path;
        const lists = try take.scan_of_project(arena, &.{
            .files = changed,
            .registry = base.registry,
            .options = .{
                .body_max = null,
                .zig = if (prng.boolean()) base.sample.zig else .server,
                .development = false,
            },
        }, paths);
        const folder: emit.Folder = .{ .path = "framework", .root = "/" };
        switch (try emit.input_of_scan(arena, &lists, folder)) {
            .refused => |why| refused.getPtr(why).* += 1,
            .input => |input| {
                const texts = try emit.texts_of(arena, &input);
                try testing.expect(texts.project.len > 0);
                written += 1;
            },
        }
    }
    // Both ends are ones that lists reach.
    try testing.expect(written > 0);
    var sum: u32 = 0;
    for (refused.values) |count| sum += count;
    try testing.expect(sum > 0);
}

/// A text with a few of its bytes changed, left out, or said twice.
fn text_damaged(arena: std.mem.Allocator, prng: *PRNG, text: []const u8) ![]const u8 {
    var list = std.ArrayList(u8).init(arena);
    try list.appendSlice(text);
    for (0..prng.range_inclusive(u32, 1, 2)) |_| {
        if (list.items.len < 2) break;
        const spot = prng.index(list.items);
        switch (prng.int_inclusive(u32, 3)) {
            0 => list.items[spot] = list.items[prng.index(list.items)],
            1 => _ = list.orderedRemove(spot),
            2 => list.shrinkRetainingCapacity(spot),
            3 => {
                const tail = try arena.dupe(u8, list.items[spot..]);
                try list.appendSlice(tail);
            },
            else => unreachable,
        }
    }
    return list.items;
}

/// A list of facts damaged as a caller may have it: read back, as whoever
/// saves it reads it. Null: it is none.
fn list_damaged(
    arena: std.mem.Allocator,
    prng: *PRNG,
    list: []const facts.Fact,
) !?[]const facts.Fact {
    const text = try take_test.list_text(arena, try take_test.damaged(arena, prng, list));
    return facts.json_read(arena, &.{text}) catch |err| switch (err) {
        error.FactsDamaged => null,
        error.OutOfMemory => err,
    };
}

test "compile files: damaged numbers, options and plans are refused or written" {
    var prng = PRNG.from_seed_testing();
    var bases_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer bases_state.deinit();

    const bases_arena = bases_state.allocator();
    var bases: [samples.len]files.Given = undefined;
    for (samples, &bases) |sample, *base| {
        const whole = try Whole.of(bases_arena, sample);
        base.* = try whole.given(bases_arena);
    }
    var ends = std.EnumArray(std.meta.Tag(files.Made), u32).initFill(0);
    for (0..900) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        var given = bases[prng.index(bases)];
        switch (prng.int_inclusive(u32, 3)) {
            0 => {
                const list = try list_damaged(arena, &prng, given.operations) orelse continue;
                // As `save_file` lets them in.
                for (list) |*fact| {
                    if (fact.kind != .numbered) break;
                } else given.operations = list;
            },
            1 => given.options = try text_damaged(arena, &prng, given.options),
            2, 3 => |which| {
                if (given.plans.len == 0) continue;
                const plans = try arena.dupe(files.Plan, given.plans);
                given.plans = plans;
                const plan = &plans[prng.index(plans)];
                if (which == 2) {
                    plan.facts = try list_damaged(arena, &prng, plan.facts) orelse continue;
                } else {
                    // Another file's, and what it says of places is of that one.
                    plan.facts = plans[prng.index(plans)].facts;
                }
            },
            else => unreachable,
        }
        ends.getPtr(try files.files_make(arena, &given)).* += 1;
    }
    try testing.expect(ends.get(.made) > 0);
    try testing.expect(ends.get(.input_damaged) > 0);
    try testing.expect(ends.get(.not_emittable) > 0);
}

test "compile files: a plan is put back where it was, and nowhere else" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var plans: u32 = 0;
    for (samples) |sample| {
        const whole = try Whole.of(arena, sample);
        for (whole.read) |*file| {
            const own = facts.facts_own(file.facts);
            const apart = try facts.plan_apart(arena, file.facts);
            try testing.expectEqualDeep(file.facts, try facts.plan_join(arena, own, apart));
            if (apart.len == 0) continue;
            plans += 1;
            const moved = try arena.dupe(facts.Fact, apart);
            // Its function is 0, an annotation, or is past the file's own.
            for ([_]i64{ 0, @intCast(own.len), std.math.maxInt(u32) }) |number| {
                moved[0].number = number;
                try testing.expectError(
                    error.FactsDamaged,
                    facts.plan_join(arena, own, moved),
                );
            }
        }
    }
    try testing.expect(plans > 0);

    // The numbers, in their order, whatever order they are written in.
    const list = try files.operations_read(arena, "{\"root\":0,\"b\":7,\"a\":2}");
    try testing.expectEqual(3, list.len);
    for (list, [_]facts.Numbered{
        .{ .name = "root", .value = 0 },
        .{ .name = "a", .value = 2 },
        .{ .name = "b", .value = 7 },
    }) |*fact, numbered| try testing.expectEqualDeep(numbered, facts.numbered_of(fact));
    for ([_][]const u8{
        "",            "[]",            "{\"a\":1",   "{\"a\":\"1\"}",
        "{\"\":1}",    "{\"a\":65536}", "{\"a\":-1}", "{\"a\":1,\"a\":2}",
        "{\"a\":1.5}",
    }) |text| try testing.expectError(error.InputDamaged, files.operations_read(arena, text));
}

// =====================================================================
// Each condition, by itself
// =====================================================================

fn annotation(phase: scan.Phase, operation: []const u8) Annotation {
    return .{
        .phase = phase,
        .operation = operation,
        .file = "src/a.zig",
        .line = 1,
        .file_index = 0,
        .span = .{ .start = 0, .end = 1 },
        .binding = if (phase == .cron) .none else .{ .function = .{
            .name = "one",
            .line = 2,
            .declaration = .{ .start = 1, .end = 3 },
            .header = .{ .start = 1, .end = 2 },
            .body = .{ .start = 2, .end = 3 },
            .body_kind = .block,
        } },
        .zig_in_process = true,
    };
}

fn worker(operation: []const u8) Annotation {
    var ann = annotation(.worker, operation);
    ann.timeout_ms = 1000;
    ann.failed = "charge_failed";
    return ann;
}

fn native(phase: scan.Phase) Annotation {
    var ann = annotation(phase, "get_order");
    ann.zig_in_process = false;
    return ann;
}

fn target(operation: []const u8, failure: bool) scan.WorkerTarget {
    return .{
        .worker = "charge",
        .operation = operation,
        .failure = failure,
        .site = .{ .start = 0, .end = 1 },
    };
}

const registry_good = [_]OperationEntry{
    .{ .name = "root", .value = 0, .mutation = false },
    .{ .name = "get_order", .value = 1, .mutation = false },
    .{ .name = "charge", .value = 2, .worker = true },
    .{ .name = "charge_failed", .value = 3, .submitted = true },
    .{ .name = "charged", .value = 5, .submitted = true },
};

const input_good: emit.Input = .{
    .annotations = &.{ annotation(.translate, "get_order"), worker("charge") },
    .registry = &registry_good,
    .targets = &.{ target("charge_failed", true), target("charged", false) },
    .statuses = &.{"ok"},
    .op_statuses = &.{.{ .operation = "get_order", .statuses = &.{"ok"} }},
    .body_max = null,
    .folder = .{ .path = "framework", .root = "/" },
};

fn registry_with(comptime at: usize, comptime entry: OperationEntry) []const OperationEntry {
    comptime var registry = registry_good;
    registry[at] = entry;
    const made = registry;
    return &made;
}

/// The good input with one annotation more.
fn and_one(comptime ann: Annotation) []const Annotation {
    return input_good.annotations ++ &[_]Annotation{ann};
}

fn changed_from(
    comptime ann: Annotation,
    comptime field: []const u8,
    comptime value: @FieldType(Annotation, field),
) Annotation {
    var made = ann;
    @field(made, field) = value;
    return made;
}

const route = annotation(.translate, "get_order");
const handle = annotation(.execute, "get_order");
const reads = annotation(.prefetch, "get_order");
const phases = [_]Annotation{
    native(.translate), native(.prefetch), native(.execute), native(.render),
};
const skipped = changed_from(native(.execute), "binding", .skipped);
const unwritten: Annotation = changed_from(native(.render), "file", "src/a.ts");
const calls_most = [_]scan.WorkerTarget{target("charged", false)} ** 2;

const cases = [_]Change{
    .{ .why = null, .field = .{ .body_max = 1024 } },
    .{ .why = null, .field = .{ .body_max = 65_535 } },
    .{ .why = .body_max, .field = .{ .body_max = 1023 } },
    .{ .why = .body_max, .field = .{ .body_max = 65_536 } },
    .{ .why = .registry_root, .field = .{ .registry = &.{} } },
    .{ .why = .registry_root, .field = .{ .registry = registry_with(0, .{
        .name = "roots",
        .value = 0,
        .mutation = false,
    }) } },
    .{ .why = .registry_root, .field = .{ .registry = registry_good[1..] } },
    .{ .why = .registry_root, .field = .{ .registry = registry_with(0, .{
        .name = "root",
        .value = 0,
    }) } },
    .{ .why = .registry_root, .field = .{ .registry = registry_with(0, .{
        .name = "root",
        .value = 0,
        .mutation = false,
        .worker = true,
    }) } },
    .{ .why = .registry_root, .field = .{ .registry = registry_with(0, .{
        .name = "root",
        .value = 1,
        .mutation = false,
    }) } },
    .{ .why = .registry_order, .field = .{ .registry = registry_with(3, .{
        .name = "charge_failed",
        .value = 2,
        .submitted = true,
    }) } },
    .{ .why = null, .field = .{ .registry = registry_with(4, .{
        .name = "charged",
        .value = 1000,
        .submitted = true,
    }) } },
    .{ .why = .registry_order, .field = .{ .registry = registry_with(4, .{
        .name = "charged",
        .value = 1001,
        .submitted = true,
    }) } },
    .{ .why = .registry_name, .field = .{ .registry = registry_with(1, .{
        .name = "getOrder",
        .value = 1,
    }) } },
    .{ .why = .registry_name, .field = .{ .registry = registry_with(4, .{
        .name = "charge",
        .value = 5,
    }) } },
    .{ .why = .status, .field = .{ .statuses = &.{} } },
    .{ .why = null, .field = .{ .statuses = &(.{"ok"} ++ .{"no"} ** 999) } },
    .{ .why = .status, .field = .{ .statuses = &(.{"ok"} ++ .{"no"} ** 1000) } },
    .{ .why = .status, .field = .{ .op_statuses = &.{.{
        .operation = "get_order",
        .statuses = &.{ "ok", "" },
    }} } },
    .{ .why = .status, .field = .{ .op_statuses = &.{.{
        .operation = "get_order",
        .statuses = &.{"from_string"},
    }} } },
    .{ .why = .action_unnumbered, .field = .{
        .annotations = and_one(annotation(.translate, "other")),
    } },
    .{ .why = .file_language, .field = .{
        .annotations = and_one(changed_from(route, "file", "src/a.sql")),
    } },
    .{ .why = null, .field = .{
        .annotations = and_one(changed_from(route, "file", "src/a.js")),
    } },
    .{ .why = .route_pattern, .field = .{
        .annotations = and_one(changed_from(route, "route_match", .{
            .method = .get,
            .pattern = "orders",
            .span = .{ .start = 0, .end = 1 },
        })),
    } },
    .{ .why = .route_pattern, .field = .{
        .annotations = and_one(changed_from(route, "route_match", .{
            .method = .get,
            .pattern = "",
            .span = .{ .start = 0, .end = 1 },
        })),
    } },
    .{ .why = null, .field = .{
        .annotations = and_one(changed_from(handle, "binding", .skipped)),
    } },
    .{ .why = .binding, .field = .{
        .annotations = and_one(changed_from(route, "binding", .skipped)),
    } },
    .{ .why = .binding, .field = .{
        .annotations = and_one(changed_from(route, "binding", .none)),
    } },
    .{ .why = .binding, .field = .{
        .annotations = and_one(changed_from(route, "binding", .refused)),
    } },
    .{ .why = .binding, .field = .{
        .annotations = and_one(changed_from(route, "line", 2)),
    } },
    .{ .why = .binding, .field = .{
        .annotations = and_one(changed_from(route, "phase", .cron)),
    } },
    .{ .why = .directive_missing, .field = .{
        .annotations = and_one(changed_from(worker("charge"), "timeout_ms", null)),
    } },
    .{ .why = .directive_missing, .field = .{
        .annotations = and_one(changed_from(worker("charge"), "failed", null)),
    } },
    .{ .why = .directive_missing, .field = .{
        .annotations = and_one(annotation(.cron, "get_order")),
    } },
    .{ .why = null, .field = .{
        .annotations = and_one(changed_from(
            annotation(.cron, "get_order"),
            "every_ms",
            60_000,
        )),
    } },
    .{ .why = .worker_scheduled, .field = .{
        .annotations = and_one(changed_from(annotation(.cron, "charge"), "every_ms", 60_000)),
    } },
    .{ .why = null, .field = .{
        .annotations = and_one(changed_from(route, "live", true)),
    } },
    .{ .why = .live_writes, .field = .{
        .annotations = and_one(changed_from(annotation(.translate, "charged"), "live", true)),
    } },
    .{ .why = .prefetch_key, .field = .{
        .annotations = and_one(changed_from(reads, "prefetch_keys", &.{
            .{ .key = "", .mode = .query },
        })),
    } },
    .{ .why = .prefetch_server_queries, .field = .{
        .annotations = and_one(changed_from(reads, "prefetch_server_queries", &.{&.{}})),
    } },
    .{ .why = .worker_undeclared, .field = .{ .annotations = &.{route} } },
    .{ .why = .worker_names_other, .field = .{ .targets = &.{target("charge", false)} } },
    .{ .why = .worker_names_other, .field = .{ .targets = &.{target("get_order", false)} } },
    .{ .why = .worker_names_other, .field = .{ .targets = &.{target("other", true)} } },
    .{ .why = null, .field = .{
        .targets = &.{ target("charged", true), target("charged", false) },
    } },
    .{ .why = .worker_names_many, .field = .{ .targets = &calls_most } },
    .{ .why = null, .field = .{ .annotations = &phases ++ .{worker("charge")} } },
    .{ .why = null, .field = .{ .annotations = &(phases[0..2].* ++
        .{ skipped, phases[3], worker("charge") }) } },
    .{ .why = .native, .field = .{
        .annotations = phases[0..3] ++ .{worker("charge")},
    } },
    .{ .why = .native, .field = .{
        .annotations = phases[1..] ++ .{worker("charge")},
    } },
    .{ .why = .native, .field = .{
        .annotations = phases[0..3] ++ .{ unwritten, worker("charge") },
    } },
    // A request is not what runs on a schedule.
    .{ .why = .native, .field = .{
        .annotations = &phases ++ .{ worker("charge"), changed_from(
            annotation(.cron, "get_order"),
            "every_ms",
            60_000,
        ) },
    } },
    // The project file would be written inside of the action's file.
    .{ .why = .native, .field = .{ .folder = .{ .path = "src/a.zig/framework", .root = "/" } } },
};

test "compile files: each thing the files are written on is asked" {
    var seen = std.EnumSet(emit.Unemittable).initEmpty();
    for (&cases, 0..) |*case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        var input = input_good;
        switch (case.field) {
            inline else => |value, tag| @field(input, @tagName(tag)) = value,
        }
        if (case.field == .folder) input.annotations = &phases ++ .{worker("charge")};
        const why = try emit.emittable(arena, &input);
        try testing.expectEqual(case.why, why);
        if (why) |one| seen.insert(one) else _ = try emit.texts_of(arena, &input);
    }
    // Each answer there is was given.
    try testing.expect(seen.eql(std.EnumSet(emit.Unemittable).initFull()));
}

/// One field of the good input, and what is said of it then.
const Change = struct {
    why: ?emit.Unemittable,
    field: union(std.meta.FieldEnum(emit.Input)) {
        annotations: []const Annotation,
        registry: []const OperationEntry,
        targets: []const scan.WorkerTarget,
        statuses: []const []const u8,
        op_statuses: []const scan.OperationStatuses,
        body_max: ?u32,
        folder: emit.Folder,
    },
};

// A worker may name as many actions as it may submit, and not one more.
test "compile files: a worker names no more actions than it may" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const most = compile.limits.worker_operations_max;
    var registry = std.ArrayList(OperationEntry).init(arena);
    try registry.appendSlice(registry_good[0..4]);
    var targets = std.ArrayList(scan.WorkerTarget).init(arena);
    try targets.append(target("charge_failed", true));
    for (0..most + 1) |index| {
        const name = try std.fmt.allocPrint(arena, "act_{d}", .{index});
        try registry.append(.{
            .name = name,
            .value = @intCast(10 + index),
            .submitted = true,
        });
        try targets.append(target(name, false));
    }
    var input = input_good;
    input.registry = registry.items;
    input.targets = targets.items;
    try testing.expectEqual(.worker_names_many, try emit.emittable(arena, &input));
    input.targets = targets.items[0 .. targets.items.len - 1];
    try testing.expectEqual(null, try emit.emittable(arena, &input));
    _ = try emit.texts_of(arena, &input);
}
