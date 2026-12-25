//! Analyze LLVM IR to find:
//! - large memcpy calls
//! - functions with many copies due to monomorphisation and big total size
//!
//! To get a file with IR, use `-femit-llvm-ir` cli argument for `zig build-exe` or
//!
//!     $ zig build -Drelease -Demit-llvm-ir
//!
//! Pass the resulting .ll file to copyhound on stdin.
//!
//! ## Needless memcpy
//!
//! Run:
//!
//!     $ zig run -OReleaseSafe src/copyhound.zig -- memcpy --bytes 128 < tigerbeetle.ll \
//!        | sort -n -k 2
//!
//! This only detects memory copies with comptime-know size (eg, when you copy a `T`, rather than a
//! `[]T`).
//!
//! ## Code size
//!
//! Run:
//!
//!     $ zig run -OReleaseSafe src/copyhound.zig -- funcsize < tigerbeetle.ll \
//!        | awk '{a[$1] += $2; b[$1] += 1} END {for (i in a) print i, b[i], a[i]}' \
//!        | sort -n -k 3
//!
//! This will print every function name (first column), number of times it was monomorphized (second
//! column) and the total size of all monorphisations (third column).
//!
//! ## Large writes
//!
//! Ours, not TigerBeetle's:
//!
//!     $ copyhound writes --bytes=4096 < tiger-web.ll
//!
//! Prints `bytes kind function` for every fill (memset), copy (memcpy) and move (memmove) of a
//! compile-time-known size over `--bytes`. The fills are the ones that cost a server 45% of its
//! requests: a `var buffer: [N]u8 = undefined` is filled with a pattern in ReleaseSafe, and a
//! struct written whole is filled with zeroes, whatever a request used of either. So the IR must be
//! of a ReleaseSafe build. `zig build ledger` runs this on the server and compares the lines with
//! src/write_ledger.txt (src/write_ledger.zig).

const std = @import("std");
const stdx = @import("stdx");

const assert = std.debug.assert;
const MiB = stdx.MiB;

const log = std.log;
// Ours: typed. TigerBeetle's `main` does not compile as it is (only the tests below are built): std
// asks for a `std.Options`, and `stdx.cut` gives a tuple, not a struct with a `suffix`.
pub const std_options: std.Options = .{
    .log_level = .info,
};

const CLIArgs = union(enum) {
    memcpy: struct { bytes: u32 },
    funcsize,
    // Ours: fills and moves too (`extract_write`).
    writes: struct { bytes: u32 },
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    var arena = std.heap.ArenaAllocator.init(gpa.allocator());
    defer arena.deinit();

    const allocator = arena.allocator();

    var args = try std.process.argsWithAllocator(allocator);

    const cli_args = stdx.flags(&args, CLIArgs);

    const line_buffer = try allocator.alloc(u8, MiB);
    const func_buf = try allocator.alloc(u8, 4096);

    const stdin = std.io.getStdIn();
    var buf_reader = std.io.bufferedReader(stdin.reader());
    var in_stream = buf_reader.reader();

    const stdout = std.io.getStdOut();
    var buf_writer = std.io.bufferedWriter(stdout.writer());
    defer buf_writer.flush() catch {};

    var out_stream = buf_writer.writer();

    var current_function: ?[]const u8 = null;
    var current_function_size: u32 = 0;
    while (try in_stream.readUntilDelimiterOrEof(line_buffer, '\n')) |line| {
        if (std.mem.startsWith(u8, line, "define ")) {
            current_function = extract_function_name(line, func_buf) orelse {
                log.err("can't parse define line={s}", .{line});
                return error.BadDefine;
            };
            continue;
        }

        if (current_function) |function| {
            if (std.mem.eql(u8, line, "}")) {
                if (cli_args == .funcsize) {
                    try out_stream.print("{s} {}\n", .{ function, current_function_size });
                }
                current_function = null;
                current_function_size = 0;
                continue;
            }
            current_function_size += 1;
            // Ours.
            if (cli_args == .writes) {
                try print_write(out_stream, function, line, cli_args.writes.bytes);
                continue;
            }
            if (stdx.cut(line, "@llvm.memcpy")) |cut| {
                const size = extract_memcpy_size(cut[1]) orelse {
                    log.err("can't parse memcpy call line={s}", .{line});
                    return error.BadMemcpy;
                };
                if (cli_args == .memcpy) {
                    if (size > cli_args.memcpy.bytes) {
                        try out_stream.print("{s} {}\n", .{ function, size });
                    }
                }
            }
        }
    }
}

/// Ours: `bytes kind function` when `line` is a fill, a copy or a move of a compile-time-known size
/// over `bytes_min`.
fn print_write(out_stream: anytype, function: []const u8, line: []const u8, bytes_min: u32) !void {
    const kind, const call_suffix = extract_write(line) orelse return;
    const size = extract_memcpy_size(call_suffix) orelse {
        log.err("can't parse {s} call line={s}", .{ @tagName(kind), line });
        return error.BadWrite;
    };
    if (size <= bytes_min) return;
    var name_buf: [4096]u8 = undefined;
    const name = strip_instance_numbers(function, &name_buf);
    try out_stream.print("{} {s} {s}\n", .{ size, @tagName(kind), name });
}

const WriteKind = enum { memset, memcpy, memmove };

/// Ours: which of LLVM's three writes the line calls, and what follows its name. All three have the
/// size as their third argument.
fn extract_write(line: []const u8) ?struct { WriteKind, []const u8 } {
    inline for (comptime std.enums.values(WriteKind)) |kind| {
        if (stdx.cut(line, "@llvm." ++ @tagName(kind))) |cut| return .{ kind, cut[1] };
    }
    return null;
}

test "extract_write" {
    // A local declared `undefined`, in ReleaseSafe: filled with 0xAA.
    const fill =
        "  call void @llvm.memset.p0.i64(ptr noundef nonnull align 1 dereferenceable(262120) %5," ++
        " i8 -86, i64 262120, i1 false), !dbg !7996";
    const kind_fill, const suffix_fill = extract_write(fill).?;
    try std.testing.expectEqual(WriteKind.memset, kind_fill);
    try std.testing.expectEqual(262120, extract_memcpy_size(suffix_fill));

    const move =
        "  call void @llvm.memmove.p0.p0.i64(ptr align 8 %1, ptr align 8 %2, i64 %3, i1 false)";
    const kind_move, const suffix_move = extract_write(move).?;
    try std.testing.expectEqual(WriteKind.memmove, kind_move);
    // A runtime size.
    try std.testing.expectEqual(0, extract_memcpy_size(suffix_move));

    try std.testing.expectEqual(null, extract_write("  call void @llvm.dbg.value(metadata i64 0)"));
}

/// Ours: the compiler numbers a generic function's instances (`__anon_102740`) in the order it
/// meets them, so an edit anywhere renumbers them. Without the numbers a line of the ledger changes
/// only with its write.
fn strip_instance_numbers(name: []const u8, buf: []u8) []const u8 {
    assert(name.len <= buf.len);
    var name_len: usize = 0;
    var rest = name;
    while (stdx.cut(rest, "__anon_")) |cut| {
        const before, const after = cut;
        stdx.copy_disjoint(.inexact, u8, buf[name_len..], before);
        name_len += before.len;
        rest = std.mem.trimLeft(u8, after, "0123456789");
        assert(rest.len < name.len);
    }
    stdx.copy_disjoint(.inexact, u8, buf[name_len..], rest);
    name_len += rest.len;
    assert(name_len <= name.len);
    return buf[0..name_len];
}

test "strip_instance_numbers" {
    const T = struct {
        fn check(name: []const u8, want: []const u8) !void {
            var buf: [128]u8 = undefined;
            try std.testing.expectEqualStrings(want, strip_instance_numbers(name, &buf));
        }
    };
    try T.check("sort.block.block__anon_50748", "sort.block.block");
    try T.check("a.fType__anon_1.g__anon_22", "a.fType.g");
    try T.check("main.server_run", "main.server_run");
}

/// Demangles function name by removing all comptime arguments (which are always inside `()`).
fn extract_function_name(define: []const u8, buf: []u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, define, "{")) return null;

    _, const mangled_name = stdx.cut(define, "@") orelse return null;
    var buf_count: usize = 0;
    var level: u32 = 0;
    for (mangled_name) |c| {
        switch (c) {
            '(' => level += 1,
            ')' => level -= 1,
            '"' => {},
            else => {
                if (level > 0) continue;
                if (c == ' ') return buf[0..buf_count];
                if (buf_count == buf.len) return null;
                buf[buf_count] = c;
                buf_count += 1;
            },
        }
    } else return null;
}

test "extract_function_name" {
    var buf: [1024]u8 = undefined;
    const func_name = extract_function_name(
        \\define internal fastcc i64 @".vsr.vsr.clock.ClockType(.vsr.time.Time).monotonic"
    ++
        \\(%.vsr.time.Time* %.0.1.val) unnamed_addr #1 !dbg !71485 {
    , &buf).?;
    try std.testing.expectEqualStrings(".vsr.vsr.clock.ClockType.monotonic", func_name);
}

/// Parses out the size argument of an memcpy call.
fn extract_memcpy_size(memcpy_call: []const u8) ?u32 {
    _, const call_args = stdx.cut(memcpy_call, "(") orelse return null;
    var level: u32 = 0;
    var arg_count: u32 = 0;

    const args_after_size = for (call_args, 0..) |c, i| {
        switch (c) {
            '(' => level += 1,
            ')' => level -= 1,
            ',' => {
                if (level > 0) continue;
                arg_count += 1;
                if (!std.mem.startsWith(u8, call_args[i..], ", ")) return null;
                if (arg_count == 2) break call_args[i + 2 ..];
            },
            else => {},
        }
    } else return null;

    const size_arg, _ = stdx.cut(args_after_size, ",") orelse return null;

    _, const size_value = stdx.cut(size_arg, " ") orelse return null;

    // Runtime-known memcpy size, assume that's OK.
    if (std.mem.startsWith(u8, size_value, "%")) return 0;

    return std.fmt.parseInt(u32, size_value, 10) catch null;
}

test "extract_memcpy_size" {
    const T = struct {
        fn check(
            line: []const u8,
            want: ?u32,
        ) !void {
            const got = extract_memcpy_size(line);
            try std.testing.expectEqual(want, got);
        }
    };

    // One argument is a nested expression with a function call.
    try T.check(
        "  call void @llvm.memcpy.p0i8.p0i8.i64(i8* align 8 %0, i8* align 8 bitcast(" ++
            "{ void (i32, %std.os.linux.siginfo_t*, i8*)*," ++
            " [32 x i32], <{ i32, [4 x i8] }>, void ()* }*" ++
            " @8 to i8*), i64 152, i1 false)",
        152,
    );

    // The argument is `%6` --- a runtime value.
    try T.check(
        \\   call void @llvm.memcpy.p0i8.p0i8.i64(i8* align 1 %8, i8* align 1 %4, i64 %6, i1 false)
    , 0);
}

/// Format and print an error message followed by the usage string to stderr,
/// then exit with an exit code of 1.
pub fn fatal(comptime fmt_string: []const u8, args: anytype) noreturn {
    const stderr = std.io.getStdErr().writer();
    stderr.print("error: " ++ fmt_string ++ "\n", args) catch {};
    std.posix.exit(1);
}
