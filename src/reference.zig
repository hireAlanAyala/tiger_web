//! The reference pages of the guide, written from the code:
//!
//! - docs/guide/reference-cli.md: every command and flag of
//!   `tiger-web`, the CLI's (`cli_arguments.zig`) and the server's it
//!   passes on (`server_arguments.zig`), from the structs the command
//!   line is parsed into and the text `--help` prints;
//! - docs/guide/reference-limits.md: every limit a developer can meet,
//!   from the table beside the constants (`framework/limits.zig`).
//!
//! `./zig/zig build reference`, from the repository's root, writes
//! both. `ci -- scan` runs it and fails when either differs from what
//! is committed, as it does for the build's errors
//! (`build_diagnostic_examples.zig`). The website includes both pages
//! (`site/build.py`); nothing else is a source for what they say.
//!
//! This file also holds what the pages' facts are, for the check of
//! the hand-written chapters (`docs_check.zig`): the flags, and a
//! limit's value as a reader meets it in prose.
//!
//! The help is written by hand and the structs are what is parsed, so
//! the two can disagree. They are held together here, when this file
//! is compiled: every flag of every command is named in its program's
//! help, and the help names no flag that no command takes
//! (`help_check`).

const std = @import("std");
const assert = std.debug.assert;

const cli_arguments = @import("cli_arguments.zig");
const server_arguments = @import("server_arguments.zig");
pub const limits = @import("framework/limits.zig");

const cli_path = "docs/guide/reference-cli.md";
const limits_path = "docs/guide/reference-limits.md";

/// The pages this file writes: the check of the chapters reads every
/// other page of the guide.
pub const pages = [_][]const u8{ cli_path, limits_path };

// =====================================================================
// Flags
// =====================================================================

/// A field's name as the command line spells it (`stdx.flags`: an
/// underscore is a dash).
fn flag_name(comptime field_name: []const u8) []const u8 {
    comptime {
        var name: [field_name.len]u8 = undefined;
        for (field_name, 0..) |char, index| name[index] = if (char == '_') '-' else char;
        const final = name;
        return "--" ++ &final;
    }
}

/// The flags of one command: its struct's fields before `--`.
fn command_flags(comptime Args: type) []const []const u8 {
    comptime {
        var names: []const []const u8 = &.{};
        for (@typeInfo(Args).@"struct".fields) |field| {
            if (std.mem.eql(u8, field.name, "--")) break;
            names = names ++ [_][]const u8{flag_name(field.name)};
        }
        return names;
    }
}

/// The flags of every command of a program, each once.
fn program_flags(comptime Program: type) []const []const u8 {
    comptime {
        var names: []const []const u8 = &.{};
        for (@typeInfo(Program).@"union".fields) |command| {
            for (command_flags(command.type)) |name| {
                if (!name_in(names, name)) names = names ++ [_][]const u8{name};
            }
        }
        return names;
    }
}

fn name_in(names: []const []const u8, name: []const u8) bool {
    for (names) |other| {
        if (std.mem.eql(u8, other, name)) return true;
    }
    return false;
}

const cli_flags = program_flags(cli_arguments.CLIArgs);
const server_flags = program_flags(server_arguments.Command);

/// Every flag `tiger-web` takes, the CLI's and the server's.
pub const flags: []const []const u8 = cli_flags ++ server_flags;

fn flag_char(char: u8) bool {
    return (char >= 'a' and char <= 'z') or (char >= '0' and char <= '9') or char == '-';
}

/// The flags a text names: each `--name` that begins a word.
pub const FlagIterator = struct {
    text: []const u8,
    index: usize = 0,

    pub fn next(iterator: *FlagIterator) ?[]const u8 {
        const text = iterator.text;
        while (std.mem.indexOfPos(u8, text, iterator.index, "--")) |at| {
            var end = at + 2;
            while (end < text.len and flag_char(text[end])) end += 1;
            iterator.index = end;
            // `-->`, a rule of dashes, the `--` before a sidecar's command.
            if (end == at + 2) continue;
            if (text[at + 2] < 'a' or text[at + 2] > 'z') continue;
            // Inside a longer word (`a--b`), or a longer run of dashes.
            if (at > 0 and (flag_char(text[at - 1]) or std.ascii.isAlphabetic(text[at - 1]))) {
                continue;
            }
            return text[at..end];
        }
        return null;
    }
};

/// A program's help names every flag its commands take, and no flag
/// that neither it nor `passed_on` (the commands it passes on) takes.
fn help_check(
    comptime program: []const u8,
    comptime Program: type,
    comptime passed_on: []const []const u8,
) void {
    comptime {
        @setEvalBranchQuota(2_000_000);
        const own = program_flags(Program);
        for (own) |name| {
            var named = false;
            var iterator: FlagIterator = .{ .text = Program.help };
            while (iterator.next()) |flag| {
                if (std.mem.eql(u8, flag, name)) named = true;
            }
            if (!named) {
                @compileError(program ++ ": the flag " ++ name ++
                    " is parsed and its help does not name it");
            }
        }
        var iterator: FlagIterator = .{ .text = Program.help };
        while (iterator.next()) |flag| {
            if (name_in(own, flag) or name_in(passed_on, flag)) continue;
            @compileError(program ++ ": its help names " ++ flag ++ ", which no command takes");
        }
    }
}

comptime {
    help_check("cli_arguments.zig", cli_arguments.CLIArgs, server_flags);
    help_check("server_arguments.zig", server_arguments.Command, &.{});

    // The commands the CLI passes on are the server's, all of them.
    const server_commands = @typeInfo(server_arguments.Command).@"union".fields;
    assert(cli_arguments.server_commands.len == server_commands.len);
    for (cli_arguments.server_commands, server_commands) |passed, command| {
        assert(std.mem.eql(u8, passed, command.name));
    }
}

// =====================================================================
// The command line's page
// =====================================================================

const cli_head =
    \\# Every command and flag
    \\
    \\<!-- Written by `./zig/zig build reference` from src/cli_arguments.zig
    \\and src/server_arguments.zig. Do not edit: change the flags or the
    \\help there, and build this page again. -->
    \\
    \\`tiger-web` is one command line over two programs. The CLI is the
    \\program that is handed out: it scaffolds a project, builds it and
    \\runs it in development. Every project gets a server of its own,
    \\compiled by `tiger-web build`; the server's commands are passed on to
    \\it, so they are typed the same way.
    \\
    \\Each program's help is below as `--help` prints it, then each
    \\command's flags as the program parses them. A flag is written
    \\`--name` or `--name=value`, before the arguments that have no name.
    \\
    \\
;

fn cli_write(writer: anytype) !void {
    try writer.writeAll(cli_head);
    try program_write(writer, "The CLI", cli_arguments.CLIArgs);
    try writer.writeAll("\n");
    try program_write(writer, "The project's server", server_arguments.Command);
}

fn program_write(writer: anytype, comptime title: []const u8, comptime Program: type) !void {
    try writer.print("## {s}\n\n```text\n{s}```\n", .{ title, Program.help });
    inline for (@typeInfo(Program).@"union".fields) |command| {
        try command_write(writer, command.name, command.type);
    }
}

fn command_write(writer: anytype, comptime name: []const u8, comptime Args: type) !void {
    const fields = @typeInfo(Args).@"struct".fields;
    try writer.print("\n### `tiger-web {s}`\n\n", .{name});
    comptime var named_count: usize = 0;
    comptime var positional_count: usize = 0;
    comptime var positional = false;
    comptime for (fields) |field| {
        if (std.mem.eql(u8, field.name, "--")) {
            positional = true;
        } else if (positional) {
            positional_count += 1;
        } else {
            named_count += 1;
        }
    };
    if (named_count == 0) {
        try writer.writeAll("No flags.\n");
    } else {
        try writer.writeAll("| Flag | Takes | When not given |\n|---|---|---|\n");
        inline for (fields[0..named_count]) |field| {
            try writer.print("| `{s}` | {s} | {s} |\n", .{
                comptime flag_name(field.name),
                comptime takes(field.type),
                comptime default_text(field),
            });
        }
    }
    if (positional_count > 0) {
        try writer.writeAll("\nArguments, in order:");
        inline for (fields[named_count + 1 ..]) |field| {
            const optional = comptime field.defaultValue() != null;
            try writer.print(" `<{s}>`{s}", .{ field.name, if (optional) " (optional)" else "" });
        }
        try writer.writeAll(".\n");
    } else if (positional) {
        // `--` with nothing declared after it: the rest of the line is
        // read by the command itself (a sidecar's command).
        try writer.writeAll("\nEverything after `--` is the command that runs the sidecar.\n");
    }
}

/// What a flag takes, by its type.
fn takes(comptime Field: type) []const u8 {
    comptime {
        return switch (@typeInfo(Field)) {
            .bool => "nothing",
            .int => "a number",
            .optional => |optional| takes(optional.child),
            .pointer => "text",
            .@"enum" => |info| names: {
                var text: []const u8 = "";
                for (info.fields, 0..) |field, index| {
                    text = text ++ (if (index == 0) "" else " or ") ++ "`" ++ field.name ++ "`";
                }
                break :names text;
            },
            else => @compileError("reference.zig: a flag of a type it cannot describe"),
        };
    }
}

/// What a flag or argument is when the command line does not give it.
fn default_text(comptime field: std.builtin.Type.StructField) []const u8 {
    comptime {
        const value = field.defaultValue() orelse return "required";
        return switch (@typeInfo(field.type)) {
            .bool => if (value) "on" else "off",
            .int => std.fmt.comptimePrint("{d}", .{value}),
            .optional => if (value == null) "not set" else unreachable,
            .pointer => "`" ++ value ++ "`",
            .@"enum" => "`" ++ @tagName(value) ++ "`",
            else => unreachable,
        };
    }
}

// =====================================================================
// The limits' page
// =====================================================================

const limits_head =
    \\# Every limit
    \\
    \\<!-- Written by `./zig/zig build reference` from the table in
    \\src/framework/limits.zig, whose values are the constants themselves.
    \\Do not edit: change the constant or its words there, and build this
    \\page again. -->
    \\
    \\Everything in the framework has a limit, and each is a number fixed
    \\when the server is built. Going past one is refused whole, with
    \\nothing applied and nothing cut: a build error where the build can
    \\see it, an error at the call in the SDK, and the framework's failure
    \\page from the server.
    \\
    \\Each line is one limit: what it bounds, the number, one sentence of
    \\why, and the constant's name in the framework's source, where the
    \\whole reasoning is written beside it.
    \\
;

fn limits_write(writer: anytype) !void {
    try writer.writeAll(limits_head);
    var group_last: ?limits.Group = null;
    var line_buffer: [1024]u8 = undefined;
    for (limits.met) |limit| {
        if (group_last != limit.group) {
            try writer.print("\n## {s}\n\n", .{limit.group.title()});
            group_last = limit.group;
        }
        var line = std.io.fixedBufferStream(&line_buffer);
        try line.writer().print("- **{s}:** ", .{limit.what});
        try value_write(line.writer(), limit.value, limit.unit);
        try line.writer().print(". {s} `{s}`", .{ limit.why, limit.name });
        try wrapped_write(writer, line.getWritten());
    }
}

/// A limit's value as the page says it: `21`, `4,096 bytes (4 KiB)`,
/// `5 seconds`.
pub fn value_write(writer: anytype, value: u64, unit: limits.Unit) !void {
    switch (unit) {
        .count => try grouped_write(writer, value),
        .bytes => {
            try grouped_write(writer, value);
            try writer.writeAll(if (value == 1) " byte" else " bytes");
            if (value >= 1024 * 1024 and value % (1024 * 1024) == 0) {
                try writer.print(" ({d} MiB)", .{value / (1024 * 1024)});
            } else if (value >= 1024 and value % 1024 == 0) {
                try writer.print(" ({d} KiB)", .{value / 1024});
            }
        },
        .milliseconds => {
            const units = [_]struct { u64, []const u8 }{
                .{ std.time.ms_per_day, "day" },
                .{ std.time.ms_per_hour, "hour" },
                .{ std.time.ms_per_min, "minute" },
                .{ std.time.ms_per_s, "second" },
            };
            for (units) |entry| {
                const size, const name = entry;
                if (value >= size and value % size == 0) {
                    try grouped_write(writer, value / size);
                    try writer.print(" {s}{s}", .{ name, if (value == size) "" else "s" });
                    return;
                }
            }
            try grouped_write(writer, value);
            try writer.writeAll(" ms");
        },
    }
}

/// A number with a comma between its thousands.
fn grouped_write(writer: anytype, value: u64) !void {
    var digits: [20]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{d}", .{value}) catch unreachable;
    for (text, 0..) |digit, index| {
        if (index > 0 and (text.len - index) % 3 == 0) try writer.writeByte(',');
        try writer.writeByte(digit);
    }
}

/// One list item, broken between words so that no line passes
/// `columns_max`; the lines after the first are indented under it.
fn wrapped_write(writer: anytype, text: []const u8) !void {
    const columns_max = 78;
    var column: usize = 0;
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    while (words.next()) |word| {
        if (column > 0 and column + 1 + word.len > columns_max) {
            try writer.writeAll("\n ");
            column = 1;
        }
        if (column > 0) {
            try writer.writeByte(' ');
            column += 1;
        }
        try writer.writeAll(word);
        column += word.len;
    }
    try writer.writeByte('\n');
}

/// `./zig/zig build reference`, from the repository's root.
pub fn main() !void {
    var gpa: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer assert(gpa.deinit() == .ok);

    const allocator = gpa.allocator();
    var output = std.ArrayList(u8).init(allocator);
    defer output.deinit();

    try cli_write(output.writer());
    try std.fs.cwd().writeFile(.{ .sub_path = cli_path, .data = output.items });
    output.clearRetainingCapacity();
    try limits_write(output.writer());
    try std.fs.cwd().writeFile(.{ .sub_path = limits_path, .data = output.items });
}

test "reference: a flag is its field's name with dashes" {
    try std.testing.expectEqualStrings("--failures-on-page", comptime flag_name(
        "failures_on_page",
    ));
    try std.testing.expectEqualStrings("--trace-max", comptime flag_name("trace-max"));
    try std.testing.expect(name_in(flags, "--workers"));
    try std.testing.expect(name_in(flags, "--check"));
    try std.testing.expect(!name_in(flags, "--"));
}

test "reference: the flags a text names" {
    var iterator: FlagIterator = .{
        .text = "start --port=3000 [--log-debug] -- node a--b.js --> `--db`, ---- --9 --X",
    };
    try std.testing.expectEqualStrings("--port", iterator.next().?);
    try std.testing.expectEqualStrings("--log-debug", iterator.next().?);
    try std.testing.expectEqualStrings("--db", iterator.next().?);
    try std.testing.expect(iterator.next() == null);
}

test "reference: a limit's value as the page says it" {
    const cases = [_]struct { u64, limits.Unit, []const u8 }{
        .{ 21, .count, "21" },
        .{ 16_384, .count, "16,384" },
        .{ 4096, .bytes, "4,096 bytes (4 KiB)" },
        .{ 65_535, .bytes, "65,535 bytes" },
        .{ 4_194_304, .bytes, "4,194,304 bytes (4 MiB)" },
        .{ 1_049_600, .bytes, "1,049,600 bytes (1025 KiB)" },
        .{ 130_688, .bytes, "130,688 bytes" },
        .{ 500, .milliseconds, "500 ms" },
        .{ 1_000, .milliseconds, "1 second" },
        .{ 5_000, .milliseconds, "5 seconds" },
        .{ 600_000, .milliseconds, "10 minutes" },
        .{ 86_400_000, .milliseconds, "1 day" },
        .{ 2_592_000_000, .milliseconds, "30 days" },
    };
    for (cases) |case| {
        var buffer: [64]u8 = undefined;
        var text = std.io.fixedBufferStream(&buffer);
        try value_write(text.writer(), case[0], case[1]);
        try std.testing.expectEqualStrings(case[2], text.getWritten());
    }
}

test "reference: a list item is broken between words" {
    var output = std.ArrayList(u8).init(std.testing.allocator);
    defer output.deinit();

    try wrapped_write(output.writer(), "- " ++ "word " ** 30 ++ "end");
    var lines = std.mem.splitScalar(u8, output.items, '\n');
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        try std.testing.expect(line.len <= 78);
        if (count > 0 and line.len > 0) try std.testing.expect(std.mem.startsWith(u8, line, "  "));
    }
    try std.testing.expectEqual(@as(usize, 4), count);
}
