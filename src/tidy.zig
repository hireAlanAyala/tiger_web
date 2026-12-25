//! Checks for various non-functional properties of the code itself.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const fs = std.fs;
const mem = std.mem;
const Ast = std.zig.Ast;

const stdx = @import("stdx");
const Shell = @import("./shell.zig");

const Snap = stdx.Snap;
const module_path = "src";
const snap = Snap.snap_fn(module_path);

const MiB = stdx.MiB;

test "tidy" {
    const gpa = std.testing.allocator;

    var errors: Errors = .{};

    const shell = try Shell.create(gpa);
    defer shell.destroy();

    var counter: IdentifierCounter = try .init(gpa);
    defer counter.deinit(gpa);

    var dead_files_detector = DeadFilesDetector.init(gpa);
    defer dead_files_detector.deinit(gpa);

    // NB: all checks are intentionally implemented in a streaming fashion,
    // such that we only need to read the files once.
    const file_buffer = try gpa.alloc(u8, 1 * MiB);
    defer gpa.free(file_buffer);

    // Tiger-web addition: the CLI carries the TypeScript package inside
    // its binary, as an explicit list of files (see below).
    const cli_text = try std.fs.cwd().readFileAlloc(gpa, "cli.zig", 1 * MiB);
    defer gpa.free(cli_text);

    const paths = try list_file_paths(shell);
    for (paths) |file_path| {
        // Principled skip — tiger-web-specific addition to TB's tidy.
        // `vendor/sqlite3/*` is 9MB+ third-party C; exceeds the 1MB
        // file_buffer and tidy's style/AST checks don't apply to
        // imported third-party code anyway. TB doesn't have an
        // analogous skip because they don't vendor anything at this
        // scale; LSM is theirs, all under their style discipline.
        if (std.mem.startsWith(u8, file_path, "src/vendor/")) continue;

        const source_file = try SourceFile.read(file_path, file_buffer);
        try tidy_file(gpa, &counter, source_file, &errors);

        if (source_file.has_extension(".zig")) {
            try dead_files_detector.visit(source_file);
        }
        if (source_file.has_extension(".ts")) {
            try check_ts_imports(source_file, &errors);
            check_ts_package_embedded(source_file, cli_text, &errors);
        }
    }

    dead_files_detector.finish(&errors);

    if (errors.count > 0) return error.Untidy;
    assert(errors.count == 0);
}

const Errors = struct {
    count: u32 = 0,
    captured: ?std.ArrayListUnmanaged(u8) = null, // For tests.

    pub fn add_control_character(
        errors: *Errors,
        file: SourceFile,
        offset: usize,
        character: u8,
    ) void {
        errors.emit(
            "{s}:{d}: error: control character code={}\n",
            .{ file.path, file.line_number(offset), character },
        );
    }

    pub fn add_banned(
        errors: *Errors,
        file: SourceFile,
        offset: usize,
        banned_item: []const u8,
        replacement: []const u8,
    ) void {
        errors.emit(
            "{s}:{d}: error: {s} is banned, use {s}\n",
            .{ file.path, file.line_number(offset), banned_item, replacement },
        );
    }

    pub fn add_framework_import(
        errors: *Errors,
        file: SourceFile,
        offset: usize,
        import_path: []const u8,
    ) void {
        errors.emit(
            "{s}:{d}: error: framework imports {s}; take it through App\n",
            .{ file.path, file.line_number(offset), import_path },
        );
    }

    pub fn add_banned_reminder(
        errors: *Errors,
        file: SourceFile,
        offset: usize,
        banned_item: []const u8,
    ) void {
        errors.emit(
            "{s}:{d}: error: leftover {s}, remove before merge\n",
            .{ file.path, file.line_number(offset), banned_item },
        );
    }

    pub fn add_ts_package_not_embedded(errors: *Errors, file: SourceFile) void {
        errors.emit(
            "{s}: error: not in cli.zig's package_files: new projects would lack it\n",
            .{file.path},
        );
    }

    pub fn add_long_line(errors: *Errors, file: SourceFile, line_index: usize) void {
        const line_number = line_index + 1;
        errors.emit(
            "{s}:{d}: error: line exceeds 100 columns\n",
            .{ file.path, line_number },
        );
    }

    pub fn add_trailing_whitespace(errors: *Errors, file: SourceFile, line_index: usize) void {
        errors.emit(
            "{s}:{d}: error: trailing whitespace\n",
            .{ file.path, line_index + 1 },
        );
    }

    pub fn add_bad_type_function_name(
        errors: *Errors,
        file: SourceFile,
        line_index: usize,
        function_name: []const u8,
    ) void {
        const line_number = line_index + 1;
        errors.emit(
            "{s}:{d}: error: type function name '{s}' should end in 'Type'\n",
            .{ file.path, line_number, function_name },
        );
    }

    pub fn add_long_function(errors: *Errors, file: SourceFile, line_index: usize) void {
        const line_number = line_index + 1;
        errors.emit(
            "{s}:{d}: error: functions exceeds 70 lines\n",
            .{ file.path, line_number },
        );
    }

    pub fn add_ambiguous_precedence(errors: *Errors, file: SourceFile, line_index: usize) void {
        const line_number = line_index + 1;
        errors.emit(
            "{s}:{d}: error: ambiguous operator precedence, add parenthesis\n",
            .{ file.path, line_number },
        );
    }

    pub fn add_dead_declaration(errors: *Errors, file: SourceFile, declaration: []const u8) void {
        errors.emit("{s}: error: '{s}' is dead code\n", .{ file.path, declaration });
    }

    pub fn add_defer_newline(errors: *Errors, file: SourceFile, line_index: usize) void {
        const line_number = line_index + 1;
        errors.emit(
            "{s}:{d}: error: defer must be followed by a blank line\n",
            .{ file.path, line_number },
        );
    }

    pub fn add_invalid_markdown_title(errors: *Errors, file: SourceFile) void {
        errors.emit(
            "{s}: error: document should have exactly one top-level '# Title'\n",
            .{file.path},
        );
    }

    pub fn add_file_untracked(errors: *Errors, file: []const u8) void {
        errors.emit(
            "{s}: error: imported file untracked by git\n",
            .{file},
        );
    }

    pub fn add_file_dead(errors: *Errors, file: []const u8) void {
        errors.emit(
            "{s}: error: file never imported\n",
            .{file},
        );
    }

    pub fn add_missing_ts_import(
        errors: *Errors,
        file: SourceFile,
        line_index: usize,
        import_path: []const u8,
        resolved: []const u8,
    ) void {
        errors.emit(
            "{s}:{d}: error: TS import {s} resolves to missing file: {s}\n",
            .{ file.path, line_index + 1, import_path, resolved },
        );
    }

    pub fn add_tracking(errors: *Errors, file: SourceFile, line_index: usize) void {
        errors.emit(
            "{s}:{d}: error: remove '?si=...' tracking parameter from URL\n",
            .{ file.path, line_index },
        );
    }

    pub fn add_missing_bench_invariant(
        errors: *Errors,
        file: SourceFile,
        invariant: []const u8,
    ) void {
        errors.emit(
            "{s}: error: benchmark missing required invariant: {s}\n",
            .{ file.path, invariant },
        );
    }

    pub fn add_shared_path(
        errors: *Errors,
        file: SourceFile,
        offset: usize,
        directory: []const u8,
    ) void {
        errors.emit(
            "{s}:{d}: error: names {s}; take the path from framework/testing/paths.zig\n",
            .{ file.path, file.line_number(offset), directory },
        );
    }

    pub fn add_vector_write(errors: *Errors, file: SourceFile, offset: usize) void {
        errors.emit(
            "{s}:{d}: error: writes a vector file; use framework/vectors.zig\n",
            .{ file.path, file.line_number(offset) },
        );
    }

    pub fn add_rust_unsafe_allowed(errors: *Errors, file: SourceFile, offset: usize) void {
        errors.emit(
            "{s}:{d}: error: lifts deny(unsafe_code); see tidy's rust_unsafe_files\n",
            .{ file.path, file.line_number(offset) },
        );
    }

    pub fn add_assert_cost(errors: *Errors, file: SourceFile, line_index: usize) void {
        errors.emit(
            "{s}:{d}: error: assert walks bytes (std.mem); gate it with constants.verify\n",
            .{ file.path, line_index + 1 },
        );
    }

    fn emit(errors: *Errors, comptime fmt: []const u8, args: anytype) void {
        comptime assert(fmt[fmt.len - 1] == '\n');
        errors.count += 1;
        if (errors.captured) |*captured| {
            captured.writer(std.testing.allocator).print(fmt, args) catch @panic("OOM");
        } else {
            std.debug.print(fmt, args);
        }
    }
};

const SourceFile = struct {
    path: []const u8,
    text: [:0]const u8,

    // NB: The return value borrows both path and buffer.
    fn read(path: []const u8, buffer: []u8) !SourceFile {
        const bytes_read = (try std.fs.cwd().readFile(path, buffer)).len;
        if (bytes_read >= buffer.len - 1) return error.FileTooLong;
        buffer[bytes_read] = 0;
        return .{
            .path = path,
            .text = buffer[0..bytes_read :0],
        };
    }

    fn has_extension(file: SourceFile, extension: []const u8) bool {
        assert(extension.len > 0);
        assert(extension[0] == '.');
        return std.mem.endsWith(u8, file.path, extension);
    }

    // O(N), but only invoked on the cold path (when there are errors).
    fn line_number(file: SourceFile, offset: usize) usize {
        assert(offset <= file.text.len);
        // +1: Line _index_ is zero-based, line _number_ is one-based.
        return std.mem.count(u8, file.text[0..offset], "\n") + 1;
    }
};

fn tidy_file(
    gpa: Allocator,
    counter: *IdentifierCounter,
    file: SourceFile,
    errors: *Errors,
) Allocator.Error!void {
    tidy_control_characters(file, errors);
    if (file.has_extension(".zig")) {
        tidy_banned(file, errors);
        tidy_lines(file, errors);
        tidy_type_functions(file, errors);
        tidy_benchmark_discipline(file, errors);
        tidy_framework_imports(file, errors);
        tidy_process_exit(file, errors);
        tidy_shared_paths(file, errors);
        tidy_vector_writes(file, errors);
        tidy_assert_cost(file, errors);

        var tree = try std.zig.Ast.parse(gpa, file.text, .zig);
        defer tree.deinit(gpa);

        // Generated files: skip dead-declaration check. The handlers
        // table in examples/ecommerce-zig/generated/project.generated.zig
        // is read through @field(handlers, @tagName(op)) reflection, and
        // each entry's phases by name in framework/handler_dispatch.zig;
        // the lexer-only heuristic doesn't see those usages. Principled
        // skip — generated files should not be linted with
        // whole-program-aware rules.
        if (!path_is_generated(file.path)) {
            tidy_dead_declarations(file, &tree, counter, errors);
        }
        tidy_ast(file, &tree, errors);
    }
    if (file.has_extension(".rs")) {
        tidy_lines(file, errors);
        tidy_trailing_whitespace(file, errors);
        tidy_reminders(file, errors);
        tidy_rust_reminders(file, errors);
        tidy_rust_unsafe(file, &rust_unsafe_files, errors);
    }
    if (file.has_extension(".md")) {
        tidy_markdown_title(file, errors);
    }
}

fn check_tidy_file(file_path: []const u8, file_text: [:0]const u8, want: Snap) !void {
    const gpa = std.testing.allocator;

    var counter: IdentifierCounter = try .init(gpa);
    defer counter.deinit(gpa);

    var errors: Errors = .{ .captured = .{} };
    defer errors.captured.?.deinit(std.testing.allocator);

    try tidy_file(gpa, &counter, .{ .path = file_path, .text = file_text }, &errors);
    const got = errors.captured.?.items;

    try want.diff(got);
    assert(errors.count == std.mem.count(u8, got, "\n"));
}

fn tidy_control_characters(file: SourceFile, errors: *Errors) void {
    // Tiger-web addition: `.bin` for cross-language test vectors
    // (`packages/vectors/*.bin`). Vectors are intentionally binary
    // — bytes are checksums + framed payloads. TB doesn't ship
    // committed binary fixtures of this kind.
    const binary_file_extensions: []const []const u8 = &.{ ".ico", ".png", ".webp", ".bin" };
    for (binary_file_extensions) |extension| {
        if (file.has_extension(extension)) return;
    }

    // Tiger-web addition: a fixture of another project, fetched whole
    // and held to the digest of the file as fetched
    // (`css_tokenizer.zig`'s test): its tabs are its authors', and a
    // byte changed here would be a fixture nobody published.
    if (std.mem.endsWith(u8, file.path, "testdata/css_component_value_list.json")) return;

    const allowed = .{
        .@"\r" = file.has_extension(".bat"),

        // Visual Studio insists on \t, taking the best from `make`.
        // Go uses tabs.
        .@"\t" = file.has_extension(".sln") or
            (file.has_extension(".go") or
                (file.has_extension(".md") and mem.indexOf(u8, file.text, "```go") != null)),
    };

    var remaining = file.text;
    while (mem.indexOfAny(u8, remaining, "\r\t")) |index| {
        const offset = index + (file.text.len - remaining.len);
        inline for (comptime std.meta.fieldNames(@TypeOf(allowed))) |field| {
            if (remaining[index] == field[0]) {
                if (!@field(allowed, field)) {
                    errors.add_control_character(file, offset, field[0]);
                }
                break;
            }
        } else unreachable;

        remaining = remaining[index + 1 ..];
    }
}

test tidy_control_characters {
    try check_tidy_file(
        "hello.txt",
        "Hello\t\nWorld\r\n",
        snap(@src(),
            \\hello.txt:1: error: control character code=9
            \\hello.txt:2: error: control character code=13
            \\
        ),
    );
}

fn tidy_banned(file: SourceFile, errors: *Errors) void {
    // Vendored code is exempt from bans.
    if (std.mem.eql(u8, file.path, "src/framework/stdx/vendored/aegis.zig")) return;
    // Don't ban ourselves!
    if (std.mem.eql(u8, file.path, "src/tidy.zig")) return;

    const ban_list: []const struct { []const u8, []const u8 } = &.{
        // Functionality provided by stdx:
        .{ "std.BoundedArray", "stdx.BoundedArrayType" },
        .{ "StaticBitSet", "stdx.BitSetType" },
        .{ "std.time.Duration", "stdx.Duration" },
        .{ "std.time.Instant", "stdx.Instant" },
        .{ "hasUniqueRepresentation", "stdx.has_unique_representation" },
        .{ "@memcpy(", "stdx.copy_disjoint" },
        .{ "mem.copyForwards(", "stdx.copy_left" },
        .{ "mem.copyBackwards(", "stdx.copy_right" },
        .{ "uintLessThan", "stdx.PRNG" },
        .{ "intRangeLessThan", "stdx.PRNG" },
        .{ "intRangeAtMost", "stdx.PRNG" },
        .{ "intRangeAtMostBiased", "stdx.PRNG" },

        // Library footguns:
        .{ "unexpectedErrno", "stdx.unexpected_errno" },
        .{ "posix.send(", "posix.sendto to avoid connection race condition" },

        // Language footguns:
        .{ "== error.", "switch to avoid silent anyerror upcast" },
        .{ "!= error.", "switch to avoid silent anyerror upcast" },

        // Everything else:
        .{ "debug.assert(", "unqualified assert" },
        .{ "Self = @This()", "proper type name" },
        .{ "!comptime", "! inside comptime" },
        .{ "usingnamespace", "something else" },
    };

    for (ban_list) |ban_item| {
        const banned, const replacement = ban_item;
        if (std.mem.indexOf(u8, file.text, banned)) |offset| {
            errors.add_banned(file, offset, banned, replacement);
        }
    }

    tidy_reminders(file, errors);
}

/// Tiger-web addition: split out of `tidy_banned` so that the Rust SDK's
/// files (`.rs`), which take none of the Zig bans, take the reminders.
fn tidy_reminders(file: SourceFile, errors: *Errors) void {
    if (std.mem.eql(u8, file.path, "src/tidy.zig")) return;

    // Reminders:
    // Do use FIXME comments proactively while iterating on the code when you want to make sure
    // something is revisited before getting into the main branch.
    //
    // Tiger-web addition: throwaway-code markers. CLAUDE.md "Don't ship known-throwaway
    // code" — phrases like "TODO: replace" or "placeholder until" indicate code shipped
    // expecting deletion. Fold into the same reminder mechanism as FIXME.
    inline for (.{
        "FIXME",
        "dbg(",
        "TODO: replace",
        "placeholder until",
        "to be replaced",
        "known-broken",
        "XXX: temporary",
    }) |banned| {
        if (std.mem.indexOf(u8, file.text, banned)) |offset| {
            if (std.mem.startsWith(u8, file.text[offset..], "dbg(prefix: []const u8")) {
                // Allow fn dbg( function definition.

            } else {
                errors.add_banned_reminder(file, offset, banned);
            }
        }
    }
}

/// Tiger-web addition (no TB analog): Rust's own forms of the reminders
/// above. `dbg!` prints values, and `todo!` and `unimplemented!` are
/// code shipped expecting to be written later.
fn tidy_rust_reminders(file: SourceFile, errors: *Errors) void {
    assert(file.has_extension(".rs"));
    inline for (.{ "dbg!(", "todo!(", "unimplemented!(" }) |banned| {
        if (std.mem.indexOf(u8, file.text, banned)) |offset| {
            errors.add_banned_reminder(file, offset, banned);
        }
    }
}

test tidy_rust_reminders {
    try check_tidy_file(
        "packages/rust/kissly/src/example.rs",
        "pub fn f() -> u32 {\n    dbg!(1);\n    todo!()\n}\n",
        snap(@src(),
            \\packages/rust/kissly/src/example.rs:2: error: leftover dbg!(, remove before merge
            \\packages/rust/kissly/src/example.rs:3: error: leftover todo!(, remove before merge
            \\
        ),
    );
}

/// Tiger-web addition (no TB analog): trailing whitespace, in a language
/// whose formatter does not remove it everywhere (rustfmt does not touch
/// comments' or string literals' text).
fn tidy_trailing_whitespace(file: SourceFile, errors: *Errors) void {
    var line_iterator = mem.splitScalar(u8, file.text, '\n');
    var line_index: usize = 0;
    while (line_iterator.next()) |line| : (line_index += 1) {
        if (std.mem.endsWith(u8, line, " ")) {
            errors.add_trailing_whitespace(file, line_index);
        }
    }
}

test tidy_trailing_whitespace {
    try check_tidy_file(
        "packages/rust/kissly/src/example.rs",
        "/// A comment. \npub const X: u32 = 1;\n",
        snap(@src(),
            \\packages/rust/kissly/src/example.rs:1: error: trailing whitespace
            \\
        ),
    );
}

/// The Rust SDK's files that may hold `unsafe`: to be the shared
/// memory's map (`shm.rs`) and the kernel's filter (`sandbox_linux.rs`),
/// each added here with it. None yet.
const rust_unsafe_files = [_][]const u8{};

/// Tiger-web addition (no TB analog): the Rust SDK's root denies
/// `unsafe_code` (`packages/rust/kissly/src/lib.rs`), so rustc refuses
/// `unsafe` in every module that does not lift the lint, and clippy's
/// `undocumented_unsafe_blocks` requires a `// SAFETY:` comment on each
/// block in a module that does. What neither sees is which modules lift
/// it: here, only the files named in `files`, each with an attribute of
/// its own at its top (`#![allow(unsafe_code)]`), so that the file says
/// so itself; an `allow`, `expect` or `warn` of the lint anywhere else, on
/// a `mod` line or an item, is refused.
fn tidy_rust_unsafe(file: SourceFile, files: []const []const u8, errors: *Errors) void {
    assert(file.has_extension(".rs"));
    for (files) |allowed| {
        if (std.mem.eql(u8, file.path, allowed)) return;
    }
    inline for (.{ "allow(unsafe_code", "expect(unsafe_code", "warn(unsafe_code" }) |lift| {
        if (std.mem.indexOf(u8, file.text, lift)) |offset| {
            errors.add_rust_unsafe_allowed(file, offset);
        }
    }
}

test tidy_rust_unsafe {
    const text = "#![deny(unsafe_code)]\n\n#[allow(unsafe_code)]\nmod shm;\n";
    try check_tidy_file(
        "packages/rust/kissly/src/lib.rs",
        text,
        snap(@src(),
            \\packages/rust/kissly/src/lib.rs:3: error: lifts deny(unsafe_code); see tidy's rust_unsafe_files
            \\
        ),
    );
    // A file the list names may.
    var errors: Errors = .{ .captured = .{} };
    defer errors.captured.?.deinit(std.testing.allocator);

    const file: SourceFile = .{ .path = "packages/rust/kissly/src/shm.rs", .text = text };
    tidy_rust_unsafe(file, &.{"packages/rust/kissly/src/shm.rs"}, &errors);
    try std.testing.expectEqual(0, errors.count);
}

/// Tiger-web addition (no TB analog): every `*_benchmark.zig` file must
/// reference the budgets doc and call `bench.assert_budget`. Without
/// the doc-ref, the budget number isn't traceable to a calibration
/// record. Without the assert, smoke mode can't catch order-of-magnitude
/// regressions. Subsumes the standalone `bench-check` script.
fn tidy_benchmark_discipline(file: SourceFile, errors: *Errors) void {
    if (!std.mem.endsWith(u8, file.path, "_benchmark.zig")) return;

    const required_doc_ref = "docs/internal/benchmark-budgets.md";
    const required_call = "bench.assert_budget(";

    if (std.mem.indexOf(u8, file.text, required_doc_ref) == null) {
        errors.add_missing_bench_invariant(file, required_doc_ref ++ " reference");
    }
    if (std.mem.indexOf(u8, file.text, required_call) == null) {
        errors.add_missing_bench_invariant(file, required_call ++ " call");
    }
}

/// Tiger-web addition (no TB analog): the framework is compiled for
/// any project, so a file under `src/framework/` reaches a project's
/// types only through the `App` parameter, never by importing a file
/// outside its own directory. The exceptions are named, each with why.
fn tidy_framework_imports(file: SourceFile, errors: *Errors) void {
    const directory = "src/framework/";
    if (!std.mem.startsWith(u8, file.path, directory)) return;

    const exceptions = [_]struct { file: []const u8, import: []const u8 }{
        // The tracer names the project's operations and statuses in
        // its events (as TB's trace/event.zig imports tigerbeetle.zig),
        // so it sits beside the binding (src/app.zig), not in the
        // framework directory. A standing exception.
        .{ .file = "src/framework/server.zig", .import = "../trace.zig" },
        // cp of TB's multiversion.zig, which takes Timeout from the
        // vsr.zig hub; ours is in the hub of the same shape.
        .{ .file = "src/framework/multiversion.zig", .import = "../tiger_web.zig" },
    };

    // One "../" per directory below src/framework stays inside it.
    const depth = std.mem.count(u8, file.path[directory.len..], "/");
    const needle = "@" ++ "import(\"";
    var offset: usize = 0;
    while (std.mem.indexOfPos(u8, file.text, offset, needle)) |found| {
        const start = found + needle.len;
        const end = std.mem.indexOfScalarPos(u8, file.text, start, '"') orelse return;
        offset = end;
        const import_path = file.text[start..end];

        var ups: usize = 0;
        while (std.mem.startsWith(u8, import_path[ups * 3 ..], "../")) ups += 1;
        if (ups <= depth) continue;

        const excepted = for (exceptions) |exception| {
            if (std.mem.eql(u8, exception.file, file.path) and
                std.mem.eql(u8, exception.import, import_path)) break true;
        } else false;
        if (!excepted) errors.add_framework_import(file, found, import_path);
    }
}

/// Tiger-web addition (no TB analog): only a program's entry file ends
/// the process. Code below an entry is also called in-process by a
/// program that has more to do: the scanner by `tiger-web dev`, which
/// holds a server and a sidecar that an exit in the scanner left
/// running with nobody to stop them. Below an entry a refusal is a
/// returned error. The entry files are named, each with what it is.
fn tidy_process_exit(file: SourceFile, errors: *Errors) void {
    const entry_files = [_][]const u8{
        // The programs: each file holds a `main` and nothing another
        // program calls after it has started children.
        "cli.zig",
        "src/main.zig",
        "src/replay.zig",
        "src/zig_sidecar.zig",
        "src/fuzz_tests.zig",
        "src/source_archive.zig",
        "src/docs_check.zig",
        "src/write_ledger.zig",
        "src/scripts/cfo.zig",
        "src/scripts/compare.zig",
        "src/scripts/perf.zig",
        // cp of TigerBeetle's: `fatal` while a program reads its
        // arguments, a child after `fork`, and a re-exec that failed.
        "src/framework/stdx/flags.zig",
        "src/framework/stdx/unshare.zig",
        "src/framework/multiversion.zig",
    };
    for (entry_files) |entry| {
        if (std.mem.eql(u8, file.path, entry)) return;
    }
    // This file's own test writes one.
    if (std.mem.eql(u8, file.path, "src/tidy.zig")) return;
    const banned = "process.exit(";
    if (std.mem.indexOf(u8, file.text, banned)) |offset| {
        errors.add_banned(file, offset, banned, "a returned error");
    }
}

test tidy_process_exit {
    try check_tidy_file(
        \\src/annotation_scanner.zig
    ,
        \\pub fn refuse() void {
        \\    std.process.exit(1);
        \\}
    ,
        snap(@src(),
            \\src/annotation_scanner.zig:2: error: process.exit( is banned, use a returned error
            \\
        ),
    );
    try check_tidy_file(
        \\cli.zig
    ,
        \\pub fn refuse() void {
        \\    std.process.exit(1);
        \\}
    ,
        snap(@src(),
            \\
        ),
    );
}

/// The machine's shared directories, as a path names them. Spelled
/// apart here so that this file names neither: it is held to the rule
/// as every other is.
const shared_tmp = "/" ++ "tmp";
const shared_dev_shm = "/" ++ "dev/shm";

/// Each string that may name a shared directory, and the one file it
/// may stand in: the rule exempts the string, not the file, so a second
/// path in the same file (a test's own, `admin.zig`'s once) is found.
/// Each begins with its opening quote and is matched where a quote
/// before a shared directory is found.
const shared_path_exceptions = [_]struct { path: []const u8, literal: []const u8 }{
    // Where tests, fuzzers and scripts put what they make.
    .{ .path = "src/framework/testing/paths.zig", .literal = "\"" ++ shared_tmp ++ "/tiger_\"" },
    .{
        .path = "src/framework/testing/paths.zig",
        .literal = "\"" ++ shared_dev_shm ++ "/tiger-{d}{s}\"",
    },
    // Its own description of the first.
    .{
        .path = "src/framework/testing/paths.zig",
        .literal = "\"" ++ shared_tmp ++ "/tiger_<name>.<pid><suffix>\"",
    },
    // Its tests' expectations of those, which make nothing.
    .{
        .path = "src/framework/testing/paths.zig",
        .literal = "\"" ++ shared_tmp ++ "/tiger_paths_test.\"",
    },
    .{
        .path = "src/framework/testing/paths.zig",
        .literal = "\"" ++ shared_dev_shm ++ "/tiger-3000-workers\"",
    },
    .{
        .path = "src/framework/testing/paths.zig",
        .literal = "\"" ++ shared_dev_shm ++ "/tiger-3000\"",
    },
    // What an operator is told: the server's admin socket, and the
    // default of `--sidecar`, each named by the port; and the test of
    // the first, which makes nothing.
    .{ .path = "src/framework/admin.zig", .literal = "\"" ++ shared_tmp ++ "/tiger_web_admin_\"" },
    .{
        .path = "src/framework/admin.zig",
        .literal = "\"" ++ shared_tmp ++ "/tiger_web_admin_3000.sock\"",
    },
    .{ .path = "src/main.zig", .literal = "\"" ++ shared_tmp ++ "/tiger_web_sidecar_\"" },
    // `tiger-web dev`'s socket for the server it starts.
    .{ .path = "cli.zig", .literal = "\"" ++ shared_tmp ++ "/tigerweb-dev-{d}.sock\"" },
    // TB's file: the system's temporary directory when the environment
    // names none.
    .{ .path = "src/framework/multiversion.zig", .literal = "\"" ++ shared_tmp ++ "\")" },
};

/// Tiger-web addition (no TB analog): a test, a fuzzer or a script
/// takes a path in the machine's shared directories from one helper
/// (`framework/testing/paths.zig`), which puts the process's id in it.
/// A fixed name there is shared by every checkout and every run on the
/// machine: the gates of two checkouts met in one project directory,
/// and a test that counted every server's shared memory failed when
/// another's tests ran beside it. The rule is on the literal, in every
/// Zig file but the strings the helper and the product's own paths
/// need, each named with its file (`shared_path_exceptions`).
fn tidy_shared_paths(file: SourceFile, errors: *Errors) void {
    inline for (.{ shared_tmp, shared_dev_shm }) |directory| {
        // A quote, the directory, then its end: a slash or the quote.
        var offset: usize = 0;
        while (std.mem.indexOfPos(u8, file.text, offset, "\"" ++ directory)) |found| {
            offset = found + 1;
            const after = found + 1 + directory.len;
            if (after >= file.text.len) break;
            if (file.text[after] != '/' and file.text[after] != '"') continue;
            if (shared_path_excepted(file, found)) continue;
            errors.add_shared_path(file, found, directory);
        }
    }
}

fn shared_path_excepted(file: SourceFile, offset: usize) bool {
    assert(file.text[offset] == '"');
    for (shared_path_exceptions) |exception| {
        if (!std.mem.eql(u8, file.path, exception.path)) continue;
        if (std.mem.startsWith(u8, file.text[offset..], exception.literal)) return true;
    }
    return false;
}

test tidy_shared_paths {
    try check_tidy_file(
        "src/example_test.zig",
        "pub const log = \"" ++ shared_tmp ++ "/example.wal\";\n" ++
            "pub const dir = openDirAbsolute(\"" ++ shared_dev_shm ++ "\", .{});\n" ++
            "// A comment may say " ++ shared_tmp ++ "/ and " ++ shared_dev_shm ++ ".\n" ++
            "pub const second = \"" ++ shared_tmp ++ "/second.wal\";\n",
        snap(@src(),
            \\src/example_test.zig:1: error: names /tmp; take the path from framework/testing/paths.zig
            \\src/example_test.zig:4: error: names /tmp; take the path from framework/testing/paths.zig
            \\src/example_test.zig:2: error: names /dev/shm; take the path from framework/testing/paths.zig
            \\
        ),
    );
    // An exempted string is that string in that file: another path in
    // the same file is found, as the test path in `admin.zig` was not
    // while the whole file was exempted.
    try check_tidy_file(
        "src/framework/admin.zig",
        "pub const path_prefix = \"" ++ shared_tmp ++ "/tiger_web_admin_\";\n" ++
            "pub const test_path = \"" ++ shared_tmp ++ "/tiger_web_admin_test_{d}.sock\";\n",
        snap(@src(),
            \\src/framework/admin.zig:2: error: names /tmp; take the path from framework/testing/paths.zig
            \\
        ),
    );
}

/// Tiger-web addition (no TB analog): a cross-language vector file
/// (`packages/vectors/`) is compared with its committed bytes by
/// `framework/vectors.zig` and written only when asked. A test that
/// creates its file on every run makes the working tree the check, seen
/// only by `git status`: six did. A file that names a vector's path
/// creates no file.
fn tidy_vector_writes(file: SourceFile, errors: *Errors) void {
    if (std.mem.eql(u8, file.path, "src/framework/vectors.zig")) return;
    if (std.mem.eql(u8, file.path, "src/tidy.zig")) return;
    if (std.mem.indexOf(u8, file.text, "\"packages/vectors/") == null) return;
    if (std.mem.indexOf(u8, file.text, "createFile(")) |offset| {
        errors.add_vector_write(file, offset);
    }
}

test tidy_vector_writes {
    try check_tidy_file(
        \\src/example.zig
    ,
        \\const path = "packages/vectors/example.json";
        \\pub const file = try std.fs.cwd().createFile(path, .{});
    ,
        snap(@src(),
            \\src/example.zig:2: error: writes a vector file; use framework/vectors.zig
            \\
        ),
    );
}

/// Tiger-web addition (no TB analog): CLAUDE.md's cost discipline, for
/// the framework. An unconditional `assert` there compares scalars; one
/// that walks bytes (`std.mem.eql`, `indexOf`, ...) is paranoia and is
/// gated: `if (constants.verify) assert(...)`. By lines, which zig fmt
/// makes dependable: an `assert(` statement, whole, that names `mem.`.
/// Not held: a `comptime` block and a test (no run-time cost), and a
/// function named `...verify` or `invariants`, which its callers gate
/// (TB's `if (constants.verify) pipeline.verify()`). The exceptions are
/// named, each with why.
fn tidy_assert_cost(file: SourceFile, errors: *Errors) void {
    if (!std.mem.startsWith(u8, file.path, "src/framework/")) return;
    // TB's own library, as TB has it.
    if (std.mem.startsWith(u8, file.path, "src/framework/stdx/")) return;
    // The failure page is compiled into binaries that have no build
    // options (the integration and project tests read pages with it),
    // so it cannot see `constants.verify`; and it is written once for a
    // failed request, never on the path of one that succeeds.
    if (std.mem.eql(u8, file.path, "src/framework/failure_page.zig")) return;

    const exceptions = [_]struct { file: []const u8, statement: []const u8 }{
        // The statement cache's key: two statements in one slot would
        // run one's SQL for the other. The comparison is the check, in
        // every build; it reads the statement's own text.
        .{
            .file = "src/framework/storage.zig",
            .statement = "assert(std.mem.orderZ(u8, cached_sql, sql_str) == .eq);",
        },
        // Once for each sidecar process started, and the supervisor is
        // compiled into the CLI too, which has no build options.
        .{
            .file = "src/framework/supervisor.zig",
            .statement = "assert(std.mem.eql(u8, env.get(env_role_name).?, @tagName(role)));",
        },
        // TigerBeetle's file, kept as it is. `isAligned` is arithmetic
        // on an address: it walks nothing.
        .{
            .file = "src/framework/scratch_memory.zig",
            .statement = "assert(std.mem.isAligned(@intFromPtr(scratch_typed.ptr), " ++
                "@alignOf(T)));",
        },
        .{
            .file = "src/framework/scratch_memory.zig",
            .statement = "assert(std.mem.isAligned(@intFromPtr(slice.ptr), @alignOf(T)));",
        },
    };

    var exempt_indent: ?usize = null;
    var statement_line: ?usize = null;
    var statement_depth: i32 = 0;
    var statement_walks = false;
    var line_index: usize = 0;
    var lines = std.mem.splitScalar(u8, file.text, '\n');
    while (lines.next()) |line| : (line_index += 1) {
        const text = std.mem.trimLeft(u8, line, " ");
        const indent = line.len - text.len;
        if (exempt_indent) |exempt| {
            if (indent == exempt and std.mem.startsWith(u8, text, "}")) exempt_indent = null;
            continue;
        }
        if (std.mem.startsWith(u8, text, "//")) continue;
        if (statement_line == null) {
            if (tidy_assert_cost_exempt_block(text)) {
                exempt_indent = indent;
                continue;
            }
            const unconditional = std.mem.startsWith(u8, text, "assert(");
            const conditional = std.mem.startsWith(u8, text, "if (") and
                std.mem.indexOf(u8, text, ") assert(") != null and
                std.mem.indexOf(u8, text, "constants.verify") == null;
            if (!unconditional and !conditional) continue;
            const excepted = for (exceptions) |exception| {
                if (std.mem.eql(u8, exception.file, file.path) and
                    std.mem.eql(u8, exception.statement, text)) break true;
            } else false;
            if (excepted) continue;
            statement_line = line_index;
            statement_depth = 0;
            statement_walks = false;
        }
        for (text) |character| {
            if (character == '(') statement_depth += 1;
            if (character == ')') statement_depth -= 1;
        }
        if (std.mem.indexOf(u8, text, "mem.") != null) statement_walks = true;
        if (statement_depth <= 0) {
            if (statement_walks) errors.add_assert_cost(file, statement_line.?);
            statement_line = null;
        }
    }
}

/// Whether the line opens a block `tidy_assert_cost` does not hold: a
/// `comptime` block (labelled or not, a statement or a value), a test,
/// or a function its callers gate.
fn tidy_assert_cost_exempt_block(text: []const u8) bool {
    if (std.mem.startsWith(u8, text, "test ")) return true;
    if (std.mem.endsWith(u8, text, "{")) {
        if (std.mem.startsWith(u8, text, "comptime ")) return true;
        if (std.mem.indexOf(u8, text, " comptime ") != null) {
            if (std.mem.endsWith(u8, text, "comptime {")) return true;
            if (std.mem.endsWith(u8, text, ": {")) return true;
        }
    }
    const name_start: usize = if (std.mem.startsWith(u8, text, "fn "))
        "fn ".len
    else if (std.mem.startsWith(u8, text, "pub fn "))
        "pub fn ".len
    else
        return false;
    const name_end = std.mem.indexOfScalarPos(u8, text, name_start, '(') orelse return false;
    const name = text[name_start..name_end];
    return std.mem.endsWith(u8, name, "verify") or std.mem.eql(u8, name, "invariants");
}

test tidy_assert_cost {
    try check_tidy_file(
        \\src/framework/example.zig
    ,
        \\pub fn example(a: []const u8, b: []const u8) void {
        \\    assert(a.len == b.len);
        \\    assert(std.mem.eql(u8, a, b));
        \\    assert(
        \\        std.mem.indexOfScalar(u8, a, 0) == null,
        \\    );
        \\    if (a.len > 0) assert(std.mem.startsWith(u8, a, b));
        \\    if (constants.verify) assert(std.mem.eql(u8, a, b));
        \\    comptime assert(std.mem.eql(u8, "a", "a"));
        \\    const offset = comptime offset: {
        \\        assert(std.mem.eql(u8, "a", "a"));
        \\        break :offset 1;
        \\    };
        \\    comptime {
        \\        assert(std.mem.eql(u8, "a", "a"));
        \\    }
        \\}
        \\pub fn items_verify(a: []const u8) void {
        \\    assert(std.mem.indexOfScalar(u8, a, 0) == null);
        \\}
        \\test "example" {
        \\    assert(std.mem.eql(u8, "a", "a"));
        \\}
    ,
        snap(@src(),
            \\src/framework/example.zig:3: error: assert walks bytes (std.mem); gate it with constants.verify
            \\src/framework/example.zig:4: error: assert walks bytes (std.mem); gate it with constants.verify
            \\src/framework/example.zig:7: error: assert walks bytes (std.mem); gate it with constants.verify
            \\
        ),
    );
    // Outside the framework the rule does not apply.
    try check_tidy_file(
        \\src/example.zig
    ,
        \\pub fn example(a: []const u8, b: []const u8) void {
        \\    assert(std.mem.eql(u8, a, b));
        \\}
    ,
        snap(@src(),
            \\
        ),
    );
}

test tidy_framework_imports {
    try check_tidy_file(
        \\src/framework/example.zig
    ,
        \\pub const inside = @import("http.zig");
        \\pub const outside = @import("../message.zig");
    ,
        snap(@src(),
            \\src/framework/example.zig:2: error: framework imports ../message.zig; take it through App
            \\
        ),
    );
    // A subdirectory's "../" is still the framework; "../../" is not.
    try check_tidy_file(
        \\src/framework/io/example.zig
    ,
        \\pub const inside = @import("../constants.zig");
        \\pub const outside = @import("../../message.zig");
    ,
        snap(@src(),
            \\src/framework/io/example.zig:2: error: framework imports ../../message.zig; take it through App
            \\
        ),
    );
    // Outside the framework directory the rule does not apply.
    try check_tidy_file(
        \\src/example.zig
    ,
        \\pub const app = @import("../message.zig");
    ,
        snap(@src(),
            \\
        ),
    );
}

test tidy_banned {
    try check_tidy_file(
        \\banned.zig
    ,
        \\//FIXME: use copy_disjoint:
        \\@memcpy(foo, bar)
    ,
        snap(@src(),
            \\banned.zig:2: error: @memcpy( is banned, use stdx.copy_disjoint
            \\banned.zig:1: error: leftover FIXME, remove before merge
            \\
        ),
    );
}

/// Tiger-web addition: codegen output, wherever it lands. The framework's
/// own is under `examples/ecommerce-zig/generated/`; a project's is in its `tigerweb/`
/// directory, named `*.generated.zig`.
fn path_is_generated(path: []const u8) bool {
    return std.mem.indexOf(u8, path, "/generated/") != null or
        std.mem.startsWith(u8, path, "generated/") or
        std.mem.endsWith(u8, path, ".generated.zig");
}

fn tidy_lines(file: SourceFile, errors: *Errors) void {
    if (std.mem.endsWith(u8, file.path, "low_level_hash_vectors.zig")) return;
    // Tiger-web addition: codegen output is not human-edited; line
    // length is determined by the generator, not authorship.
    if (path_is_generated(file.path)) return;
    // Tiger-web addition: state_machine_test + sim use compact table-test
    // invocations of `test_execute(&sm, message.Message.init(...))` and
    // `Server.init(...)` whose argument tuples are intentionally wide for
    // table-readability. Same shape rationale as TB's `state_machine_tests.zig`
    // " account A" / " transfer T" raw-literal skip below.
    if (std.mem.endsWith(u8, file.path, "state_machine_test.zig")) return;
    if (std.mem.endsWith(u8, file.path, "sim.zig")) return;

    var line_iterator = mem.splitScalar(u8, file.text, '\n');
    var line_index: u32 = 0;
    while (line_iterator.next()) |line| : (line_index += 1) {
        tidy_line(file, line, line_index, errors);
    }
}

fn tidy_line(file: SourceFile, line: []const u8, line_index: usize, errors: *Errors) void {
    const line_length = tidy_line_length(line);
    if (line_length <= 100) return;

    if (tidy_line_link(line)) return;

    // Journal recovery table
    if (std.mem.indexOf(u8, line, "Case.init(") != null) return;

    // For multiline strings, we care that the _result_ fits 100 characters,
    // but we don't mind indentation in the source.
    if (tidy_line_raw_literal(line)) |string_value| {
        const string_value_length = tidy_line_length(string_value);
        if (string_value_length <= 100) return;

        if (std.mem.endsWith(u8, file.path, "state_machine_tests.zig") and
            (std.mem.startsWith(u8, string_value, " account A") or
                std.mem.startsWith(u8, string_value, " transfer T") or
                std.mem.startsWith(u8, string_value, " transfer   ")))
        {
            // Table tests from state_machine.zig. They are intentionally wide.
            return;
        }

        // vsr.zig's Checkpoint ops diagram.
        if (std.mem.endsWith(u8, file.path, "vsr.zig") and
            std.mem.startsWith(u8, string_value, "OPS: ")) return;

        // trace.zig's JSON snapshot test.
        if (std.mem.endsWith(u8, file.path, "trace.zig") and
            std.mem.startsWith(u8, string_value, "{\"pid\":1,\"tid\":")) return;

        // AMQP JSON snapshot test.
        if (std.mem.endsWith(u8, file.path, "cdc/runner.zig") and
            std.mem.startsWith(u8, string_value, "{\"timestamp\":")) return;

        // Message formatting tests.
        if (std.mem.endsWith(u8, file.path, "message_header.zig") and
            std.mem.startsWith(u8, string_value, "Prepare{")) return;

        // Flag snapshot test.
        if (std.mem.endsWith(u8, file.path, "flags.zig") and
            std.mem.startsWith(u8, string_value, "error: subcommand required")) return;

        // Tiger-web addition: annotation_scanner's tests (in
        // annotation_scanner_test.zig since 2026-12-10) have Zig +
        // TypeScript fixtures embedded as raw multiline strings — input
        // to the scanner under test, intentionally wide.
        if ((std.mem.endsWith(u8, file.path, "annotation_scanner.zig") or
            std.mem.endsWith(u8, file.path, "annotation_scanner_test.zig")) and
            (std.mem.indexOf(u8, string_value, "@import(") != null or
                std.mem.indexOf(u8, string_value, "sql:") != null or
                std.mem.indexOf(u8, string_value, "fn prefetch_one") != null)) return;

        // Tiger-web addition: handler dashboard pages embed HTML/CSS
        // templates as raw multi-line literals. CSS rules and HTML
        // attributes don't break naturally without breaking semantics.
        if (std.mem.indexOf(u8, file.path, "examples/ecommerce-zig/handlers/") != null and
            (std.mem.indexOf(u8, string_value, "{ ") != null or // CSS rule
                std.mem.indexOf(u8, string_value, "<") != null or // HTML tag
                std.mem.indexOf(u8, string_value, "padding:") != null)) return;
    }

    // Tiger-web addition: in storage.zig tests, SQL DDL/DML literals
    // can't be wrapped without breaking the prepared-statement string.
    // Same shape rationale as TB's `state_machine_tests.zig` skip:
    // round-trip test fixtures whose readability comes from being
    // single-line. Skip lines that are predominantly an SQL literal.
    if ((std.mem.endsWith(u8, file.path, "storage.zig") or
        std.mem.endsWith(u8, file.path, "src/app.zig")) and
        (std.mem.indexOf(u8, line, "\"INSERT INTO ") != null or
            std.mem.indexOf(u8, line, "\"SELECT id, name") != null))
    {
        return;
    }
    // sql.zig is a bare table of SQL DDL/DML constants — single-line by design.
    if (std.mem.endsWith(u8, file.path, "sql.zig")) return;
    // Handler files: SQL string literals (single statement, can't wrap without
    // breaking the prepared statement) and HTML/CSS template fragments are
    // intentionally one-liners. Pattern-skip matches TB's idiom — selective,
    // not directory-blanket. Other handler code (arg tuples, fn calls) is
    // checked normally and must wrap to fit.
    if (std.mem.indexOf(u8, file.path, "examples/ecommerce-zig/handlers/") != null and
        (std.mem.indexOf(u8, line, "\"SELECT ") != null or
            std.mem.indexOf(u8, line, "\"INSERT ") != null or
            std.mem.indexOf(u8, line, "\"UPDATE ") != null or
            std.mem.indexOf(u8, line, "\"DELETE ") != null))
    {
        return;
    }

    errors.add_long_line(file, line_index);
}

fn tidy_line_length(line: []const u8) usize {
    // Count codepoints for simplicity, even if it is wrong.
    return std.unicode.utf8CountCodepoints(line) catch @panic("invalid utf-8");
}

/// Heuristically checks if a `line` contains an URL.
fn tidy_line_link(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "https://") != null;
}

/// If a line is a `\\` string literal, extract its value.
fn tidy_line_raw_literal(line: []const u8) ?[]const u8 {
    const indentation, const value = stdx.cut(line, "\\\\") orelse return null;
    for (indentation) |c| if (c != ' ') return null;
    return value;
}

test tidy_lines {
    try check_tidy_file(
        \\lines.zig
    ,
        "" ++
            "pub const x = 92;\n" ++
            "pub const x = " ++ ("9" ** 199) ++ ";\n" ++
            "pub const url = \"https://example." ++ ("0" ** 199) ++ " \";\n" ++
            "        \\\\" ++ ("9" ** 99) ++ "\n" ++
            "        \"" ++ ("9" ** 99) ++ "\"\n",
        snap(@src(),
            \\lines.zig:2: error: line exceeds 100 columns
            \\lines.zig:5: error: line exceeds 100 columns
            \\
        ),
    );
}

/// All functions using the `CamelCase` naming convention return a type,
/// so we enforce that the function name also ends with the `Type` suffix.
fn tidy_type_functions(file: SourceFile, errors: *Errors) void {
    var line_index: u32 = 0;
    var it = std.mem.splitScalar(u8, file.text, '\n');
    while (it.next()) |line| : (line_index += 1) {
        // Zig fmt enforces that the pattern `fn Foo(` is not split across multiple lines.

        const prefix, const suffix = stdx.cut(line, "fn ") orelse continue;
        // Not all `fn ` tokens are functions, some may be `callback_fn` for example.
        // Functions appear at the beginning of a line or after a whitespace.
        if (prefix.len > 0 and prefix[prefix.len - 1] != ' ') continue;
        const function_name, _ = stdx.cut(suffix, "(") orelse continue;
        if (function_name.len == 0) continue; // E.g: `*const fn (*anyopaque) void`.
        assert(function_name.len > 0);

        // Skipping naming convention that requires upper-case functions.
        if (std.mem.startsWith(u8, function_name, "JNI_")) continue;
        // Windows use CamelCase functions.
        if (std.mem.indexOf(u8, line, "extern \"kernel32\"") != null) continue;

        if (std.ascii.isUpper(function_name[0])) {
            if (!std.mem.endsWith(u8, function_name, "Type")) {
                errors.add_bad_type_function_name(file, line_index, function_name);
            }
        }
    }
}

test tidy_type_functions {
    try check_tidy_file(
        \\type_functions.zig
    ,
        \\pub fn MyArrayType() type { }
    ++ "\npub fn" ++ " MyArray() type { }" ++ "\n" ++
        \\ pub const callback = *const fn (*anyopaque) void;
    ,
        snap(@src(),
            \\type_functions.zig:2: error: type function name 'MyArray' should end in 'Type'
            \\
        ),
    );
}

const IdentifierCounter = struct {
    const file_identifier_count_max = 100_000;

    map: std.StringHashMapUnmanaged(struct { count: u32, offset: u32 }) = .{},

    pub fn init(gpa: Allocator) !IdentifierCounter {
        var counter: IdentifierCounter = .{};
        try counter.map.ensureTotalCapacity(gpa, file_identifier_count_max + 1);
        return counter;
    }

    pub fn deinit(counter: *IdentifierCounter, gpa: Allocator) void {
        counter.map.deinit(gpa);
        counter.* = undefined;
    }

    pub fn empty(counter: *const IdentifierCounter) bool {
        return counter.map.count() == 0;
    }

    pub fn clear(counter: *IdentifierCounter) void {
        counter.map.clearRetainingCapacity();
    }

    pub fn record(
        counter: *IdentifierCounter,
        tree: *const Ast,
        token_text: []const u8,
        token_offset: u32,
    ) void {
        const gop = counter.map.getOrPutAssumeCapacity(token_text);
        if (counter.map.count() > file_identifier_count_max) @panic("file too large");

        if (gop.found_existing) {
            // Count occurrences on a single line as one, as a special case for imports:
            // const foo = std.foo;
            const between_tokens_text = tree.source[gop.value_ptr.offset..token_offset];
            const same_line_occurrence = mem.indexOfScalar(u8, between_tokens_text, '\n') == null;
            if (same_line_occurrence) return;
        }

        if (!gop.found_existing) gop.value_ptr.* = .{ .count = 0, .offset = 0 };
        gop.value_ptr.count += 1;
        gop.value_ptr.offset = token_offset;
    }

    pub fn get(counter: *const IdentifierCounter, token_text: []const u8) u32 {
        return counter.map.get(token_text).?.count;
    }
};

/// Detects unused constants and functions.
///
/// This is a one-side heuristic: there might be false negatives, but no false positives.
///
/// Current algorithm:
/// - Two passes.
/// - Pass 1: count how many times each identifier is mentioned in the file.
/// - Pass 2: warn about any unique identifier which is a non-public declaration.
///
/// At the moment, this is implemented using only the lexer, without looking at the AST, as that
/// seemed simpler.
fn tidy_dead_declarations(
    file: SourceFile,
    tree: *const Ast,
    counter: *IdentifierCounter,
    errors: *Errors,
) void {
    assert(counter.empty());
    defer counter.clear();

    var identifier_start: ?Ast.ByteOffset = 0;
    inline for (.{ .fill, .check }) |phase| {
        next_token: for (
            tree.tokens.items(.tag),
            tree.tokens.items(.start),
            0..,
        ) |tag, start, index_usize| {
            const index: Ast.TokenIndex = @intCast(index_usize);
            const identifier_start_previous = identifier_start;
            identifier_start = switch (tag) {
                .identifier => start,
                else => null,
            };

            const start_previous = identifier_start_previous orelse continue :next_token;
            const token_text = std.mem.trim(
                u8,
                tree.source[start_previous..start],
                &std.ascii.whitespace,
            );

            switch (phase) {
                .fill => counter.record(tree, token_text, start),
                .check => {
                    const usages = counter.get(token_text);
                    assert(usages >= 1);
                    if (usages == 1) {
                        if (tidy_dead_declarations_is_private_declaration(tree, index - 1)) {
                            errors.add_dead_declaration(file, token_text);
                        }
                    }
                },
                else => comptime unreachable,
            }
        }
    }
}

// Checks if the given identifier token refers to non-public declaration.
fn tidy_dead_declarations_is_private_declaration(
    tree: *const Ast,
    token_index: Ast.TokenIndex,
) bool {
    assert(tree.tokens.items(.tag)[token_index] == .identifier);
    var declaration_keyword = false;
    for (0..4) |context_offset| {
        const context_tag = if (token_index - context_offset < 1)
            .eof
        else
            tree.tokens.get(token_index - context_offset - 1).tag;

        if (!declaration_keyword) {
            switch (context_tag) {
                .keyword_fn, .keyword_const => declaration_keyword = true,
                // Not a declaration.
                else => return false,
            }
        } else {
            switch (context_tag) {
                .keyword_inline, .keyword_extern, .string_literal => {},
                // Public declaration can be used in a different file.
                .keyword_pub, .keyword_export => return false,
                // []const u8 or *const u8, not a declaration.
                .r_bracket, .asterisk => return false,
                // Non public declarations, never used.
                else => return true,
            }
        }
    } else unreachable;
}

test tidy_dead_declarations {
    try check_tidy_file(
        \\dead.zig
    ,
        \\ const std = @import("std");
        \\ const import_unused = std.import_unused;
        \\ pub fn public_used() void { private_used(); }
        \\ fn private_used() void {}
        \\ fn private_unused() void {}
    ,
        snap(@src(),
            \\dead.zig: error: 'import_unused' is dead code
            \\dead.zig: error: 'private_unused' is dead code
            \\
        ),
    );
}

fn tidy_ast(
    file: SourceFile,
    tree: *const Ast,
    errors: *Errors,
) void {
    if (std.mem.eql(u8, file.path, "build.zig")) return;
    if (std.mem.endsWith(u8, file.path, "build_multiversion.zig")) return;
    if (std.mem.endsWith(u8, file.path, "bindings.zig")) return;

    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    // We can implement this in a streaming fashion, but its more convenient to materialize all
    // functions. 1k functions per file should be enough even for TigerBeetle!
    var functions: [1024]struct {
        line_opening: usize,
        line_closing: usize,
    } = undefined;
    var functions_count: u32 = 0;

    for (tags, datas, 0..) |tag, data, node| {
        if (tag == .fn_decl) { // Check function length.
            const node_body = data.rhs;

            const token_opening = tree.firstToken(@intCast(node));
            const token_closing = tree.lastToken(@intCast(node_body));

            const line_opening = tree.tokenLocation(0, token_opening).line;
            const line_closing = tree.tokenLocation(0, token_closing).line;

            functions[functions_count] = .{
                .line_opening = line_opening,
                .line_closing = line_closing,
            };
            functions_count += 1;
        }
        if (is_bin_op(tag)) { // Forbid mixing bitops and arithmetics without parentheses.
            inline for (.{ data.lhs, data.rhs }) |child| {
                const tag_child = tags[child];
                if ((is_bin_op_bitwise(tag) and is_bin_op_arithmetic(tag_child)) or
                    (is_bin_op_arithmetic(tag) and is_bin_op_bitwise(tag_child)))
                {
                    const token_opening = tree.firstToken(@intCast(node));
                    const line_opening = tree.tokenLocation(0, token_opening).line;
                    errors.add_ambiguous_precedence(file, line_opening);
                }
            }
        }
    }

    tidy_defer_newlines(file, tree, errors);

    // We ratchet 70-lines-per-function TigerStyle rule from the bottom up. Some functions want
    // to be really long, and that is big. The most values is in preventing originally small
    // functions to grow over time.
    const function_length_red_zone = .{
        .min = 70, // NB: both are exclusive, so red zone is intentionally empty to start!
        .max = 70,
    };

    for (functions[0..functions_count], 0..) |f, index| {
        // Functions are sorted by the start line.
        if (index > 0) assert(functions[index - 1].line_opening < f.line_opening);

        if (index == functions_count - 1 or
            functions[index + 1].line_opening > f.line_closing)
        {
            const function_length = f.line_closing - f.line_opening + 1;
            if (function_length_red_zone.min < function_length and
                function_length < function_length_red_zone.max)
            {
                errors.add_long_function(file, f.line_opening);
            }
        }
    }
}

fn tidy_defer_newlines(file: SourceFile, tree: *const Ast, errors: *Errors) void {
    const tags = tree.tokens.items(.tag);

    var index: usize = 0;
    while (index < tags.len) : (index += 1) {
        const tag = tags[index];
        if (tag != .keyword_defer) continue;

        const semicolon_index = tidy_defer_statement_end(tags, index) orelse continue;
        const semicolon_line = tree.tokenLocation(0, @intCast(semicolon_index)).line;

        var next_index = semicolon_index + 1;
        while (next_index < tags.len and
            tidy_is_comment_token(tags[next_index])) : (next_index += 1)
        {}

        if (next_index >= tags.len) break;
        if (tags[next_index] == .eof) continue;

        const next_line = tree.tokenLocation(0, @intCast(next_index)).line;
        const next_tag = tags[next_index];
        if (next_tag == .r_brace or next_tag == .keyword_errdefer or next_tag == .keyword_defer) {
            continue;
        }

        if (next_line <= semicolon_line + 1) {
            errors.add_defer_newline(file, semicolon_line);
        }
    }
}

fn tidy_defer_statement_end(tags: []const std.zig.Token.Tag, defer_index: usize) ?usize {
    var depth: i32 = 0;

    var index: usize = defer_index + 1;
    while (index < tags.len) : (index += 1) {
        switch (tags[index]) {
            .l_paren, .l_brace, .l_bracket => depth += 1,
            .r_paren, .r_brace, .r_bracket => depth -= 1,
            else => {},
        }

        if (depth == 0) {
            switch (tags[index]) {
                .semicolon => return index,
                .r_brace => {
                    if (index + 1 < tags.len) {
                        if (tags[index + 1] == .semicolon) return index + 1;
                        if (tags[index + 1] == .keyword_else) continue;
                    }
                    return index; // defer { ... } without trailing semicolon.
                },
                else => {},
            }
        } else if (depth < 0) {
            // Unterminated defer; bail out.
            return null;
        }
    }

    return null;
}

fn tidy_is_comment_token(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .doc_comment, .container_doc_comment => true,
        else => false,
    };
}

fn is_bin_op(tag: Ast.Node.Tag) bool {
    return is_bin_op_bitwise(tag) or is_bin_op_arithmetic(tag);
}

fn is_bin_op_bitwise(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .shl, .shl_sat => true,
        .shr => true,
        .bit_xor, .bit_or, .bit_and => true,
        else => false,
    };
}

fn is_bin_op_arithmetic(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .add, .add_sat, .add_wrap => true,
        .sub, .sub_sat, .sub_wrap => true,
        .mul, .mul_sat, .mul_wrap => true,
        .div, .mod => true,
        else => false,
    };
}

test tidy_ast {
    try check_tidy_file(
        \\precedence.zig
    ,
        \\ pub const confusing = 1 + foo << 3;
        \\ pub const ok = 1 + (foo << 3);
    ,
        snap(@src(),
            \\precedence.zig:1: error: ambiguous operator precedence, add parenthesis
            \\
        ),
    );
}

test tidy_defer_newlines {
    try check_tidy_file(
        \\defer_newline.zig
    ,
        \\pub fn foo() void {
        \\    defer bar();
        \\    baz();
        \\}
        \\pub fn bar() void {}
        \\pub fn baz() void {}
    ,
        snap(@src(),
            \\defer_newline.zig:2: error: defer must be followed by a blank line
            \\
        ),
    );

    try check_tidy_file(
        \\defer_newline_ok.zig
    ,
        \\pub fn foo() void {
        \\    defer bar();
        \\
        \\    baz();
        \\}
        \\pub fn bar() void {}
        \\pub fn baz() void {}
    ,
        snap(@src(),
            \\
        ),
    );

    try check_tidy_file(
        \\defer_end_of_scope_ok.zig
    ,
        \\pub fn foo() void {
        \\    defer bar();
        \\}
        \\pub fn bar() void {}
    ,
        snap(@src(),
            \\
        ),
    );

    try check_tidy_file(
        \\defer_block_ok.zig
    ,
        \\pub fn foo() void {
        \\    defer {
        \\        _ = bar() catch {};
        \\    }
        \\
        \\    baz();
        \\}
        \\pub fn bar() anyerror!void { return; }
        \\pub fn baz() void {}
    ,
        snap(@src(),
            \\
        ),
    );

    try check_tidy_file(
        \\defer_block_missing_blank_line.zig
    ,
        \\pub fn foo() void {
        \\    defer {
        \\        _ = bar() catch {};
        \\    }
        \\    baz();
        \\}
        \\pub fn bar() anyerror!void { return; }
        \\pub fn baz() void {}
    ,
        snap(@src(),
            \\defer_block_missing_blank_line.zig:4: error: defer must be followed by a blank line
            \\
        ),
    );

    try check_tidy_file(
        \\defer_followed_by_errdefer_ok.zig
    ,
        \\pub fn foo() !void {
        \\    var tmp: i32 = undefined;
        \\    defer tmp_deinit();
        \\    errdefer tmp_log();
        \\    return tmp_use(tmp);
        \\}
        \\pub fn tmp_deinit() void {}
        \\pub fn tmp_log() void {}
        \\pub fn tmp_use(_: i32) !void { return; }
    ,
        snap(@src(),
            \\
        ),
    );

    try check_tidy_file(
        \\defer_group_ok.zig
    ,
        \\pub fn foo() void {
        \\    defer stdout();
        \\    defer stderr();
        \\
        \\    baz();
        \\}
        \\pub fn stdout() void {}
        \\pub fn stderr() void {}
        \\pub fn baz() void {}
    ,
        snap(@src(),
            \\
        ),
    );

    try check_tidy_file(
        \\defer_inline_if_blank_line_ok.zig
    ,
        \\pub fn foo() void {
        \\    defer if (bar()) {
        \\        baz();
        \\    };
        \\
        \\    baz();
        \\}
        \\pub fn bar() bool { return true; }
        \\pub fn baz() void {}
    ,
        snap(@src(),
            \\
        ),
    );

    try check_tidy_file(
        \\defer_inline_if_else_no_blank_line_ok.zig
    ,
        \\pub fn foo() void {
        \\    defer if (bar()) {
        \\        baz();
        \\    } else {
        \\        qux();
        \\    };
        \\    // else must be part of the defer statement; no blank line required here.
        \\    zap();
        \\}
        \\pub fn bar() bool { return true; }
        \\pub fn baz() void {}
        \\pub fn qux() void {}
        \\pub fn zap() void {}
    ,
        snap(@src(),
            \\
        ),
    );

    try check_tidy_file(
        \\defer_inline_block_with_comment_ok.zig
    ,
        \\pub fn foo() void {
        \\    defer if (bar()) {
        \\        baz();
        \\    };
        \\
        \\    // next statements
        \\    qux();
        \\}
        \\pub fn bar() bool { return true; }
        \\pub fn baz() void {}
        \\pub fn qux() void {}
    ,
        snap(@src(),
            \\
        ),
    );

    try check_tidy_file(
        \\defer_switch_ok.zig
    ,
        \\pub fn foo() void {
        \\    defer switch (bar()) {
        \\        .ok => {},
        \\        .leak => {},
        \\    };
        \\
        \\    baz();
        \\}
        \\pub fn bar() enum { ok, leak } { return .ok; }
        \\pub fn baz() void {}
    ,
        snap(@src(),
            \\
        ),
    );

    try check_tidy_file(
        \\defer_inline_for_ok.zig
    ,
        \\pub fn foo() void {
        \\    defer inline for (.{1, 2}) |s| {
        \\        _ = s;
        \\    };
        \\
        \\    baz();
        \\}
        \\pub fn baz() void {}
    ,
        snap(@src(),
            \\
        ),
    );

    try check_tidy_file(
        \\defer_with_catch_ok.zig
    ,
        \\pub fn foo() void {
        \\    defer bar() catch {};
        \\
        \\    baz();
        \\}
        \\pub fn bar() anyerror!void { return; }
        \\pub fn baz() void {}
    ,
        snap(@src(),
            \\
        ),
    );
}

/// Checks that each markdown document has exactly one h1.
///
/// There are two schools of thought regarding largest (`# War and Peace`)
/// headings in markdown. One school says that they are _section_ titles, so
/// you could have multiple #'s in the document. But another option is to
/// say that a single # signifies document _title_, and there should be only
/// one in a document.
///
/// We use markdown to create HTML, so # turns into h1. MDN recommends that
/// there's only a single h1 in a page:
///
/// <https://developer.mozilla.org/en-US/docs/Web/HTML/Element/Heading_Elements#avoid_using_multiple_h1_elements_on_one_page>
///
/// For this reason, we follow the second convention.
fn tidy_markdown_title(file: SourceFile, errors: *Errors) void {
    var fenced_block = false; // Avoid interpreting `# ` shell comments as titles.
    var heading_count: u32 = 0;
    var line_count: u32 = 0;
    var it = std.mem.splitScalar(u8, file.text, '\n');
    while (it.next()) |line| {
        line_count += 1;
        if (mem.startsWith(u8, line, "```")) fenced_block = !fenced_block;
        if (!fenced_block and mem.startsWith(u8, line, "# ")) heading_count += 1;
    }
    assert(!fenced_block);
    switch (heading_count) {
        // No need for a title for a short note.
        0 => if (line_count > 2) errors.add_invalid_markdown_title(file),
        1 => {},
        else => errors.add_invalid_markdown_title(file),
    }
}

test tidy_markdown_title {
    try check_tidy_file(
        \\ok.md
    ,
        \\# TigerStyle
        \\
        \\Style applies everywhere!
        \\For example, we check that markdowns contains exactly one top-level title:
        \\
        \\```
        \\# Good Document
        \\```
    ,
        snap(@src(),
            \\
        ),
    );
    try check_tidy_file(
        \\bad.md
    ,
        \\# Top Level Header
        \\
        \\Lorem Ipsum
        \\
        \\# And Another Top Level Header
    ,
        snap(@src(),
            \\bad.md: error: document should have exactly one top-level '# Title'
            \\
        ),
    );
}

// Zig's lazy compilation model makes it too easy to forget to include a file into the build --- if
// nothing imports a file, compiler just doesn't see it and can't flag it as unused.
//
// DeadFilesDetector implements heuristic detection of unused files, by "grepping" for import
// statements and flagging file which are never imported. This gives false negatives for unreachable
// cycles of files, as well as for identically-named files, but it should be good enough in
// practice.
const DeadFilesDetector = struct {
    const FileName = [64]u8;
    const FileState = struct { import_count: u32, definition_count: u32 };
    const FileMap = std.AutoArrayHashMap(FileName, FileState);

    files: FileMap,

    fn init(gpa: Allocator) DeadFilesDetector {
        return .{ .files = FileMap.init(gpa) };
    }

    fn deinit(detector: *DeadFilesDetector, _: Allocator) void {
        detector.files.deinit();
    }

    fn visit(detector: *DeadFilesDetector, file: SourceFile) Allocator.Error!void {
        assert(file.has_extension(".zig"));
        (try detector.file_state(file.path)).definition_count += 1;

        var rest: []const u8 = file.text;
        for (0..1024) |_| {
            _, rest = stdx.cut(rest, "@import(\"") orelse break;
            const import_path, rest = stdx.cut(rest, "\")").?;
            if (std.mem.endsWith(u8, import_path, ".zig")) {
                (try detector.file_state(import_path)).import_count += 1;
            }
        } else {
            std.debug.panic("file with more than 1024 imports: {s}", .{file.path});
        }
    }

    fn finish(detector: *DeadFilesDetector, errors: *Errors) void {
        defer detector.files.clearRetainingCapacity();

        for (detector.files.keys(), detector.files.values()) |name, state| {
            if (state.definition_count == 0) {
                errors.add_file_untracked(&name);
            }
            if (state.import_count == 0 and !is_entry_point(name)) {
                errors.add_file_dead(&name);
            }
        }
    }

    fn file_state(detector: *DeadFilesDetector, path: []const u8) !*FileState {
        const gop = try detector.files.getOrPut(path_to_name(path));
        if (!gop.found_existing) gop.value_ptr.* = .{ .import_count = 0, .definition_count = 0 };
        return gop.value_ptr;
    }

    fn path_to_name(path: []const u8) FileName {
        assert(std.mem.endsWith(u8, path, ".zig"));
        const basename = std.fs.path.basename(path);
        var file_name: FileName = @splat(0);
        assert(basename.len <= file_name.len);
        stdx.copy_disjoint(.inexact, u8, &file_name, basename);
        return file_name;
    }

    fn is_entry_point(file: FileName) bool {
        // Tiger-web entry points. Departs from TB's list — we don't
        // ship multiversion/jni/node bindings, but we do have:
        //   - cli.zig at repo root (the tiger-web CLI: new, build, dev)
        //   - tiger_web.zig vsr-style module hub (re-export only)
        //   - sim.zig / sim_sidecar.zig / fuzz_tests.zig (test entry points
        //     run via `zig build test`, not @import'd)
        //   - tiger_unit_tests.zig (aggregator, run via `zig build unit-test-build`)
        //   - *_benchmark.zig (each is a build.addExecutable root)
        //   - zig_sidecar.zig (separate build target)
        //   - scripts.zig (script dispatcher root)
        //   - build.zig (Zig build script convention).
        const entry_points: []const []const u8 = &.{
            "build.zig",
            "cli.zig",
            "tiger_web.zig",
            "tiger_unit_tests.zig",
            "main.zig",
            "sim.zig",
            "sim_sidecar.zig",
            "memory_snapshot_test.zig",
            // The root of the sidecar simulation's project module.
            "sim_sidecar_project.zig",
            // The root of the module that holds the browser engine's
            // sources (packages/client/), named by build.zig.
            "kissly_engine_sources.zig",
            "fuzz_tests.zig",
            "integration_tests.zig",
            "project_tests.zig",
            "scripts.zig",
            "zig_sidecar.zig",
            // Built alone by src/scripts/handoff_checks.sh, for aarch64, to read
            // the instructions its loads and stores compile to.
            "handoff_disasm.zig",
            // Rule H on threads under ThreadSanitizer: a test root of its own
            // (build.zig, unit-test), built with the sanitizer.
            "handoff_tsan_test.zig",
            // Benchmark binaries — each is its own build.addExecutable root.
            "aegis_checksum_benchmark.zig",
            "crc_frame_benchmark.zig",
            "hmac_session_benchmark.zig",
            "route_match_benchmark.zig",
            "state_machine_benchmark.zig",
            "wal_parse_benchmark.zig",
        };
        for (entry_points) |entry_point| {
            if (std.mem.startsWith(u8, &file, entry_point)) return true;
        }
        return false;
    }
};

test "tidy changelog" {
    const gpa = std.testing.allocator;

    var errors: Errors = .{};

    const changelog_buffer = try gpa.alloc(u8, 1 * MiB);
    defer gpa.free(changelog_buffer);

    // Tracked follow-up — tiger-web hasn't shipped a CHANGELOG.md
    // yet (no public releases). When the first release lands and a
    // CHANGELOG is added, remove this guard and let the test run.
    // TB enforces CHANGELOG hygiene as part of their release flow.
    const changelog = SourceFile.read("CHANGELOG.md", changelog_buffer) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };

    var line_iterator = mem.splitScalar(u8, changelog.text, '\n');
    var line_index: usize = 0;
    while (line_iterator.next()) |line| : (line_index += 1) {
        if (std.mem.endsWith(u8, line, " ")) {
            errors.add_trailing_whitespace(changelog, line_index);
        }
        const line_length = tidy_line_length(line);
        if (line_length > 100 and !tidy_line_link(line)) {
            errors.add_long_line(changelog, line_index);
        }

        if (std.mem.indexOf(u8, line, "?si=") != null) {
            errors.add_tracking(changelog, line_index);
        }
    }
    if (errors.count > 0) return error.Untidy;
    assert(errors.count == 0);
}

test "tidy no large blobs" {
    const allocator = std.testing.allocator;
    const shell = try Shell.create(allocator);
    defer shell.destroy();

    // Run `git rev-list | git cat-file` to find large blobs. This is better than looking at the
    // files in the working tree, because it catches the cases where a large file is "removed" by
    // reverting the commit.
    //
    // Zig's std doesn't provide a cross platform abstraction for piping two commands together, so
    // we begrudgingly pass the data through this intermediary process.
    const shallow = try shell.exec_stdout("git rev-parse --is-shallow-repository", .{});
    if (!std.mem.eql(u8, shallow, "false")) {
        return error.ShallowRepository;
    }

    const rev_list = try shell.exec_stdout("git rev-list --objects HEAD", .{});
    const objects = try shell.exec_stdout_options(
        .{ .stdin_slice = rev_list },
        "git cat-file --batch-check={format}",
        .{ .format = "%(objecttype) %(objectsize) %(rest)" },
    );

    var has_large_blobs = false;
    var lines = std.mem.splitScalar(u8, objects, '\n');
    while (lines.next()) |line| {
        // Parsing lines like
        //     blob 1032 client/package.json
        const blob = stdx.cut_prefix(line, "blob ") orelse continue;

        const size_string, const path = stdx.cut(blob, " ").?;
        const size = try std.fmt.parseInt(u64, size_string, 10);

        if (std.mem.eql(u8, path, "src/vsr/replica.zig")) continue; // :-)
        if (std.mem.eql(u8, path, "src/state_machine.zig")) continue; // :-|
        // History only: the sidecar simulation's one file passed
        // 256 KiB in d338e6c, and history keeps those blobs. Split by
        // subject on 2026-12-09 into sim_sidecar_harness.zig and
        // sim_sidecar_{lifecycle,round_trips,concurrency,answers,
        // workers,native,sql_values}.zig; sim_sidecar.zig is now the
        // test root that imports them, far under the limit.
        if (std.mem.eql(u8, path, "src/sim_sidecar.zig")) continue;
        if (std.mem.eql(u8, path, "src/docs_website/package-lock.json")) continue; // :-(
        // Principled — vendored SQLite amalgamation. Single-file
        // C distribution, intentionally large. Same justification
        // shape as TB's :-( for their package-lock.
        if (std.mem.eql(u8, path, "src/vendor/sqlite3/sqlite3.c")) continue;
        if (std.mem.eql(u8, path, "src/vendor/sqlite3/sqlite3.h")) continue;
        // Historical blobs in git history (untracked from current
        // tree but still in past commits). Rewriting history would
        // be destructive on a shared public repo; accept the past.
        if (std.mem.startsWith(u8, path, "kcov-out/")) continue;
        if (std.mem.startsWith(u8, path, "addons/shm/")) continue;
        if (std.mem.eql(u8, path, "packages/ts/native/shm.node")) continue;
        if (size > @divExact(MiB, 4)) {
            has_large_blobs = true;
            std.debug.print("{s}\n", .{line});
        }
    }
    if (has_large_blobs) return error.HasLargeBlobs;
}

test "tidy unix permissions" {
    const executable_files = [_][]const u8{
        "zig/download.ps1",
        "zig/download.sh",
        ".github/ci/test_aof.sh",
        "src/scripts/cfo_supervisor.sh",
        // Tiger-web additions:
        "loadtest.sh",
        "scripts/cfo_supervisor.sh", // ours, not under src/
        "packages/ts/src/bin/tigerweb-codegen.ts",
        "packages/ts/src/bin/tigerweb-sidecar.ts",
    };

    const allocator = std.testing.allocator;
    const shell = try Shell.create(allocator);
    defer shell.destroy();

    const files = try shell.exec_stdout("git ls-files -z --format {format}", .{
        .format = "%(objectmode) %(path)",
    });
    assert(files[files.len - 1] == 0);
    var lines = std.mem.splitScalar(u8, files[0 .. files.len - 1], 0);
    while (lines.next()) |line| {
        const mode, const path = stdx.cut(line, " ").?;
        errdefer std.debug.print("{s}: error: unexpected mode={s}\n", .{ path, mode });

        if (std.mem.eql(u8, mode, "100644")) {
            // Expected for most files.
        } else if (std.mem.eql(u8, mode, "100755")) {
            const expected = for (executable_files) |executable_file| {
                if (std.mem.eql(u8, path, executable_file)) break true;
            } else false;

            if (!expected) return error.UnexpectedExecutable;
        } else {
            return error.UnexpectedMode;
        }
    }
}

// Sanity check for "unexpected" files in the repository.
test "tidy extensions" {
    const allowed_extensions = std.StaticStringMap(void).initComptime(.{
        .{".c"},    .{".cs"},      .{".csproj"}, .{".css"},   .{".go"},
        .{".h"},    .{".hcl"},     .{".html"},   .{".java"},  .{".js"},
        .{".json"}, .{".md"},      .{".mod"},    .{".props"}, .{".py"},
        .{".rs"},   .{".service"}, .{".sln"},    .{".sum"},   .{".svg"},
        .{".toml"}, .{".ts"},      .{".txt"},    .{".xml"},   .{".yml"},
        .{".zig"},
        .{".zon"},
        // Tiger-web additions:
        .{".sh"}, // shell scripts (zig/download.sh, scripts/*.sh, loadtest.sh)
        .{".sql"}, // storage/schema.sql, templates/ts/schema.sql
        .{".bin"}, // packages/vectors/*.bin (cross-language test vectors)
        .{".litmus"}, // docs/internal/models/handoff/*.litmus (herd7's tests of rule H)
        .{".lock"}, // packages/rust/kissly/Cargo.lock (the Rust SDK's committed lockfile)
        // .dockerignore is a dotfile, not an extension — handled in exceptions below.
    });

    // Trimmed from TB's list to match our actual tracked files.
    // Each entry must correspond to a real file (the assertion loop
    // below panics if an exception doesn't exist).
    const exceptions = std.StaticStringMap(void).initComptime(.{
        // Common dot-files preserved from TB.
        .{".gitignore"},
        // Tiger-web specific (paths or basenames matching tracked files).
        .{"zig/download.sh"},
        .{"zig/download.ps1"},
        .{"zig/download.win.ps1"},
        // Container build files.
        .{"Dockerfile"},
        // Per-example dot-files (intentional, no extension shape).
        .{".tigerweb"},
        .{".nvmrc"},
        // Templates ship dot-prefixed files as `dot-X` to avoid
        // gitignore picking them up; renamed to `.X` on scaffold.
        .{"dot-tigerweb"},
        .{"dot-gitignore"},
        .{"dot-dockerignore"},
    });

    const allocator = std.testing.allocator;
    const shell = try Shell.create(allocator);
    defer shell.destroy();

    const paths = try list_file_paths(shell);

    for (exceptions.keys()) |exception| {
        for (paths) |path| {
            const basename = std.fs.path.basename(path);
            if (std.mem.eql(u8, exception, basename) or std.mem.eql(u8, exception, path)) {
                break;
            }
        } else {
            std.debug.panic("exception (or basename) doesn't exist: {s} ({s})", .{
                exception,
                std.fs.path.basename(exception),
            });
        }
    }

    var bad_extension = false;
    for (paths) |path| {
        if (path.len == 0) continue;
        const extension = std.fs.path.extension(path);
        if (!allowed_extensions.has(extension)) {
            const basename = std.fs.path.basename(path);
            if (!exceptions.has(basename) and !exceptions.has(path)) {
                std.debug.print("bad extension: {s}\n", .{path});
                bad_extension = true;
            }
        }
    }
    if (bad_extension) return error.BadExtension;
}

/// Tiger-web addition: every file of the TypeScript package is embedded
/// in the CLI. It writes the package into a project's node_modules
/// from a list in `cli.zig`; a file missing from the list is missing in
/// every new project, where the sidecar then fails to start. That
/// happened to `route_request.ts` (added in 0739b67, found 2026-12-04),
/// and no test in the repo's own tree can see it: here the file exists.
///
/// `gen/` is exempt: it regenerates `protocol_generated.ts` from the
/// repo's vectors and never runs in a project.
fn check_ts_package_embedded(file: SourceFile, cli_text: []const u8, errors: *Errors) void {
    assert(file.has_extension(".ts"));
    assert(cli_text.len > 0);
    const package_source = "packages/ts/src/";
    if (!std.mem.startsWith(u8, file.path, package_source)) return;
    if (std.mem.startsWith(u8, file.path, package_source ++ "gen/")) return;

    var needle_buf: [512]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "@embedFile(\"{s}\")", .{file.path}) catch {
        errors.add_ts_package_not_embedded(file);
        return;
    };
    if (std.mem.indexOf(u8, cli_text, needle) == null) {
        errors.add_ts_package_not_embedded(file);
    }
}

/// Lists all files in the repository.
/// Tiger-web addition (no TB analog — TB has no TypeScript). Walk every
/// `import … from "<relative>"`, `import("<relative>")`, and
/// `require("<relative>")` site in a `.ts` file, resolve the path
/// against the file's directory, and assert the target exists on disk.
///
/// Catches the regression class that took down `examples/ecommerce-ts/test.ts`:
/// a file gets moved or renamed (here: `adapters/call_runtime.ts` deleted in
/// 25e8c3e, `generated/` migrated to `src/generated/` in ecf5423), but
/// existing TS imports referencing the old path silently rot until the test
/// is actually invoked. `tsc --noEmit` only follows imports from configured
/// entry points; orphaned files like the dead test sit unreferenced and
/// don't fail typechecking. This walks every tracked `.ts` file.
///
/// Scope is *relative* imports only — `node:`, `npm:` package, and
/// bare-specifier imports route through Node/tsx resolution and fall
/// outside this checker's mandate.
fn check_ts_imports(file: SourceFile, errors: *Errors) !void {
    assert(file.has_extension(".ts"));
    var path_buf: [512]u8 = undefined;

    var rest: []const u8 = file.text;
    for (0..1024) |_| {
        // Find the next opening of a relative-path string. Two forms:
        //   from "./..."  /  from "../..."
        //   import("./...")  /  import("../...")  /  require("./...")  / require("../...")
        // All boil down to a `"` or `'` followed by `./` or `../`.
        const open_dq = std.mem.indexOf(u8, rest, "\"./") orelse std.math.maxInt(usize);
        const open_dq_dotdot = std.mem.indexOf(u8, rest, "\"../") orelse std.math.maxInt(usize);
        const open_sq = std.mem.indexOf(u8, rest, "'./") orelse std.math.maxInt(usize);
        const open_sq_dotdot = std.mem.indexOf(u8, rest, "'../") orelse std.math.maxInt(usize);
        const open = @min(@min(open_dq, open_dq_dotdot), @min(open_sq, open_sq_dotdot));
        if (open == std.math.maxInt(usize)) break;

        const quote = rest[open];
        const after_quote = rest[open + 1 ..];
        const close = std.mem.indexOfScalar(u8, after_quote, quote) orelse break;
        // A module specifier may carry a query (`./worker.ts?copy`
        // loads the file as a second instance): the file is what
        // precedes it.
        const import_text = after_quote[0..close];
        const import_path = import_text[0 .. std.mem.indexOfScalar(u8, import_text, '?') orelse
            import_text.len];

        // Resolve relative to the file's directory.
        const file_dir = std.fs.path.dirname(file.path) orelse ".";
        const resolved = std.fs.path.resolvePosix(
            std.heap.page_allocator,
            &.{ file_dir, import_path },
        ) catch {
            rest = after_quote[close + 1 ..];
            continue;
        };
        defer std.heap.page_allocator.free(resolved);

        // Skip native-addon and asset imports — these are build outputs,
        // not tracked source. Source-import discipline lives in a
        // different layer.
        // So is the copy of a project's handlers that runs
        // (`tigerweb/run/`, `annotation_client.zig`): every build
        // writes it, a project's generated module imports its handlers
        // from it, and it is not committed.
        if (std.mem.endsWith(u8, resolved, ".node") or
            std.mem.endsWith(u8, resolved, ".json") or
            std.mem.endsWith(u8, resolved, ".wasm") or
            std.mem.indexOf(u8, resolved, "/tigerweb/run/") != null)
        {
            rest = after_quote[close + 1 ..];
            continue;
        }

        // Check existence. Source-file resolution rules:
        //   - bare path: try as-is, then with `.ts` appended
        //   - `.ts`: try as-is
        //   - `.js`: TS-emits-`.js` convention — also try the `.ts`
        //     sibling, since strict ESM requires the runtime extension
        //     (`./foo.js`) even when source is `./foo.ts`.
        const exists = blk: {
            std.fs.cwd().access(resolved, .{}) catch {
                if (std.mem.endsWith(u8, resolved, ".ts")) break :blk false;
                if (std.mem.endsWith(u8, resolved, ".js")) {
                    const ts_sibling = std.fmt.bufPrint(
                        &path_buf,
                        "{s}.ts",
                        .{resolved[0 .. resolved.len - 3]},
                    ) catch break :blk false;
                    std.fs.cwd().access(ts_sibling, .{}) catch break :blk false;
                    break :blk true;
                }
                const with_ts = std.fmt.bufPrint(
                    &path_buf,
                    "{s}.ts",
                    .{resolved},
                ) catch break :blk false;
                std.fs.cwd().access(with_ts, .{}) catch break :blk false;
                break :blk true;
            };
            break :blk true;
        };

        if (!exists) {
            const offset = (@intFromPtr(rest.ptr) + open) - @intFromPtr(file.text.ptr);
            errors.add_missing_ts_import(
                file,
                file.line_number(offset) - 1,
                import_path,
                resolved,
            );
        }

        rest = after_quote[close + 1 ..];
    } else {
        std.debug.panic("file with more than 1024 imports: {s}", .{file.path});
    }
}

fn list_file_paths(shell: *Shell) ![]const []const u8 {
    var result = std.ArrayList([]const u8).init(shell.arena.allocator());

    const files = try shell.exec_stdout("git ls-files -z", .{});
    assert(files.len > 0);
    assert(files[files.len - 1] == 0);
    var lines = std.mem.splitScalar(u8, files[0 .. files.len - 1], 0);
    while (lines.next()) |line| {
        assert(line.len > 0);
        try result.append(line);
    }

    return result.items;
}
