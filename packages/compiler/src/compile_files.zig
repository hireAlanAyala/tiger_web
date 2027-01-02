//! The generated files of a sealed build, made of its readings (each file's
//! facts, which number each action has, and what follows from more than one
//! file) and of one text, how the project is built. What a caller can have
//! wrong in them is an answer here. What holds of every build is asserted.
//!
//! Only `std` and its neighbours are imported: `seal_build` takes this file,
//! and so does what sends it the texts.

const std = @import("std");
const assert = std.debug.assert;

const emit = @import("compile_emit.zig");
const facts = @import("compile_facts.zig");
const limits = @import("limits.zig");
const take = @import("compile_take.zig");

/// The text of `:options`, as JSON: what is in no source file and decides an
/// output. Where the project's Zig runs is the build's own (`builds.zig`).
pub const Options = struct {
    /// `body_max` of `.framework`. Null: the framework's own.
    body_max: ?u32,
    /// The folder the project file is written to, from the project's.
    folder: []const u8,
};

pub const Given = struct {
    /// Sorted by path, each with its own facts alone.
    files: []const facts.File,
    zig: @FieldType(facts.Options, "zig"),
    /// The facts of `:operations`.
    operations: []const facts.Fact,
    options: []const u8,
    plans: []const Plan,
};

/// What follows from more than one file, of each file that has any: its path,
/// and the facts `facts.plan_apart` gives.
pub const Plan = struct { path: []const u8, facts: []const facts.Fact };

pub const Made = union(enum) {
    made: emit.Texts,
    /// The options or a plan is not what it is to be.
    input_damaged,
    not_emittable: emit.Unemittable,
    too_large,
};

/// The files of the build, or why it has none.
pub fn files_make(arena: std.mem.Allocator, given: *const Given) error{OutOfMemory}!Made {
    for (given.files) |*file| assert(facts.facts_own(file.facts).len == file.facts.len);
    const options = options_read(arena, given.options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InputDamaged => return .input_damaged,
    };
    const registry = try arena.alloc(facts.Numbered, given.operations.len);
    for (given.operations, registry) |*fact, *numbered| numbered.* = facts.numbered_of(fact);
    const files = plans_join(arena, given.files, given.plans) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InputDamaged => return .input_damaged,
    };
    facts.files_check(files);
    const paths = try arena.alloc([]const u8, files.len);
    for (files, paths) |*file, *path| path.* = file.path;
    const scan = try take.scan_of_project(arena, &.{
        .files = files,
        .registry = registry,
        .options = .{ .body_max = options.body_max, .zig = given.zig, .development = false },
    }, paths);
    // `/` is the project's folder: no path of a build climbs out of it
    // (`limits.path_valid`).
    const folder: emit.Folder = .{ .path = options.folder, .root = "/" };
    const input = switch (try emit.input_of_scan(arena, &scan, folder)) {
        .input => |input| input,
        .refused => |why| return .{ .not_emittable = why },
    };
    const texts = try emit.texts_of(arena, &input);
    assert(texts.project.len > 0);
    assert(texts.manifest.len > 0);
    if (texts.project.len + texts.manifest.len > limits.outputs_bytes_max) return .too_large;
    return .{ .made = texts };
}

const InputError = error{ OutOfMemory, InputDamaged };

fn options_read(arena: std.mem.Allocator, text: []const u8) InputError!Options {
    const options = std.json.parseFromSliceLeaky(Options, arena, text, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InputDamaged,
        };
    if (!limits.path_valid(options.folder)) return error.InputDamaged;
    return options;
}

/// The facts of `:operations`, of the text `operations.json` holds: in the
/// order of the numbers. What the numbers and the names must be is asked of
/// them as a whole (`emit.emittable`).
pub fn operations_read(
    arena: std.mem.Allocator,
    text: []const u8,
) InputError![]const facts.Fact {
    const json = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InputDamaged,
    };
    if (json != .object) return error.InputDamaged;
    const list = try arena.alloc(facts.Fact, json.object.count());
    for (list, json.object.keys(), json.object.values()) |*fact, name, value| {
        if (value != .integer) return error.InputDamaged;
        if (name.len == 0) return error.InputDamaged;
        fact.* = facts.numbered_fact(facts.place_none, .{
            .name = name,
            .value = std.math.cast(u16, value.integer) orelse return error.InputDamaged,
        });
    }
    std.mem.sort(facts.Fact, list, {}, struct {
        fn less(_: void, a: facts.Fact, b: facts.Fact) bool {
            return a.number < b.number;
        }
    }.less);
    return list;
}

/// `files`, each with the plan that is of it. Both are sorted by path.
fn plans_join(
    arena: std.mem.Allocator,
    files: []const facts.File,
    plans: []const Plan,
) InputError![]const facts.File {
    const whole = try arena.dupe(facts.File, files);
    var next: usize = 0;
    for (plans, 0..) |*plan, index| {
        if (index > 0) assert(std.mem.lessThan(u8, plans[index - 1].path, plan.path));
        const file = while (next < whole.len) {
            next += 1;
            if (std.mem.eql(u8, whole[next - 1].path, plan.path)) break &whole[next - 1];
        } else unreachable; // Of a file of the build, as whoever gives them asked.
        const own = file.facts.len;
        file.facts = facts.plan_join(arena, file.facts, plan.facts) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FactsDamaged => return error.InputDamaged,
        };
        if (file.facts.len == own) return error.InputDamaged;
        // What it says of places in the file is of this one's.
        for (file.facts[own..]) |*fact| if (fact.end > file.bytes) return error.InputDamaged;
        if (!take.takeable(file.facts)) return error.InputDamaged;
        assert(facts.facts_own(file.facts).len == own);
    }
    return whole;
}

/// A generated file cut in its parts, each a text of its own: no character is
/// in two.
pub const PartIterator = struct {
    rest: []const u8,

    pub fn next(parts: *PartIterator) ?[]const u8 {
        if (parts.rest.len == 0) return null;
        var end = @min(parts.rest.len, limits.output_part_bytes);
        if (end < parts.rest.len) {
            // Ends within three bytes: the text is UTF-8.
            while (parts.rest[end] & 0b1100_0000 == 0b1000_0000) end -= 1;
        }
        assert(end > 0);
        const part = parts.rest[0..end];
        parts.rest = parts.rest[end..];
        return part;
    }
};

test "parts: no character is cut, and joined they are the text" {
    const size = limits.output_part_bytes;
    for ([_][]const u8{
        "a",
        "a" ** size,
        "a" ** (size + 1),
        "a" ** (size - 1) ++ "é",
        "a" ** (size - 2) ++ "é" ++ "b",
        "a" ** (size - 1) ++ "\u{1f600}" ** 20_000,
    }, [_]u32{ 1, 1, 2, 2, 2, 3 }) |text, count| {
        var joined = std.ArrayList(u8).init(std.testing.allocator);
        defer joined.deinit();

        var parts: PartIterator = .{ .rest = text };
        var counted: u32 = 0;
        while (parts.next()) |part| : (counted += 1) {
            try std.testing.expect(std.unicode.utf8ValidateSlice(part));
            try std.testing.expect(part.len <= size);
            try joined.appendSlice(part);
        }
        try std.testing.expectEqual(count, counted);
        try std.testing.expectEqualStrings(text, joined.items);
    }
}
