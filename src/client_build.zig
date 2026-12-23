//! The client's build: in the string and template literals of a
//! project's TypeScript handlers it finds the three client pieces (a
//! signals script, an `on<event>="..."` attribute, a `{{ }}`), refuses
//! what the design refuses (`docs/plans/client-light-state.md`, "What
//! the build refuses", and `client-travel.md`), compiles each piece to
//! a function of the one generated client file (`table_write`), and
//! rewrites the literals of the copy of the handlers that runs:
//!
//!     on<event>="code"     is  data-k-h-<event>="<id>"
//!     {{expr}} in text     is  <!--k:<id>-->first value<!--/k-->
//!     name="..{{e}}.."     is  name="first value" data-k-a-<id>
//!     <textarea>..{{e}}    is  <textarea data-k-a-<id>>first value
//!     <head ...>           is  followed by the engine's script element
//!
//! and every line is where it was. The server reads no markup: what the
//! build marked is all the engine binds.
//!
//! Ported from the sixth experiment's `build/build.js` (pass 1 in
//! `client_markup.zig`, the rest here), with tree-sitter's tree for
//! acorn's (`client_js.zig`).
//!
//! A project none of whose literals writes the client's syntax is built
//! as it was before the client existed: nothing refused, nothing
//! rewritten, no client file (`Output.active`). So a page of the
//! Datastar path, with an inline `<script>` the policy would refuse, is
//! left alone until its project writes a piece.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;

const diagnostic = @import("build_diagnostic.zig");
const html = @import("client_html.zig");
const js = @import("client_js.zig");
const literals_reader = @import("client_literals.zig");
const markup = @import("client_markup.zig");
const sql = @import("annotation_sql.zig");
const body_checks = @import("annotation_body_checks.zig");

const Span = diagnostic.Span;
const Kind = diagnostic.Kind;
const File = diagnostic.File;
const Literal = literals_reader.Literal;
const Resolution = js.Resolution;
const none = html.none;
const span_of = markup.span_of;
const hole_span = markup.hole_span;

/// An operation a page may call: one with a route.
pub const Operation = struct {
    name: []const u8,
    method: []const u8,
    path: []const u8,
    params: []const []const u8,
    live: bool,
    read: bool,
};

/// A `[render]`'s body, for the rule that a read's render sends no
/// signal the browser's code assigns.
pub const Render = struct { file: u16, body: Span, read: bool };

pub const Input = struct {
    files: []const File,
    /// The files whose literals are read, by index into `files`: the
    /// TypeScript ones.
    sources: []const u16,
    operations: []const Operation,
    renders: []const Render,
    development: bool,
    /// The scanned directory as the files' paths begin with it, and as a
    /// path from the project's directory, where the copy that runs is
    /// laid out by (`annotation_client.zig`). Null: the files' paths are
    /// from the project's directory already.
    source_dir: ?SourceDir = null,
};

pub const SourceDir = struct { given: []const u8, project: []const u8 };

pub const Output = struct {
    /// The project writes the client's syntax.
    active: bool,
    /// The client file, `project.generated.js`: the table the engine is
    /// joined with. Empty when not active.
    table: []const u8,
    /// The engine's file, the bytes served at `/kissly-<digest>.js`:
    /// null until the engine is joined (`engine_file`).
    engine: ?[]const u8,
    /// The digest the engine's script element names, 32 hex.
    digest: [32]u8,
    /// One per source, in `Input.sources`' order: the source as the
    /// copy that runs holds it.
    copies: []const []const u8,
    /// Where each compiled piece is in `table`, and in the project: how
    /// a place a JavaScript parser names in the client file is a place
    /// in a handler file (`module_check`). In the table's order.
    pieces: []const TablePiece = &.{},
};

/// A compiled piece in the client file: `table[start..end]`, its
/// `// path:line:column` line included, and where its text begins in
/// its file.
pub const TablePiece = struct { start: u32, end: u32, file: u16, offset: u32 };

/// The engine's script element, written after every page's `<head>`.
pub fn engine_tag(arena: std.mem.Allocator, digest: [32]u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "<script src=/kissly-{s}.js></script>", .{&digest});
}

/// The seam where the engine's bytes go: the engine of
/// `packages/client/` joined with the table into the one file a browser
/// loads (`packages/client/bundle.js` does it in node today). Null
/// until that join is built into the tool; the digest is then the
/// table's, which changes exactly when the compiled pieces or the
/// routes do.
pub fn engine_file(arena: std.mem.Allocator, table: []const u8) !?[]const u8 {
    _ = arena;
    _ = table;
    return null;
}

/// What a handler is wrapped in to be read as JavaScript: the function
/// the table holds, so that what the build reads declares what the
/// browser's does. Read as async, since it may `await` an operation's
/// promise (client-light-state.md, "What a developer writes"); compiled
/// async only when its own code awaits (`handler_compile`): a plain
/// handler stays a plain function, whose `return false` the engine
/// takes as an inline handler's and whose throw it catches.
const handler_prefix = "(async function ($ks, $kf, operation, event) {\n";
const handler_suffix = "\n})";

const Errors = error{ Refused, OutOfMemory };

// =====================================================================
// The project
// =====================================================================

pub fn build(arena: std.mem.Allocator, list: *diagnostic.List, input: Input) !Output {
    var project: Project = .{ .arena = arena, .list = list, .input = input };
    const files = try arena.alloc(FileBuild, input.sources.len);
    var active = false;
    for (input.sources, files) |file_index, *file| {
        const content = input.files[file_index].content;
        const read = try literals_reader.read(arena, content, "//");
        file.* = .{
            .project = &project,
            .file = file_index,
            .content = content,
            .literals = read.items,
            .calls = read.calls,
            .failure = read.failure,
            .pass = try markup.pass_run(arena, content, read.items),
        };
        if (file.pass.pieces.syntax) active = true;
        for (read.calls) |call| {
            if (call.name == .js) active = true;
        }
    }
    const copies = try arena.alloc([]const u8, files.len);
    if (!active) {
        for (files, copies) |*file, *copy| copy.* = file.content;
        return .{
            .active = false,
            .table = "",
            .engine = null,
            .digest = @splat('0'),
            .copies = copies,
        };
    }
    for (files) |*file| try file.pass_one_report();
    for (files) |*file| try file.imports_check();
    for (files) |*file| try file.scripts_read();
    for (files) |*file| try file.compile();
    for (files) |*file| try file.codes_read();
    try project.renders_check(files);

    const table = try table_write_of(&project);
    const engine = try engine_file(arena, table);
    var digest: [32]u8 = undefined;
    digest_hex(engine orelse table, &digest);
    const tag = try engine_tag(arena, digest);
    for (files, copies) |*file, *copy| copy.* = try file.rewrite(tag);
    return .{
        .active = true,
        .table = table,
        .engine = engine,
        .digest = digest,
        .copies = copies,
        .pieces = project.pieces.items,
    };
}

/// The first 16 bytes of SHA-256, as 32 lower-case hex digits.
fn digest_hex(bytes: []const u8, out: *[32]u8) void {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    out.* = std.fmt.bytesToHex(hash[0..16].*, .lower);
}

const Entry = struct {
    id: u32,
    code: []const u8,
    file: u16,
    offset: u32,
    resolutions: []const Named,
};

const Named = struct { name: []const u8, resolution: Resolution };

const Attribute = struct {
    id: u32,
    file: u16,
    offset: u32,
    name_json: []const u8,
    parts_json: []const u8,
};

const Code = struct { keys: []const []const u8, file: u16, offset: u32 };

const Map = std.StringArrayHashMapUnmanaged(Entry);

const Project = struct {
    arena: std.mem.Allocator,
    list: *diagnostic.List,
    input: Input,
    handlers: Map = .{},
    texts: Map = .{},
    scripts: Map = .{},
    attributes: std.StringArrayHashMapUnmanaged(Attribute) = .{},
    codes: std.StringArrayHashMapUnmanaged(Code) = .{},
    handler_next: u32 = 0,
    text_next: u32 = 0,
    attribute_next: u32 = 0,
    /// The signals the browser's code assigns, in any file.
    assigned: std.StringHashMapUnmanaged(void) = .{},
    /// Every name a signals script of the project declares for the
    /// page: its `sig`s and its functions. A `{{ }}` that reads none of
    /// them reads no signal (`binding_compile`).
    declared: std.StringHashMapUnmanaged(void) = .{},
    /// The compiled pieces as the table holds them (`table_write_of`).
    pieces: std.ArrayListUnmanaged(TablePiece) = .{},

    fn refuse(project: *Project, kind: Kind, file: u16, span: Span, options: struct {
        name: []const u8 = "",
        related: ?diagnostic.Related = null,
    }) Errors {
        project.list.add(diagnostic.make(kind, file, span, .{
            .annotation = null,
            .name = options.name,
            .related = options.related,
        }));
        return error.Refused;
    }

    fn operation_known(project: *const Project, name: []const u8) bool {
        for (project.input.operations) |operation| {
            if (std.mem.eql(u8, operation.name, name)) return true;
        }
        return false;
    }

    /// A read's render sends no signal the browser's code assigns: the
    /// page would show the server's value over what the visitor typed.
    fn renders_check(project: *Project, files: []FileBuild) !void {
        for (project.input.renders) |render| {
            if (!render.read) continue;
            const file = for (files) |*file| {
                if (file.file == render.file) break file;
            } else continue;
            for (file.calls) |call| {
                if (call.name != .signals) continue;
                if (call.open < render.body.start or call.open >= render.body.end) continue;
                const keys = object_keys(project.arena, file.content, call.open + 1) catch |err|
                    switch (err) {
                        error.NotObject => continue,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                for (keys.items) |key| {
                    if (!project.assigned.contains(key.name)) continue;
                    project.refuse(.client_signal_sent_by_read, file.file, key.span, .{
                        .name = key.name,
                    }) catch {};
                }
            }
        }
    }

    /// The table's entry for `key`, made once: the same text compiled
    /// another way is refused, naming the name that differs.
    fn put(
        project: *Project,
        map: *Map,
        next: ?*u32,
        key: []const u8,
        code: []const u8,
        file: u16,
        where: Span,
        resolutions: []const Named,
    ) Errors!*const Entry {
        if (map.getPtr(key)) |seen| {
            if (std.mem.eql(u8, seen.code, code)) return seen;
            const name = resolution_differs(seen.resolutions, resolutions);
            return project.refuse(.client_same_text_two_ways, file, where, .{
                .name = name,
                .related = .{ .file = seen.file, .span = .{
                    .start = seen.offset,
                    .end = seen.offset + 1,
                } },
            });
        }
        var id: u32 = 0;
        if (next) |counter| {
            id = counter.*;
            counter.* += 1;
        }
        try map.put(project.arena, key, .{
            .id = id,
            .code = code,
            .file = file,
            .offset = where.start,
            .resolutions = resolutions,
        });
        return map.getPtr(key).?;
    }
};

fn resolution_of(resolutions: []const Named, name: []const u8) ?Resolution {
    for (resolutions) |named| {
        if (std.mem.eql(u8, named.name, name)) return named.resolution;
    }
    return null;
}

/// The first name the two pieces resolve differently: present in one,
/// or another kind in the other. Two codes that differ differ in one.
fn resolution_differs(a: []const Named, b: []const Named) []const u8 {
    for (a) |named| {
        if (resolution_of(b, named.name) != named.resolution) return named.name;
    }
    for (b) |named| {
        if (resolution_of(a, named.name) != named.resolution) return named.name;
    }
    // The same names the same ways and still another code: the build
    // compiles a text from its names alone.
    unreachable;
}

// =====================================================================
// A file
// =====================================================================

/// What a signal's first value shows without the engine: the value's
/// text, when the build knows it.
const SignalValue = union(enum) {
    /// The server's (`${value(...)}`): unknown to the build.
    server,
    value: struct { text: ?[]const u8, truthy: bool },
};

const ScriptRead = struct {
    script: markup.Script,
    /// The script's content, from past its tag's `>`.
    content: []const u8,
    content_start: u32,
    code_start: u32,
    tree: js.Tree,
    /// The `sig`s: each one's name and first value's node in `sigs_tree`.
    sigs: []const Sig,
    sigs_tree: js.Tree,
    /// Values that are no literal: refused after `sig_reads_signal`,
    /// which says more.
    not_values: []const Sig,
    names: []const []const u8,
    functions: []const []const u8,
    key: []const u8,
};

const Sig = struct { name: []const u8, name_node: u32, value: u32 };

const Edit = struct {
    start: u32,
    end: u32,
    text: []const u8,
    /// The engine's script element, written at `rewrite`.
    head: bool = false,
};

const FileBuild = struct {
    project: *Project,
    file: u16,
    content: []const u8,
    literals: []const Literal,
    calls: []const literals_reader.Call,
    failure: ?literals_reader.Failure,
    pass: markup.Pass,
    /// The signals the file's scripts declare, and where first.
    signals: std.StringArrayHashMapUnmanaged(u32) = .{},
    values: std.StringHashMapUnmanaged(SignalValue) = .{},
    functions: std.StringHashMapUnmanaged(void) = .{},
    others: std.StringHashMapUnmanaged(void) = .{},
    scripts: std.ArrayListUnmanaged(ScriptRead) = .{},
    edits: std.ArrayListUnmanaged(Edit) = .{},

    fn refuse(file: *FileBuild, kind: Kind, span: Span, name: []const u8) Errors {
        return file.project.refuse(kind, file.file, span, .{ .name = name });
    }

    fn pass_one_report(file: *FileBuild) !void {
        if (file.failure) |failure| {
            const kind: Kind = switch (failure.reason) {
                .nesting => .client_literals_too_deep,
                .unreadable => .client_literals_unreadable,
            };
            const end = @min(failure.offset + 1, @as(u32, @intCast(file.content.len)));
            file.refuse(kind, .{ .start = failure.offset, .end = end }, "") catch {};
        }
        for (file.pass.refusals.items) |refusal| {
            file.refuse(refusal.kind, refusal.span, refusal.name) catch {};
        }
    }

    /// `text` in place of the literal's value from `a` to `b`, the
    /// span's line breaks kept after it so that every line stays where
    /// it was. Nothing pads a `String.raw` literal, where a backslash
    /// and a line break are both part of the value: its line breaks are
    /// returned, for the caller to write where markup ignores them
    /// (`lines_keep`).
    fn replace(
        file: *FileBuild,
        literal: *const Literal,
        a: usize,
        b: usize,
        text: []const u8,
    ) !u32 {
        assert(rewrite_safe(text));
        const start = literal.offset_of(a);
        const end = literal.offset_of(b);
        assert(start <= end);
        const lines: u32 = @intCast(std.mem.count(u8, file.content[start..end], "\n"));
        var padded: std.ArrayListUnmanaged(u8) = .{};
        try padded.appendSlice(file.project.arena, text);
        if (!literal.raw) {
            for (0..lines) |_| {
                try padded.appendSlice(file.project.arena, literals_reader.line_break);
            }
        }
        try file.edits.append(
            file.project.arena,
            .{ .start = start, .end = end, .text = padded.items },
        );
        return if (literal.raw) lines else 0;
    }

    /// `lines` line breaks at `at`, where markup ignores them: between a
    /// tag's attributes, or in a comment of their own in text.
    fn lines_keep(
        file: *FileBuild,
        literal: *const Literal,
        at: usize,
        lines: u32,
        where: enum { tag, text },
    ) !void {
        if (lines == 0) return;
        assert(literal.raw);
        var text: std.ArrayListUnmanaged(u8) = .{};
        if (where == .text) try text.appendSlice(file.project.arena, "<!--");
        try text.appendNTimes(file.project.arena, '\n', lines);
        if (where == .text) try text.appendSlice(file.project.arena, "-->");
        const offset = literal.offset_of(at);
        try file.edits.append(file.project.arena, .{
            .start = offset,
            .end = offset,
            .text = text.items,
        });
    }

    fn insert(
        file: *FileBuild,
        literal: *const Literal,
        at: usize,
        text: []const u8,
        head: bool,
    ) !void {
        assert(rewrite_safe(text));
        const offset = literal.offset_of(at);
        try file.edits.append(file.project.arena, .{
            .start = offset,
            .end = offset,
            .text = text,
            .head = head,
        });
    }

    fn resolver(
        file: *const FileBuild,
        own: ?*const std.StringHashMapUnmanaged(void),
    ) FileResolver {
        return .{ .file = file, .own = own };
    }

    /// The file's path from the project's directory.
    fn project_path(file: *const FileBuild) ![]const u8 {
        const path = file.project.input.files[file.file].path;
        const dir = file.project.input.source_dir orelse return path;
        assert(std.mem.startsWith(u8, path, dir.given));
        return std.mem.concat(file.project.arena, u8, &.{ dir.project, path[dir.given.len..] });
    }

    /// An import by a relative path that leaves the project's directory:
    /// from the copy that runs (`tigerweb/run/`, laid out as the project
    /// is) the same path leads somewhere else, and the server would not
    /// start. Type-only imports are not in what runs.
    fn imports_check(file: *FileBuild) !void {
        const path = try file.project_path();
        var depth_file: i32 = 0;
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            depth_file += 1;
        }
        // The file's own name is no directory.
        depth_file -= 1;
        for (file.literals) |*literal| {
            if (literal.holes.len > 0 or literal.parent != null) continue;
            if (!std.mem.startsWith(u8, literal.text, "../")) continue;
            if (!import_specifier(file.content, literal.span.start)) continue;
            var depth = depth_file;
            var segments = std.mem.splitScalar(u8, literal.text, '/');
            const leaves = while (segments.next()) |segment| {
                if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
                depth += if (std.mem.eql(u8, segment, "..")) -1 else 1;
                if (depth < 0) break true;
            } else false;
            if (leaves) file.refuse(.client_import_leaves_project, literal.span, "") catch {};
        }
    }

    // -----------------------------------------------------------------
    // The signals scripts
    // -----------------------------------------------------------------

    fn scripts_read(file: *FileBuild) !void {
        for (file.pass.pieces.scripts.items) |script| {
            file.script_read(script) catch |err| switch (err) {
                error.Refused => {},
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
        var names = file.signals.iterator();
        while (names.next()) |entry| {
            const name = entry.key_ptr.*;
            if (file.functions.contains(name) or file.others.contains(name)) {
                const at = entry.value_ptr.*;
                file.refuse(.client_name_collides, .{
                    .start = at,
                    .end = at + @as(u32, @intCast(name.len)),
                }, name) catch {};
            }
        }
    }

    fn script_read(file: *FileBuild, script: markup.Script) Errors!void {
        const arena = file.project.arena;
        const literal = &file.literals[script.literal];
        const tokens = file.pass.pieces.tokens[script.literal].?;
        const tag = tokens.tags[script.tag];
        const content_start = tag.content.?.start;
        const content = literal.text[content_start..tag.content.?.end];
        var read: ScriptRead = undefined;
        read.script = script;
        read.content = content;
        read.content_start = content_start;

        const sigs_source = try arena.dupe(u8, content);
        const candidates = try sig_candidates(arena, content);
        for (candidates) |at| stdx.copy_disjoint(.exact, u8, sigs_source[at..][0..3], "let");
        const parsed = try file.parse(literal, content_start, sigs_source, .client_script_syntax);
        // A candidate that is no declaration was in a string or a
        // comment: put back as it was.
        var real: std.ArrayListUnmanaged(u32) = .{};
        for (candidates) |at| {
            if (declaration_at(&parsed, at)) {
                try real.append(arena, at);
            } else {
                stdx.copy_disjoint(.exact, u8, sigs_source[at..][0..3], "sig");
            }
        }
        read.sigs_tree = parsed;
        try file.sigs_read(literal, &read, real.items);
        try file.script_code(literal, &read);
        try file.scripts.append(arena, read);
    }

    /// `text` parsed, or refused with `kind` at the place tree-sitter
    /// could not read, `text` being the literal's from `base`.
    fn parse(
        file: *FileBuild,
        literal: *const Literal,
        base: usize,
        text: []const u8,
        kind: Kind,
    ) Errors!js.Tree {
        return switch (try js.parse(file.project.arena, text)) {
            .tree => |tree| tree,
            .syntax_error => |at| file.refuse(kind, span_of(literal, base + at, base + at + 1), ""),
            .too_deep => |at| file.refuse(
                .client_code_too_deep,
                span_of(literal, base + at, base + at + 1),
                "",
            ),
        };
    }

    fn sigs_read(
        file: *FileBuild,
        literal: *const Literal,
        read: *ScriptRead,
        real: []const u32,
    ) Errors!void {
        const arena = file.project.arena;
        const tree = &read.sigs_tree;
        const base = read.content_start;
        var sigs: std.ArrayListUnmanaged(Sig) = .{};
        var not_values: std.ArrayListUnmanaged(Sig) = .{};
        var names: std.ArrayListUnmanaged([]const u8) = .{};
        var previous: u32 = 0;
        var code_start: u32 = 0;
        for (tree.children_of(tree.root)) |statement| {
            const node = tree.node(statement);
            if (node.kind != .lexical_declaration) break;
            if (std.mem.indexOfScalar(u32, real, node.start) == null) break;
            const gap = read.content[previous..node.start];
            if (std.mem.trim(u8, gap, " \t\r\n\x0C").len != 0) {
                return file.refuse(
                    .client_sig_not_first,
                    span_of(literal, base + previous, base + node.start),
                    "",
                );
            }
            previous = node.end;
            code_start = node.end;
            const sig = try file.sig_read(literal, read, statement, names.items);
            try names.append(arena, sig.name);
            if (try file.sig_value(literal, read, sig)) |value| {
                const entry = try file.values.getOrPut(arena, sig.name);
                if (!entry.found_existing) entry.value_ptr.* = value;
            } else {
                try not_values.append(arena, sig);
            }
            try sigs.append(arena, sig);
        }
        for (real) |at| {
            const declared = for (sigs.items) |sig| {
                if (tree.node(sig.name_node).start > at and at + 3 + 32 > 0 and
                    sig_statement_start(tree, sig) == at) break true;
            } else false;
            if (!declared) {
                return file.refuse(
                    .client_sig_not_first,
                    span_of(literal, base + at, base + at + 3),
                    "",
                );
            }
        }
        read.sigs = sigs.items;
        read.not_values = not_values.items;
        read.names = names.items;
        read.code_start = code_start;
    }

    fn sig_read(
        file: *FileBuild,
        literal: *const Literal,
        read: *const ScriptRead,
        statement: u32,
        declared: []const []const u8,
    ) Errors!Sig {
        const tree = &read.sigs_tree;
        const base = read.content_start;
        const node = tree.node(statement);
        var declarators: u32 = 0;
        var declarator: u32 = 0;
        for (tree.children_of(statement)) |child| {
            if (tree.node(child).kind == .variable_declarator) {
                declarators += 1;
                declarator = child;
            }
        }
        const name_node = if (declarators == 1) tree.field_child(declarator, .name) else null;
        if (name_node == null or tree.node(name_node.?).kind != .identifier) {
            return file.refuse(
                .client_sig_not_one_name,
                span_of(literal, base + node.start, base + node.start + 3),
                "",
            );
        }
        const name = tree.text(name_node.?);
        const name_span = span_of(
            literal,
            base + tree.node(name_node.?).start,
            base + tree.node(name_node.?).end,
        );
        if (read.content[node.end - 1] != ';') {
            return file.refuse(
                .client_sig_without_semicolon,
                span_of(literal, base + node.start, base + node.end),
                name,
            );
        }
        for (declared) |other| {
            if (std.mem.eql(
                u8,
                other,
                name,
            )) return file.refuse(.client_sig_declared_twice, name_span, name);
        }
        const value = tree.field_child(declarator, .value) orelse
            return file.refuse(.client_sig_without_value, name_span, name);
        const entry = try file.signals.getOrPut(file.project.arena, name);
        if (!entry.found_existing) entry.value_ptr.* = name_span.start;
        try file.project.declared.put(file.project.arena, name, {});
        return .{ .name = name, .name_node = name_node.?, .value = value };
    }

    /// A `sig`'s first value: the server's through the encoder, or a
    /// literal written as JSON. Null: no literal (refused later).
    fn sig_value(
        file: *FileBuild,
        literal: *const Literal,
        read: *const ScriptRead,
        sig: Sig,
    ) Errors!?SignalValue {
        const tree = &read.sigs_tree;
        const base = read.content_start;
        const value = tree.node(sig.value);
        const text = tree.text(sig.value);
        if (value.kind == .identifier) {
            for (literal.holes) |hole| {
                if (!std.mem.eql(u8, hole.name, text)) continue;
                if (!encoder_call(file.content, hole.expression)) {
                    return file.refuse(.client_sig_encoder_required, hole_span(hole), sig.name);
                }
                return .server;
            }
        }
        for (literal.holes) |hole| {
            if (hole.start >= base + value.start and hole.start < base + value.end) {
                return file.refuse(
                    .client_sig_not_a_value,
                    span_of(literal, base + value.start, base + value.end),
                    sig.name,
                );
            }
        }
        const literal_value = switch (value.kind) {
            .string, .number, .true, .false, .unary_expression, .template_string => true,
            else => false,
        };
        if (!literal_value) return null;
        if (value.kind == .unary_expression) {
            const operand = tree.field_child(sig.value, .argument);
            const minus = std.mem.startsWith(u8, text, "-");
            if (!minus or operand == null or tree.node(operand.?).kind != .number) return null;
        }
        if (value.kind == .template_string) {
            for (tree.children_of(sig.value)) |child| {
                if (tree.node(child).kind == .template_substitution) return null;
            }
        }
        if (json_number(text)) {
            const number = std.fmt.parseFloat(f64, text) catch unreachable;
            // `1e999`: JSON as written, Infinity as the engine reads it.
            if (!std.math.isFinite(number)) {
                return file.refuse(
                    .client_sig_not_finite,
                    span_of(literal, base + value.start, base + value.end),
                    sig.name,
                );
            }
        }
        return try json_value(file.project.arena, text) orelse
            file.refuse(
                .client_sig_not_json,
                span_of(literal, base + value.start, base + value.end),
                sig.name,
            );
    }

    fn script_code(file: *FileBuild, literal: *const Literal, read: *ScriptRead) Errors!void {
        const arena = file.project.arena;
        const base = read.content_start;
        const code = read.content[read.code_start..];
        for (literal.holes) |hole| {
            if (hole.start >= base + read.code_start and hole.start < base + read.content.len) {
                return file.refuse(.client_hole_in_script, hole_span(hole), "");
            }
        }
        try file.backslash_check(literal, base + read.code_start, base + read.content.len);
        read.tree = try file.parse(literal, base + read.code_start, code, .client_script_syntax);
        // The script is compiled as a function's body that returns the
        // script's functions at its end.
        if (js.own_of(&read.tree, read.tree.root).return_first) |found| {
            const at = base + read.code_start + read.tree.node(found).start;
            return file.refuse(
                .client_script_return,
                span_of(literal, at, at + "return".len),
                "",
            );
        }
        // The engine reads the `sig`s with a few lines and no parser:
        // what it reads must be what the build read.
        const engine = try engine_signals_read(arena, read.content, literal.holes);
        const agrees = engine.names.len == read.names.len and
            std.mem.eql(u8, engine.code, code) and
            for (engine.names, read.names) |a, b| {
                if (!std.mem.eql(u8, a, b)) break false;
            } else true;
        if (!agrees) {
            return file.refuse(
                .client_sig_unreadable,
                span_of(literal, base, base + read.code_start),
                "",
            );
        }
        var key: std.ArrayListUnmanaged(u8) = .{};
        for (read.names, 0..) |name, index| {
            if (index > 0) try key.append(arena, ',');
            try key.appendSlice(arena, name);
        }
        try key.append(arena, '\n');
        try key.appendSlice(arena, code);
        read.key = key.items;
        var functions: std.ArrayListUnmanaged([]const u8) = .{};
        const tree = &read.tree;
        for (tree.children_of(tree.root)) |statement| {
            const kind = tree.node(statement).kind;
            if (kind != .function_declaration and kind != .generator_function_declaration) continue;
            const name = tree.field_child(statement, .name) orelse continue;
            try functions.append(arena, tree.text(name));
        }
        read.functions = functions.items;
        var top = try js.top_level_names(arena, tree, tree.root);
        var names = top.keyIterator();
        while (names.next()) |name| {
            const function = for (functions.items) |f| {
                if (std.mem.eql(u8, f, name.*)) break true;
            } else false;
            if (function) {
                try file.functions.put(arena, name.*, {});
                try file.project.declared.put(arena, name.*, {});
            } else {
                try file.others.put(arena, name.*, {});
            }
        }
    }

    /// Rule 5: a backslash in client code inside a string, which the
    /// server's language would read as an escape (`\S` is `S`), but
    /// before a backtick or `$`, which is how client code writes its own
    /// (rule 3).
    fn backslash_check(file: *FileBuild, literal: *const Literal, a: usize, b: usize) Errors!void {
        const start = literal.offset_of(a);
        const end = literal.offset_of(b);
        var at = start;
        while (at < end) : (at += 1) {
            if (file.content[at] != '\\') continue;
            const next = if (at + 1 < file.content.len) file.content[at + 1] else 0;
            if (next == '`' or next == '$') {
                at += 1;
                continue;
            }
            return file.refuse(.client_backslash, .{ .start = at, .end = at + 1 }, "");
        }
    }

    // -----------------------------------------------------------------
    // Compiling the pieces
    // -----------------------------------------------------------------

    fn compile(file: *FileBuild) !void {
        for (file.scripts.items) |*read| {
            file.script_compile(read) catch |err| switch (err) {
                error.Refused => {},
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
        for (file.pass.pieces.handlers.items) |handler| {
            file.handler_compile(handler) catch |err| switch (err) {
                error.Refused => {},
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
        const ids = try file.project.arena.alloc(?u32, file.pass.pieces.bindings.items.len);
        for (file.pass.pieces.bindings.items, ids) |binding, *id| {
            id.* = file.binding_compile(binding) catch |err| switch (err) {
                error.Refused => null,
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
        try file.bound_compile(ids);
        for (file.pass.pieces.heads.items) |head| {
            try file.insert(&file.literals[head.literal], head.at, "", true);
        }
    }

    fn script_compile(file: *FileBuild, read: *const ScriptRead) Errors!void {
        const arena = file.project.arena;
        const literal = &file.literals[read.script.literal];
        const base = read.content_start;
        for (read.sigs) |sig| {
            const value_resolver = file.resolver(null);
            const reads = try js.signal_edits(arena, &read.sigs_tree, sig.value, SignalsOnly{
                .inner = value_resolver,
            });
            if (reads.references.len > 0) {
                const first = read.sigs_tree.node(reads.references[0].node);
                return file.refuse(
                    .client_sig_reads_signal,
                    span_of(literal, base + first.start, base + first.end),
                    reads.references[0].name,
                );
            }
        }
        for (read.not_values) |sig| {
            const value = read.sigs_tree.node(sig.value);
            return file.refuse(
                .client_sig_not_a_value,
                span_of(literal, base + value.start, base + value.end),
                sig.name,
            );
        }
        var own = try js.top_level_names(arena, &read.tree, read.tree.root);
        const resolve = file.resolver(&own);
        const edits = try js.signal_edits(arena, &read.tree, read.tree.root, resolve);
        const position: Position = .{
            .literal = literal,
            .base = base + read.code_start,
            .offsets = null,
        };
        try file.checks(&read.tree, edits.references, position, .script);
        const compiled = try js.edits_apply(arena, read.tree.source, edits.edits);
        var returned: std.ArrayListUnmanaged(u8) = .{};
        for (read.functions, 0..) |name, index| {
            if (index > 0) try returned.appendSlice(arena, ", ");
            try returned.appendSlice(arena, name);
        }
        const code = try std.fmt.allocPrint(
            arena,
            "function ($ks, $kf, operation) {{{s}\nreturn {{ {s} }}\n}}",
            .{ compiled, returned.items },
        );
        try file.function_check(literal, base, code, .client_script_syntax, "");
        _ = try file.project.put(
            &file.project.scripts,
            null,
            read.key,
            code,
            file.file,
            span_of(literal, base, base + 1),
            try named_of(arena, edits.references),
        );
    }

    fn handler_compile(file: *FileBuild, handler: markup.Handler) Errors!void {
        const arena = file.project.arena;
        const literal = &file.literals[handler.literal];
        const tokens = file.pass.pieces.tokens[handler.literal].?;
        const attribute = tokens.attributes[handler.attribute];
        try file.backslash_check(literal, attribute.value_start, attribute.value_end);
        const decoded = try file.decode(literal, attribute.value_start, attribute.value_end);
        const code = try std.mem.concat(
            arena,
            u8,
            &.{ handler_prefix, decoded.text, handler_suffix },
        );
        const position: Position = .{
            .literal = literal,
            .base = 0,
            .offsets = decoded.offsets,
            .skip = handler_prefix.len,
        };
        const tree = switch (try js.parse(arena, code)) {
            .tree => |tree| tree,
            .syntax_error => |at| return file.refuse(
                .client_handler_syntax,
                position.span(at),
                attribute.name,
            ),
            .too_deep => |at| return file.refuse(.client_code_too_deep, position.span(at), ""),
        };
        if (!wrapped_function(&tree, code.len)) {
            return file.refuse(
                .client_handler_syntax,
                position.span(code.len - handler_suffix.len),
                attribute.name,
            );
        }
        const resolve = file.resolver(null);
        const edits = try js.signal_edits(arena, &tree, tree.root, resolve);
        try file.checks(&tree, edits.references, position, .handler);
        try file.mirror_check(handler, &tree, edits.references);
        // Async only when its own code awaits: an async function's
        // `return false` and its throw reach the browser as a promise,
        // after the event is over.
        const own = js.own_of(&tree, wrapped_body(&tree));
        const awaits = own.await_first != null;
        if (awaits) {
            if (own.return_false) |found| {
                const node = tree.node(found);
                return file.refuse(
                    .client_handler_async_returns_false,
                    position.span_of(node.start, node.end),
                    "",
                );
            }
        }
        const applied = try js.edits_apply(arena, code, edits.edits);
        const body = applied[handler_prefix.len .. applied.len - handler_suffix.len];
        const compiled = try std.fmt.allocPrint(
            arena,
            "{s}function ($ks, $kf, operation, event) {{\n{s}\n}}",
            .{ if (awaits) "async " else "", body },
        );
        try file.function_check(
            literal,
            attribute.value_start,
            compiled,
            .client_handler_syntax,
            attribute.name,
        );
        const entry = try file.project.put(
            &file.project.handlers,
            &file.project.handler_next,
            decoded.text,
            compiled,
            file.file,
            span_of(literal, attribute.value_start, attribute.value_end),
            try named_of(arena, edits.references),
        );
        const marker = try std.fmt.allocPrint(arena, "data-k-h-{s}", .{attribute.name[2..]});
        const name_lines = try file.replace(
            literal,
            attribute.name_start,
            attribute.name_end,
            marker,
        );
        assert(name_lines == 0);
        const id = try std.fmt.allocPrint(arena, "{d}", .{entry.id});
        const lines = try file.replace(literal, attribute.value_start, attribute.value_end, id);
        try file.lines_keep(literal, attribute.value_end + 1, lines, .tag);
    }

    const Decoded = struct { text: []const u8, offsets: []const u32 };

    fn decode(file: *FileBuild, literal: *const Literal, a: usize, b: usize) Errors!Decoded {
        return switch (try html.decode(
            file.project.arena,
            literal.text[a..b],
            literal.offsets[a..b],
        )) {
            .text => |text| .{ .text = text.text, .offsets = text.offsets },
            .refused => |at| file.refuse(
                .client_character_reference,
                span_of(literal, a + at, a + at + 1),
                "",
            ),
        };
    }

    /// A compiled piece is one function and nothing else: a piece's
    /// text that closed the wrapper early (`})`) would leave code
    /// outside it.
    fn function_check(
        file: *FileBuild,
        literal: *const Literal,
        at: usize,
        code: []const u8,
        kind: Kind,
        name: []const u8,
    ) Errors!void {
        const arena = file.project.arena;
        const wrapped = try std.mem.concat(arena, u8, &.{ "(", code, ")" });
        const fine = switch (try js.parse(arena, wrapped)) {
            .tree => |tree| wrapped_function(&tree, wrapped.len),
            .syntax_error, .too_deep => false,
        };
        if (!fine) return file.refuse(kind, span_of(literal, at, at + 1), name);
    }

    /// A text that holds a function's handler, `this.value` or
    /// `this.checked` assigned to a signal, shows that signal in the
    /// control: the control and the signal have one owner.
    fn mirror_check(
        file: *FileBuild,
        handler: markup.Handler,
        tree: *const js.Tree,
        references: []const js.Reference,
    ) Errors!void {
        const literal = &file.literals[handler.literal];
        const tokens = file.pass.pieces.tokens[handler.literal].?;
        const attribute = tokens.attributes[handler.attribute];
        const tag = tokens.tags[attribute.tag];
        for (tree.nodes, 0..) |node, index| {
            if (node.kind != .assignment_expression) continue;
            const target = tree.field_child(@intCast(index), .left) orelse continue;
            const left = js.unparenthesized(tree, target);
            const right = tree.field_child(@intCast(index), .right) orelse continue;
            if (tree.node(left).kind != .identifier) continue;
            if (!std.mem.eql(u8, operator_of(tree, @intCast(index)), "=")) continue;
            if (tree.node(right).kind != .member_expression) continue;
            const object = tree.field_child(right, .object) orelse continue;
            const property = tree.field_child(right, .property) orelse continue;
            if (!std.mem.eql(u8, tree.text(object), "this")) continue;
            const prop = tree.text(property);
            if (!std.mem.eql(u8, prop, "value") and !std.mem.eql(u8, prop, "checked")) continue;
            const signal = for (references) |reference| {
                if (reference.node == left and
                    reference.resolution == .signal) break reference.name;
            } else continue;
            const textarea = std.mem.eql(
                u8,
                prop,
                "value",
            ) and std.mem.eql(u8, tag.name, "textarea");
            const want = try std.fmt.allocPrint(file.project.arena, "{{{{{s}}}}}", .{signal});
            const shown = if (textarea) blk: {
                const closed = tag.end != none and tag.content != null and
                    tag.content.?.end != none;
                if (!closed) {
                    return file.refuse(
                        .client_mirror_unchecked,
                        span_of(literal, tag.start, literal.text.len),
                        signal,
                    );
                }
                const content = literal.text[tag.content.?.start..tag.content.?.end];
                break :blk std.mem.eql(u8, content, want) or
                    (content.len == want.len + 1 and content[0] == '\n' and std.mem.eql(
                        u8,
                        content[1..],
                        want,
                    ));
            } else blk: {
                if (tag.end == none) {
                    return file.refuse(
                        .client_mirror_unchecked,
                        span_of(literal, tag.start, literal.text.len),
                        signal,
                    );
                }
                for (tokens.tag_attributes(&tag)) |other| {
                    if (!std.mem.eql(u8, other.name, prop) or other.value_end == none) continue;
                    break :blk std.mem.eql(
                        u8,
                        literal.text[other.value_start..other.value_end],
                        want,
                    );
                }
                break :blk false;
            };
            if (!shown) {
                return file.refuse(
                    .client_mirror_not_bound,
                    span_of(literal, attribute.name_start, attribute.value_end + 1),
                    signal,
                );
            }
        }
    }

    const Where = enum { script, handler, binding };

    /// The checks every piece's code is held to, its names resolved.
    fn checks(
        file: *FileBuild,
        tree: *const js.Tree,
        references: []const js.Reference,
        position: Position,
        where: Where,
    ) Errors!void {
        const arena = file.project.arena;
        for (references) |reference| {
            if (reference.resolution != .script_other) continue;
            const node = tree.node(reference.node);
            return file.refuse(
                .client_script_name_not_function,
                position.span_of(node.start, node.end),
                reference.name,
            );
        }
        for (references) |reference| {
            if (reference.write and reference.resolution == .signal) {
                try file.project.assigned.put(arena, reference.name, {});
            }
        }
        for (tree.nodes, 0..) |node, index| {
            const at: u32 = @intCast(index);
            for (try js.binding_identifiers(arena, tree, at)) |identifier| {
                const name = tree.text(identifier);
                if (!file.signals.contains(name)) continue;
                const id = tree.node(identifier);
                return file.refuse(
                    .client_signal_redeclared,
                    position.span_of(id.start, id.end),
                    name,
                );
            }
            switch (node.kind) {
                .with_statement => return file.refuse(
                    .client_with,
                    position.span_of(node.start, node.start + 4),
                    "",
                ),
                .subscript_expression => if (object_named(tree, at, "operation")) {
                    return file.refuse(
                        .client_operation_computed,
                        position.span_of(node.start, node.end),
                        "",
                    );
                },
                .member_expression => try file.member_check(tree, at, position),
                .call_expression => if (where == .binding) {
                    const function = tree.field_child(at, .function) orelse continue;
                    if (tree.node(function).kind == .member_expression and object_named(
                        tree,
                        function,
                        "operation",
                    )) {
                        return file.refuse(
                            .client_operation_in_binding,
                            position.span_of(node.start, node.end),
                            "",
                        );
                    }
                },
                else => {},
            }
        }
        try file.early_check(tree, position, where);
    }

    /// What a browser refuses in the client file before it runs any of
    /// it and tree-sitter reads without a word (`js.early_error`).
    fn early_check(
        file: *FileBuild,
        tree: *const js.Tree,
        position: Position,
        where: Where,
    ) Errors!void {
        // A signals script's code is the body of the table's
        // `function ($ks, $kf, operation)`; a handler's and the code of
        // `js` are parsed inside their function, and a `{{ }}` declares
        // nothing outside a function of its own.
        const parameters: []const []const u8 = switch (where) {
            .script => &.{ "$ks", "$kf", "operation" },
            .handler, .binding => &.{},
        };
        const found = try js.early_error(file.project.arena, tree, parameters) orelse return;
        const node = tree.node(found.node);
        switch (found.kind) {
            .declared_twice => return file.refuse(
                .client_declared_twice,
                position.span_of(node.start, node.end),
                tree.text(found.node),
            ),
            .await_not_async => return file.refuse(
                .client_await_not_async,
                position.span_of(node.start, node.start + "await".len),
                "",
            ),
        }
    }

    fn member_check(
        file: *FileBuild,
        tree: *const js.Tree,
        at: u32,
        position: Position,
    ) Errors!void {
        const property = tree.field_child(at, .property) orelse return;
        const name = tree.text(property);
        const node = tree.node(at);
        if (object_named(tree, at, "operation")) {
            if (!file.project.operation_known(name)) {
                const p = tree.node(property);
                return file.refuse(
                    .client_operation_unknown,
                    position.span_of(p.start, p.end),
                    name,
                );
            }
        }
        if (object_named(tree, at, "document")) {
            if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "writeln")) {
                return file.refuse(
                    .client_document_write,
                    position.span_of(node.start, node.end),
                    "",
                );
            }
            if (std.mem.eql(u8, name, "currentScript")) {
                return file.refuse(
                    .client_document_current_script,
                    position.span_of(node.start, node.end),
                    "",
                );
            }
        }
    }

    fn binding_compile(file: *FileBuild, binding: markup.Binding) Errors!u32 {
        const arena = file.project.arena;
        const literal = &file.literals[binding.literal];
        const tokens = file.pass.pieces.tokens[binding.literal].?;
        try file.backslash_check(literal, binding.start + 2, binding.end - 2);
        const decoded = try file.decode(literal, binding.start + 2, binding.end - 2);
        const code = try std.mem.concat(arena, u8, &.{ "(", decoded.text, ")" });
        const position: Position = .{
            .literal = literal,
            .base = 0,
            .offsets = decoded.offsets,
            .skip = 1,
        };
        const tree = switch (try js.parse(arena, code)) {
            .tree => |tree| tree,
            .syntax_error => |at| return file.refuse(.client_binding_syntax, position.span(at), ""),
            .too_deep => |at| return file.refuse(.client_code_too_deep, position.span(at), ""),
        };
        if (!one_expression(&tree, code.len)) {
            return file.refuse(
                .client_binding_not_one_expression,
                span_of(literal, binding.start, binding.end),
                "",
            );
        }
        if (binding.context == .attribute) {
            const attribute = tokens.attributes[binding.target];
            const property = html.boolean_attribute(attribute.name) or std.mem.eql(
                u8,
                attribute.name,
                "value",
            );
            const whole = binding.start == attribute.value_start and
                binding.end == attribute.value_end;
            if (property and !whole) {
                return file.refuse(
                    .client_binding_not_whole,
                    span_of(literal, attribute.value_start, attribute.value_end),
                    attribute.name,
                );
            }
        }
        const resolve = file.resolver(null);
        const edits = try js.signal_edits(arena, &tree, tree.root, resolve);
        try file.checks(&tree, edits.references, position, .binding);
        // A `{{ }}` that reads no signal and no function of a signals
        // script of the project: it would never be worked out again,
        // and it is more often braces meant for another program, which
        // the marker would erase.
        const reads = try js.signal_edits(arena, &tree, tree.root, ProjectResolver{
            .project = file.project,
        });
        if (reads.references.len == 0) {
            return file.refuse(
                .client_binding_reads_no_signal,
                span_of(literal, binding.start, binding.end),
                "",
            );
        }
        const applied = try js.edits_apply(arena, code, edits.edits);
        const compiled = try std.fmt.allocPrint(
            arena,
            "function ($ks, $kf) {{ return {s} }}",
            .{applied},
        );
        try file.function_check(literal, binding.start, compiled, .client_binding_syntax, "");
        const entry = try file.project.put(
            &file.project.texts,
            &file.project.text_next,
            decoded.text,
            compiled,
            file.file,
            span_of(literal, binding.start, binding.end),
            try named_of(arena, edits.references),
        );
        if (binding.context == .text) {
            const known = file.fallback(decoded.text);
            const shown = if (known) |value| value.text orelse "" else "";
            const marker = try std.fmt.allocPrint(arena, "<!--k:{d}-->{s}<!--/k-->", .{
                entry.id, try fallback_text(arena, shown),
            });
            const lines = try file.replace(literal, binding.start, binding.end, marker);
            try file.lines_keep(literal, binding.end, lines, .text);
        }
        return entry.id;
    }

    /// The first value a bare signal of this file shows without the
    /// engine, when the build knows it.
    fn fallback(file: *const FileBuild, text: []const u8) ?@FieldType(SignalValue, "value") {
        const name = std.mem.trim(u8, text, " \t\r\n\x0C");
        if (!identifier_is(name)) return null;
        const value = file.values.get(name) orelse return null;
        return switch (value) {
            .server => null,
            .value => |known| known,
        };
    }

    /// An attribute or a textarea with `{{ }}`: one table entry for the
    /// whole value (its literal parts and its texts' ids), one marker.
    fn bound_compile(file: *FileBuild, ids: []const ?u32) !void {
        const bindings = file.pass.pieces.bindings.items;
        var done = try file.project.arena.alloc(bool, bindings.len);
        @memset(done, false);
        for (bindings, 0..) |binding, index| {
            if (binding.context == .text or done[index] or ids[index] == null) continue;
            var group: std.ArrayListUnmanaged(u32) = .{};
            for (bindings[index..], index..) |other, other_index| {
                const same = other.literal == binding.literal and
                    other.context == binding.context and
                    other.target == binding.target;
                if (!same or ids[other_index] == null) continue;
                done[other_index] = true;
                try group.append(file.project.arena, @intCast(other_index));
            }
            file.bound_one(group.items, ids) catch |err| switch (err) {
                error.Refused => {},
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
    }

    fn bound_one(file: *FileBuild, group: []const u32, ids: []const ?u32) Errors!void {
        const arena = file.project.arena;
        const bindings = file.pass.pieces.bindings.items;
        const first = bindings[group[0]];
        const literal = &file.literals[first.literal];
        const tokens = file.pass.pieces.tokens[first.literal].?;
        const textarea = first.context == .textarea;
        var value_start: u32 = undefined;
        var value_end: u32 = undefined;
        var name: []const u8 = "_content";
        if (textarea) {
            const content = tokens.tags[first.target].content.?;
            value_start = content.start;
            value_end = content.end;
            // The browser drops one line break right after <textarea>.
            if (value_start < value_end and literal.text[value_start] == '\n') value_start += 1;
        } else {
            const attribute = tokens.attributes[first.target];
            value_start = attribute.value_start;
            value_end = attribute.value_end;
            name = attribute.raw_name;
        }
        var name_json: std.ArrayListUnmanaged(u8) = .{};
        try std.json.stringify(name, .{}, name_json.writer(arena));
        var json: std.ArrayListUnmanaged(u8) = .{};
        var shown: std.ArrayListUnmanaged(u8) = .{};
        var writer = json.writer(arena);
        try writer.writeAll("[");
        var at = value_start;
        var parts: u32 = 0;
        for (group) |index| {
            const binding = bindings[index];
            if (binding.start > at) {
                const decoded = try file.decode(literal, at, binding.start);
                if (parts > 0) try writer.writeAll(",");
                try std.json.stringify(decoded.text, .{}, writer);
                try shown.appendSlice(arena, decoded.text);
                parts += 1;
            }
            if (parts > 0) try writer.writeAll(",");
            try writer.print("{d}", .{ids[index].?});
            parts += 1;
            const binding_text = literal.text[binding.start + 2 .. binding.end - 2];
            if (file.fallback(binding_text)) |known| try shown.appendSlice(
                arena,
                known.text orelse "",
            );
            at = binding.end;
        }
        if (at < value_end) {
            const decoded = try file.decode(literal, at, value_end);
            if (parts > 0) try writer.writeAll(",");
            try std.json.stringify(decoded.text, .{}, writer);
            try shown.appendSlice(arena, decoded.text);
            parts += 1;
        }
        try writer.writeAll("]");
        const key = try std.mem.concat(arena, u8, &.{ name_json.items, json.items });
        const project = file.project;
        const entry = try project.attributes.getOrPut(arena, key);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{
                .id = project.attribute_next,
                .file = file.file,
                .offset = literal.offset_of(value_start),
                .name_json = name_json.items,
                .parts_json = json.items,
            };
            project.attribute_next += 1;
        }
        const marker = try std.fmt.allocPrint(arena, "data-k-a-{d}", .{entry.value_ptr.id});
        try file.bound_edits(literal, tokens, first, group, marker, shown.items);
    }

    fn bound_edits(
        file: *FileBuild,
        literal: *const Literal,
        tokens: html.Tokens,
        first: markup.Binding,
        group: []const u32,
        marker: []const u8,
        shown: []const u8,
    ) !void {
        const arena = file.project.arena;
        if (first.context == .textarea) {
            const tag = tokens.tags[first.target];
            try file.insert(
                literal,
                tag.gt,
                try std.mem.concat(arena, u8, &.{ " ", marker }),
                false,
            );
            const lines = try file.replace(
                literal,
                tag.content.?.start,
                tag.content.?.end,
                try fallback_text(arena, shown),
            );
            try file.lines_keep(literal, tag.gt, lines, .tag);
            return;
        }
        const attribute = tokens.attributes[first.target];
        // A value glued to the next attribute (title="x"onclick=...) is
        // valid HTML; the marker written after it must not glue on.
        const after = attribute.value_end + 1;
        const next = if (after < literal.text.len) literal.text[after] else ' ';
        const glued: []const u8 = if (next == '>' or next == '/' or html_space(next)) "" else " ";
        if (html.boolean_attribute(attribute.name) and group.len == 1) {
            const text = literal.text[first.start + 2 .. first.end - 2];
            const truthy = if (file.fallback(text)) |known| known.truthy else false;
            const kept = if (truthy)
                try std.mem.concat(arena, u8, &.{ marker, " ", attribute.raw_name, glued })
            else
                try std.mem.concat(arena, u8, &.{ marker, glued });
            const lines = try file.replace(literal, attribute.name_start, after, kept);
            try file.lines_keep(literal, after, lines, .tag);
            return;
        }
        const lines = try file.replace(
            literal,
            attribute.value_start,
            attribute.value_end,
            try fallback_text(arena, shown),
        );
        try file.lines_keep(literal, after, lines, .tag);
        try file.insert(
            literal,
            after,
            try std.mem.concat(arena, u8, &.{ " ", marker, glued }),
            false,
        );
    }

    // -----------------------------------------------------------------
    // js(code, values)
    // -----------------------------------------------------------------

    fn codes_read(file: *FileBuild) !void {
        for (file.calls) |call| {
            if (call.name != .js) continue;
            file.code_read(call) catch |err| switch (err) {
                error.Refused => {},
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
    }

    fn code_read(file: *FileBuild, call: literals_reader.Call) Errors!void {
        const arena = file.project.arena;
        const call_span: Span = .{ .start = call.open, .end = call.open + 1 };
        const index = call.literal orelse return file.refuse(
            .client_js_code_not_literal,
            call_span,
            "",
        );
        const literal = &file.literals[index];
        if (literal.holes.len > 0) {
            return file.refuse(.client_js_code_not_literal, hole_span(literal.holes[0]), "");
        }
        try file.backslash_check(literal, 0, literal.text.len);
        const keys = file.values_keys(literal.span.end) catch |err| switch (err) {
            error.NotObject => return file.refuse(.client_js_values_not_object, .{
                .start = literal.span.end,
                .end = literal.span.end + 1,
            }, ""),
            error.OutOfMemory => return error.OutOfMemory,
        };
        var wrapped: std.ArrayListUnmanaged(u8) = .{};
        // The function the table holds (`table_write_of`), so that what
        // the build reads declares what the browser's does.
        try wrapped.appendSlice(arena, "(function ({ ");
        for (keys, 0..) |key, key_index| {
            if (key_index > 0) try wrapped.appendSlice(arena, ", ");
            try wrapped.appendSlice(arena, key);
        }
        try wrapped.appendSlice(arena, " }) {\n");
        const skip = wrapped.items.len;
        try wrapped.appendSlice(arena, literal.text);
        try wrapped.appendSlice(arena, "\n})");
        const position: Position = .{
            .literal = literal,
            .base = 0,
            .offsets = literal.offsets,
            .skip = @intCast(skip),
        };
        const tree = switch (try js.parse(arena, wrapped.items)) {
            .tree => |tree| tree,
            .syntax_error => |at| return file.refuse(.client_js_code_syntax, position.span(at), ""),
            .too_deep => |at| return file.refuse(.client_code_too_deep, position.span(at), ""),
        };
        if (!wrapped_function(&tree, wrapped.items.len)) {
            return file.refuse(.client_js_code_syntax, span_of(literal, 0, literal.text.len), "");
        }
        try file.checks(&tree, &.{}, position, .handler);
        const entry = try file.project.codes.getOrPut(arena, literal.text);
        if (entry.found_existing) {
            const same = entry.value_ptr.keys.len == keys.len and
                for (entry.value_ptr.keys, keys) |a, b| {
                    if (!std.mem.eql(u8, a, b)) break false;
                } else true;
            if (!same) {
                return file.project.refuse(.client_js_code_two_ways, file.file, span_of(
                    literal,
                    0,
                    literal.text.len,
                ), .{
                    .related = .{ .file = entry.value_ptr.file, .span = .{
                        .start = entry.value_ptr.offset,
                        .end = entry.value_ptr.offset + 1,
                    } },
                });
            }
            return;
        }
        entry.value_ptr.* = .{
            .keys = keys,
            .file = file.file,
            .offset = span_of(literal, 0, literal.text.len).start,
        };
    }

    /// The names of `js(code, values)`'s values, from past its code: none,
    /// or an object written in place with bare names for keys.
    fn values_keys(file: *FileBuild, from: u32) ![]const []const u8 {
        const content = file.content;
        var at = sql.space_skip(content, from, content.len, "//");
        if (at < content.len and content[at] == ')') return &.{};
        if (at == content.len or content[at] != ',') return error.NotObject;
        at = sql.space_skip(content, at + 1, content.len, "//");
        if (at < content.len and content[at] == ')') return &.{};
        const keys = try object_keys(file.project.arena, content, @intCast(at));
        at = sql.space_skip(content, keys.end, content.len, "//");
        if (at < content.len and content[at] == ',') at = sql.space_skip(
            content,
            at + 1,
            content.len,
            "//",
        );
        if (at == content.len or content[at] != ')') return error.NotObject;
        const names = try file.project.arena.alloc([]const u8, keys.items.len);
        for (keys.items, names) |key, *name| {
            if (!key.bare) return error.NotObject;
            name.* = key.name;
        }
        return names;
    }

    // -----------------------------------------------------------------
    // The copy that runs
    // -----------------------------------------------------------------

    /// The file with its edits, the engine's script element written
    /// after every <head>. Every line is where it was.
    fn rewrite(file: *FileBuild, tag: []const u8) ![]const u8 {
        const arena = file.project.arena;
        const edits = file.edits.items;
        std.mem.sort(Edit, edits, {}, edit_less);
        var out: std.ArrayListUnmanaged(u8) = .{};
        var at: u32 = 0;
        for (edits) |edit| {
            assert(edit.start >= at);
            try out.appendSlice(arena, file.content[at..edit.start]);
            try out.appendSlice(arena, if (edit.head) tag else edit.text);
            at = edit.end;
        }
        try out.appendSlice(arena, file.content[at..]);
        assert(std.mem.count(u8, out.items, "\n") == std.mem.count(u8, file.content, "\n"));
        return out.items;
    }
};

fn edit_less(_: void, a: Edit, b: Edit) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.end < b.end;
}

/// Where a place in a piece's code is in the file: through the decoded
/// text's offsets when the piece was decoded (a handler, a `{{ }}`),
/// past the wrapper's first `skip` bytes; else from `base` in the
/// literal's value.
const Position = struct {
    literal: *const Literal,
    base: usize,
    offsets: ?[]const u32,
    skip: u32 = 0,

    fn span(position: Position, at: usize) Span {
        return position.span_of(at, at + 1);
    }

    fn span_of(position: Position, a: usize, b: usize) Span {
        const offsets = position.offsets orelse
            return markup.span_of(position.literal, position.base + a, position.base + b);
        if (offsets.len == 0) return markup.span_of(position.literal, 0, 1);
        const first = @min(a -| position.skip, offsets.len - 1);
        const last = @max(first, @min((b -| position.skip), offsets.len) -| 1);
        const start = offsets[first];
        return .{ .start = start, .end = @max(start + 1, offsets[last] + 1) };
    }
};

const FileResolver = struct {
    file: *const FileBuild,
    own: ?*const std.StringHashMapUnmanaged(void),

    pub fn resolve(resolver: FileResolver, name: []const u8) ?Resolution {
        const file = resolver.file;
        if (file.signals.contains(name)) return .signal;
        if (resolver.own) |own| {
            if (own.contains(name)) return null;
        }
        if (file.functions.contains(name)) return .function;
        if (file.others.contains(name)) return .script_other;
        return null;
    }
};

/// A name some signals script of the project declares, in any file.
const ProjectResolver = struct {
    project: *const Project,

    pub fn resolve(resolver: ProjectResolver, name: []const u8) ?Resolution {
        return if (resolver.project.declared.contains(name)) .signal else null;
    }
};

/// Signals only: what a `sig`'s first value may not read.
const SignalsOnly = struct {
    inner: FileResolver,

    pub fn resolve(resolver: SignalsOnly, name: []const u8) ?Resolution {
        const resolution = resolver.inner.resolve(name) orelse return null;
        return if (resolution == .signal) .signal else null;
    }
};

fn named_of(arena: std.mem.Allocator, references: []const js.Reference) ![]const Named {
    var named: std.ArrayListUnmanaged(Named) = .{};
    for (references) |reference| {
        if (resolution_of(named.items, reference.name) != null) continue;
        try named.append(arena, .{ .name = reference.name, .resolution = reference.resolution });
    }
    return named.items;
}

fn object_named(tree: *const js.Tree, index: u32, name: []const u8) bool {
    const object = tree.field_child(index, .object) orelse return false;
    return tree.node(object).kind == .identifier and std.mem.eql(u8, tree.text(object), name);
}

fn operator_of(tree: *const js.Tree, index: u32) []const u8 {
    for (tree.children_of(index)) |child| {
        if (tree.node(child).kind == .token and
            tree.node(child).field == .operator) return tree.text(child);
    }
    // tree-sitter-javascript gives `=` no field: the token between the
    // two sides.
    const left = tree.field_child(index, .left).?;
    const right = tree.field_child(index, .right).?;
    return std.mem.trim(u8, tree.source[tree.node(left).end..tree.node(right).start], " \t\r\n");
}

/// Whether the literal that begins at `at` is what a module is loaded
/// by when the file runs: after `from` (not of an `import type` or an
/// `export type`), after `import` alone, or the argument of `import(`
/// or `require(`.
fn import_specifier(content: []const u8, at: u32) bool {
    const head = std.mem.trimRight(u8, content[0..at], " \t\r\n");
    if (word_ends(head, "import")) return true;
    if (std.mem.endsWith(u8, head, "(")) {
        const callee = std.mem.trimRight(u8, head[0 .. head.len - 1], " \t\r\n");
        return word_ends(callee, "import") or word_ends(callee, "require");
    }
    if (!word_ends(head, "from")) return false;
    // The statement's `import` or `export`: the last before the `from`.
    const import_at = std.mem.lastIndexOf(u8, head, "import");
    const export_at = std.mem.lastIndexOf(u8, head, "export");
    const keyword_at = @max(import_at orelse 0, export_at orelse 0);
    if (import_at == null and export_at == null) return true;
    const after = std.mem.trimLeft(u8, head[keyword_at + "import".len ..], " \t\r\n");
    if (!std.mem.startsWith(u8, after, "type")) return true;
    if (identifier_char(after["type".len])) return true;
    // `import type from "x"` and `import type, { a } from "x"` import a
    // value of the name `type`.
    const next = std.mem.trimLeft(u8, after["type".len..], " \t\r\n");
    return std.mem.eql(u8, next, "from") or std.mem.startsWith(u8, next, ",");
}

/// `text` ends with `word`, as a word of its own.
fn word_ends(text: []const u8, word: []const u8) bool {
    if (!std.mem.endsWith(u8, text, word)) return false;
    if (text.len == word.len) return true;
    const before = text[text.len - word.len - 1];
    return !identifier_char(before) and before != '.';
}

/// The program is `(function ... { ... })` and nothing else, spanning
/// `length` bytes.
fn wrapped_function(tree: *const js.Tree, length: usize) bool {
    const statement = only_child(tree, tree.root, .expression_statement) orelse return false;
    const parenthesized = only_child(
        tree,
        statement,
        .parenthesized_expression,
    ) orelse return false;
    const function = only_child(tree, parenthesized, .function_expression) orelse return false;
    const node = tree.node(parenthesized);
    _ = function;
    return node.start == 0 and node.end == length;
}

/// The body of the function a program of `wrapped_function` is.
fn wrapped_body(tree: *const js.Tree) u32 {
    const statement = only_child(tree, tree.root, .expression_statement).?;
    const parenthesized = only_child(tree, statement, .parenthesized_expression).?;
    const function = only_child(tree, parenthesized, .function_expression).?;
    return tree.field_child(function, .body).?;
}

/// The program is one parenthesized expression spanning `length` bytes.
fn one_expression(tree: *const js.Tree, length: usize) bool {
    const statement = only_child(tree, tree.root, .expression_statement) orelse return false;
    const parenthesized = only_child(
        tree,
        statement,
        .parenthesized_expression,
    ) orelse return false;
    const node = tree.node(parenthesized);
    return node.start == 0 and node.end == length;
}

/// The one named child of `index`, when it is of `kind`.
fn only_child(tree: *const js.Tree, index: u32, kind: js.Kind) ?u32 {
    var found: ?u32 = null;
    for (tree.children_of(index)) |child| {
        const child_kind = tree.node(child).kind;
        if (child_kind == .token) continue;
        if (found != null or child_kind != kind) return null;
        found = child;
    }
    return found;
}

/// Where `sig` may begin a declaration: at the start, or after `;`,
/// `{`, `}` or a line break, before space and a name.
fn sig_candidates(arena: std.mem.Allocator, text: []const u8) ![]const u32 {
    var out: std.ArrayListUnmanaged(u32) = .{};
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, "sig")) |found| : (at = found + 3) {
        if (found > 0 and identifier_char(text[found - 1])) continue;
        var pos = found + 3;
        if (pos == text.len or !std.ascii.isWhitespace(text[pos])) continue;
        while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
        if (pos == text.len or !identifier_start(text[pos])) continue;
        var before = found;
        var line_break = false;
        while (before > 0 and std.ascii.isWhitespace(text[before - 1])) {
            if (text[before - 1] == '\n') line_break = true;
            before -= 1;
        }
        const statement_start = before == 0 or line_break or switch (text[before - 1]) {
            ';', '{', '}' => true,
            else => false,
        };
        if (statement_start) try out.append(arena, @intCast(found));
    }
    return out.items;
}

fn declaration_at(tree: *const js.Tree, at: u32) bool {
    for (tree.nodes) |node| {
        if (node.kind == .lexical_declaration and node.start == at) return true;
    }
    return false;
}

fn sig_statement_start(tree: *const js.Tree, sig: Sig) u32 {
    // The declaration holds the name: the last `lexical_declaration`
    // that begins before it.
    var start: u32 = 0;
    const name = tree.node(sig.name_node).start;
    for (tree.nodes) |node| {
        if (node.kind == .lexical_declaration and node.start < name and
            node.end > name) start = node.start;
    }
    return start;
}

fn identifier_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '$' or char >= 0x80;
}

fn identifier_start(char: u8) bool {
    return std.ascii.isAlphabetic(char) or char == '_' or char == '$';
}

fn identifier_is(text: []const u8) bool {
    if (text.len == 0 or !identifier_start(text[0])) return false;
    for (text) |char| if (!identifier_char(char) or char >= 0x80) return false;
    return true;
}

fn html_space(char: u8) bool {
    return char == ' ' or char == '\n' or char == '\t' or char == '\r' or char == 0x0C;
}

/// `value(<one argument>)`: the encoder for a script, in a `sig`'s hole.
fn encoder_call(content: []const u8, expression: Span) bool {
    const text = std.mem.trim(u8, expression.text(content), " \t\r\n");
    if (!std.mem.startsWith(u8, text, "value")) return false;
    var at: usize = "value".len;
    while (at < text.len and std.ascii.isWhitespace(text[at])) at += 1;
    if (at == text.len or text[at] != '(') return false;
    const open = at;
    var depth: u32 = 0;
    var arguments: u32 = 0;
    while (at < text.len) {
        const char = text[at];
        switch (char) {
            '"', '\'', '`' => {
                at = body_checks.skip_string_literal(text, at);
                arguments = @max(arguments, 1);
                continue;
            },
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                depth -= 1;
                if (depth == 0) return at == text.len - 1 and arguments == 1;
            },
            ',' => if (depth == 1) return false,
            else => if (depth == 1 and !std.ascii.isWhitespace(char)) {
                if (at > open and std.mem.startsWith(u8, text[at..], "...")) return false;
                arguments = 1;
            },
        }
        at += 1;
    }
    return false;
}

/// A `sig`'s first value as JSON: its text, as the engine's
/// `JSON.parse` reads it, and what it shows without the engine. Null:
/// not JSON.
fn json_value(arena: std.mem.Allocator, text: []const u8) !?SignalValue {
    if (std.mem.eql(u8, text, "true")) return .{ .value = .{ .text = "true", .truthy = true } };
    if (std.mem.eql(u8, text, "false")) return .{ .value = .{ .text = "false", .truthy = false } };
    if (text.len > 0 and text[0] == '"') {
        const value = std.json.parseFromSliceLeaky([]const u8, arena, text, .{}) catch return null;
        return .{ .value = .{ .text = value, .truthy = value.len > 0 } };
    }
    if (!json_number(text)) return null;
    const number = std.fmt.parseFloat(f64, text) catch unreachable;
    // Shown only when the text is how the browser writes the number:
    // an integer without leading zeros that a double holds exactly.
    const integer = std.mem.trimLeft(u8, text, "-");
    const canonical = std.mem.indexOfAny(u8, text, ".eE") == null and integer.len <= 15 and
        !(std.mem.eql(u8, text, "-0"));
    return .{ .value = .{ .text = if (canonical) text else null, .truthy = number != 0 } };
}

/// JSON's number: `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`.
fn json_number(text: []const u8) bool {
    var at: usize = 0;
    if (at < text.len and text[at] == '-') at += 1;
    if (at == text.len) return false;
    if (text[at] == '0') {
        at += 1;
    } else if (text[at] >= '1' and text[at] <= '9') {
        while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
    } else return false;
    if (at < text.len and text[at] == '.') {
        at += 1;
        const digits = at;
        while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
        if (at == digits) return false;
    }
    if (at < text.len and (text[at] == 'e' or text[at] == 'E')) {
        at += 1;
        if (at < text.len and (text[at] == '+' or text[at] == '-')) at += 1;
        const digits = at;
        while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
        if (at == digits) return false;
    }
    return at == text.len;
}

/// The engine's reader of a signals script (`packages/client/src/
/// signals_script.js`), written again: `sig name = <JSON>;` repeated,
/// then the code. The build runs it on every script and refuses one it
/// reads otherwise than the build did. Holes are the encoder's JSON,
/// read here as a string.
fn engine_signals_read(
    arena: std.mem.Allocator,
    content: []const u8,
    holes: []const literals_reader.Hole,
) !struct { names: []const []const u8, code: []const u8 } {
    var sample: std.ArrayListUnmanaged(u8) = .{};
    var code_map: std.ArrayListUnmanaged(u32) = .{};
    var at: usize = 0;
    // The content's placeholders as `"x"`, and where each sample byte
    // came from, so the code is the content's own.
    while (at < content.len) {
        const hole = for (holes) |hole| {
            if (hole.name.len > 0 and std.mem.startsWith(u8, content[at..], hole.name)) break hole;
        } else null;
        if (hole) |found| {
            try sample.appendSlice(arena, "\"x\"");
            try code_map.appendNTimes(arena, @intCast(at), 3);
            at += found.name.len;
            continue;
        }
        try sample.append(arena, content[at]);
        try code_map.append(arena, @intCast(at));
        at += 1;
    }
    var names: std.ArrayListUnmanaged([]const u8) = .{};
    var rest: usize = 0;
    const text = sample.items;
    while (true) {
        var pos = rest;
        while (pos < text.len and js_space(text[pos])) pos += 1;
        if (!std.mem.startsWith(u8, text[pos..], "sig")) break;
        pos += 3;
        const spaces = pos;
        while (pos < text.len and js_space(text[pos])) pos += 1;
        if (pos == spaces or pos == text.len or !identifier_start(text[pos])) break;
        const name_start = pos;
        while (pos < text.len and
            (std.ascii.isAlphanumeric(text[pos]) or text[pos] == '_' or text[pos] == '$')) pos += 1;
        const name = text[name_start..pos];
        while (pos < text.len and js_space(text[pos])) pos += 1;
        if (pos == text.len or text[pos] != '=') break;
        pos += 1;
        while (pos < text.len and js_space(text[pos])) pos += 1;
        if (pos < text.len and text[pos] == '"') {
            pos += 1;
            while (pos < text.len and text[pos] != '"' and text[pos] != '\n') {
                if (text[pos] == '\\') {
                    if (pos + 1 == text.len or text[pos + 1] == '\n') break;
                    pos += 1;
                }
                pos += 1;
            }
            if (pos == text.len or text[pos] != '"') break;
            pos += 1;
        } else {
            while (pos < text.len and text[pos] != ';' and text[pos] != '"' and
                text[pos] != '\n') pos += 1;
        }
        if (pos == text.len or text[pos] != ';') break;
        try names.append(arena, name);
        rest = pos + 1;
    }
    const code_start = if (rest < code_map.items.len) code_map.items[rest] else content.len;
    return .{ .names = names.items, .code = content[code_start..] };
}

/// JavaScript's `\s` as far as markup gives it: the ASCII spaces.
fn js_space(char: u8) bool {
    return char == ' ' or char == '\t' or char == '\n' or char == '\r' or
        char == 0x0B or char == 0x0C;
}

/// A first value as text any literal of any language holds unescaped,
/// the rest as numeric character references.
fn fallback_text(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .{};
    var view = std.unicode.Utf8View.initUnchecked(text);
    var points = view.iterator();
    while (points.nextCodepoint()) |point| {
        const plain = point < 0x80 and (std.ascii.isAlphanumeric(@intCast(point)) or
            std.mem.indexOfScalar(u8, " .,:;!?()_*@%+-/", @intCast(point)) != null);
        if (plain) {
            try out.append(arena, @intCast(point));
        } else {
            try out.writer(arena).print("&#{d};", .{point});
        }
    }
    return out.items;
}

/// What a rewrite writes into a literal: characters that mean the same
/// in every quoting of every language we know (the padding aside).
fn rewrite_safe(text: []const u8) bool {
    for (text) |char| {
        const plain = std.ascii.isAlphanumeric(char) or
            std.mem.indexOfScalar(u8, " .,:;!?()_*@%+-/<>=&#", char) != null;
        if (!plain) return false;
    }
    return true;
}

// =====================================================================
// An object written in place: its keys
// =====================================================================

const Key = struct { name: []const u8, span: Span, bare: bool };
const Keys = struct { items: []const Key, end: u32 };

/// The keys of the object literal that begins at `from` (past space):
/// a name or a string, each `name`, `name: value` or a shorthand; a
/// spread, a computed key or a method is no object the build reads.
fn object_keys(
    arena: std.mem.Allocator,
    content: []const u8,
    from: u32,
) error{ NotObject, OutOfMemory }!Keys {
    var at = sql.space_skip(content, from, content.len, "//");
    if (at == content.len or content[at] != '{') return error.NotObject;
    at += 1;
    var keys: std.ArrayListUnmanaged(Key) = .{};
    while (true) {
        at = sql.space_skip(content, at, content.len, "//");
        if (at == content.len) return error.NotObject;
        if (content[at] == '}') return .{ .items = keys.items, .end = @intCast(at + 1) };
        var key: Key = undefined;
        if (identifier_start(content[at])) {
            const start = at;
            while (at < content.len and identifier_char(content[at])) at += 1;
            key = .{
                .name = content[start..at],
                .span = .{ .start = @intCast(start), .end = @intCast(at) },
                .bare = true,
            };
        } else if (content[at] == '"' or content[at] == '\'') {
            var buffer: [sql.text_max]u8 = undefined;
            const read = sql.literal_read(
                content,
                at,
                content.len,
                &buffer,
            ) catch return error.NotObject;
            key = .{ .name = try arena.dupe(u8, read.text), .span = read.span, .bare = false };
            at = read.span.end;
        } else return error.NotObject;
        try keys.append(arena, key);
        at = sql.space_skip(content, at, content.len, "//");
        if (at == content.len) return error.NotObject;
        switch (content[at]) {
            ',' => at += 1,
            '}' => {},
            ':' => at = try value_skip(content, at + 1),
            else => return error.NotObject,
        }
    }
}

/// Past a property's value: to its `,` (past it) or the object's `}`.
fn value_skip(content: []const u8, from: usize) error{NotObject}!usize {
    var at = from;
    var depth: u32 = 0;
    while (at < content.len) {
        switch (content[at]) {
            '"', '\'', '`' => {
                at = body_checks.skip_string_literal(content, at);
                continue;
            },
            '/' => if (at + 1 < content.len and
                (content[at + 1] == '/' or content[at + 1] == '*'))
            {
                at = sql.space_skip(content, at, content.len, "//");
                continue;
            },
            '(', '[', '{' => depth += 1,
            ')', ']' => {
                if (depth == 0) return error.NotObject;
                depth -= 1;
            },
            '}' => {
                if (depth == 0) return at;
                depth -= 1;
            },
            ',' => if (depth == 0) return at + 1,
            else => {},
        }
        at += 1;
    }
    return error.NotObject;
}

// =====================================================================
// The client file
// =====================================================================

/// The client file, `project.generated.js`: the routes and every
/// compiled piece, by id, as `packages/client/src/engine.js` imports
/// them (`development`, `routes`, `codes`, `handlers`, `texts`,
/// `attrs`, `scripts`). Each entry is preceded by where its text is.
fn table_write_of(project: *Project) ![]const u8 {
    const arena = project.arena;
    var out: std.ArrayListUnmanaged(u8) = .{};
    const writer = out.writer(arena);
    try writer.writeAll(table_header);
    try writer.print("export const development = {}\n", .{project.input.development});
    try writer.writeAll("export const routes = {\n");
    for (project.input.operations) |operation| {
        try writer.print("  {s}: {{\"method\":", .{operation.name});
        try std.json.stringify(operation.method, .{}, writer);
        try writer.writeAll(",\"path\":");
        try std.json.stringify(operation.path, .{}, writer);
        try writer.writeAll(",\"params\":");
        try std.json.stringify(operation.params, .{}, writer);
        try writer.print(",\"live\":{},\"read\":{}}},\n", .{ operation.live, operation.read });
    }
    try writer.writeAll("}\nexport const codes = {\n");
    for (project.codes.keys(), project.codes.values()) |code, entry| {
        const piece_start: u32 = @intCast(out.items.len);
        try place_write(project, writer, entry.file, entry.offset);
        try writer.writeAll("  ");
        try std.json.stringify(code, .{}, writer);
        try writer.writeAll(": function ({ ");
        for (entry.keys, 0..) |key, index| {
            if (index > 0) try writer.writeAll(", ");
            try writer.writeAll(key);
        }
        try writer.print(" }}) {{\n{s}\n}},\n", .{code});
        try project.pieces.append(arena, .{
            .start = piece_start,
            .end = @intCast(out.items.len),
            .file = entry.file,
            .offset = entry.offset,
        });
    }
    try writer.writeAll("}\nexport const handlers = {\n");
    try entries_write(project, &out, &project.handlers, false);
    try writer.writeAll("}\nexport const texts = {\n");
    try entries_write(project, &out, &project.texts, false);
    try writer.writeAll("}\nexport const attrs = {\n");
    for (project.attributes.values()) |entry| {
        try place_write(project, writer, entry.file, entry.offset);
        try writer.print(
            "  {d}: {{\"n\":{s},\"p\":{s}}},\n",
            .{ entry.id, entry.name_json, entry.parts_json },
        );
    }
    try writer.writeAll("}\nexport const scripts = {\n");
    try entries_write(project, &out, &project.scripts, true);
    try writer.writeAll("}\n");
    return out.items;
}

fn entries_write(
    project: *Project,
    out: *std.ArrayListUnmanaged(u8),
    map: *const Map,
    keyed: bool,
) !void {
    const writer = out.writer(project.arena);
    for (map.keys(), map.values()) |key, entry| {
        const start: u32 = @intCast(out.items.len);
        try place_write(project, writer, entry.file, entry.offset);
        if (keyed) {
            try writer.writeAll("  ");
            try std.json.stringify(key, .{}, writer);
            try writer.print(": {s},\n", .{entry.code});
        } else {
            try writer.print("  {d}: {s},\n", .{ entry.id, entry.code });
        }
        try project.pieces.append(project.arena, .{
            .start = start,
            .end = @intCast(out.items.len),
            .file = entry.file,
            .offset = entry.offset,
        });
    }
}

/// `  // path:line:column`, where a piece's text is in its file.
fn place_write(project: *Project, writer: anytype, file: u16, offset: u32) !void {
    const source = project.input.files[file];
    const at = diagnostic.location(source.content, offset);
    try writer.print("  // {s}:{d}:{d}\n", .{ source.path, at.line, at.column });
}

const table_header =
    \\// Generated by `tiger-web build` from the project's handlers: each client
    \\// piece's id and its compiled function (docs/plans/client-travel.md).
    \\
;

// =====================================================================
// The client file, parsed as a browser parses it
// =====================================================================

pub const ModuleCheckError = error{ ClientFileNotChecked, OutOfMemory };

/// The client file given to a JavaScript parser that is a browser's:
/// node's, in module mode (`node --input-type=module --check`, the file
/// on its input). The build reads client code with tree-sitter, which
/// reads without a word much that a browser refuses before it runs
/// anything (`a ?? b || c`, `delete x`, a reserved word as a name, a
/// regular expression that does not compile, `break` outside a loop...),
/// and one such error in the one module stops every page. So every
/// build of a project that writes the client's syntax parses the whole
/// file, and what the parser refuses is refused at the piece it is in,
/// in the parser's own words. A project in TypeScript has node: the
/// build's own codegen runs on it.
///
/// Never skipped: when node cannot be run, or says something this does
/// not read, the build stops (`error.ClientFileNotChecked`, said on
/// `stderr`).
pub fn module_check(
    arena: std.mem.Allocator,
    list: *diagnostic.List,
    output: *const Output,
    stderr: anytype,
) !void {
    assert(output.active);
    assert(output.table.len > 0);
    const said = node_check(arena, output.table) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try stderr.print("error: the client file could not be checked: `node` could " ++
                "not be run ({s}). The build gives the page's compiled code to node's " ++
                "parser before a browser gets it; install node, or put it on the PATH.\n", .{
                @errorName(err),
            });
            return error.ClientFileNotChecked;
        },
    };
    const refused = switch (said) {
        .parsed => return,
        .refused => |refused| refused,
        .unread => |text| {
            try stderr.print("error: the client file could not be checked: node said " ++
                "something the build does not read:\n{s}\n", .{text});
            return error.ClientFileNotChecked;
        },
    };
    const at = table_offset(output.table, refused.line, refused.column);
    const piece = for (output.pieces) |piece| {
        if (at >= piece.start and at < piece.end) break piece;
    } else {
        // Outside every piece: the build's own lines of the file.
        try stderr.print("error: the client file the build wrote does not parse, at " ++
            "line {d}, outside any piece of the project: {s}\n", .{
            refused.line, refused.message,
        });
        return error.ClientFileNotChecked;
    };
    list.add(diagnostic.make(
        .client_code_refused_by_browser,
        piece.file,
        .{ .start = piece.offset, .end = piece.offset + 1 },
        .{ .annotation = null, .name = refused.message, .related = null },
    ));
}

const NodeSaid = union(enum) {
    parsed,
    refused: struct { line: u32, column: u32, message: []const u8 },
    unread: []const u8,
};

/// The most node writes of a syntax error that is read: the line it is
/// in is written whole, and a table's line is a piece's code.
const node_output_max = 4 * 1024 * 1024;

fn node_check(arena: std.mem.Allocator, table: []const u8) !NodeSaid {
    var child = std.process.Child.init(
        &.{ "node", "--input-type=module", "--check" },
        arena,
    );
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Pipe;
    try child.spawn();
    // Node reads its whole input before it says anything.
    child.stdin.?.writeAll(table) catch |err| switch (err) {
        error.BrokenPipe => {},
        else => {
            _ = child.kill() catch {};
            return err;
        },
    };
    child.stdin.?.close();
    child.stdin = null;
    const said = child.stderr.?.readToEndAlloc(arena, node_output_max) catch |err| {
        _ = child.kill() catch {};
        return err;
    };
    const term = try child.wait();
    const code = switch (term) {
        .Exited => |code| code,
        else => return .{ .unread = said },
    };
    if (code == 0) return .parsed;
    return node_said_read(said) orelse .{ .unread = said };
}

/// Node's report of a syntax error in its input:
///
///     [stdin]:3
///       let package = 1
///       ^^^
///
///     SyntaxError: Unexpected strict mode reserved word
///
/// The line, the column of the first caret (the line is written as it
/// is), and the message.
fn node_said_read(said: []const u8) ?NodeSaid {
    const prefix = "[stdin]:";
    if (!std.mem.startsWith(u8, said, prefix)) return null;
    var lines = std.mem.splitScalar(u8, said, '\n');
    const first = lines.next().?;
    const line = std.fmt.parseInt(u32, first[prefix.len..], 10) catch return null;
    if (line == 0) return null;
    var column: u32 = 0;
    var message: ?[]const u8 = null;
    while (lines.next()) |text| {
        const error_prefix = "SyntaxError: ";
        if (std.mem.startsWith(u8, text, error_prefix)) {
            message = text[error_prefix.len..];
            break;
        }
        const carets = std.mem.trimLeft(u8, text, " ");
        if (carets.len > 0 and std.mem.trim(u8, carets, "^").len == 0) {
            column = @intCast(text.len - carets.len);
        }
    }
    const reason = message orelse return null;
    return .{ .refused = .{ .line = line, .column = column, .message = reason } };
}

/// The offset in `table` of `column` in its line `line` (from 1), or of
/// the line's end when the line is shorter.
fn table_offset(table: []const u8, line: u32, column: u32) u32 {
    assert(line > 0);
    var start: usize = 0;
    for (1..line) |_| {
        const line_end = std.mem.indexOfScalarPos(u8, table, start, '\n') orelse {
            return @intCast(table.len);
        };
        start = line_end + 1;
    }
    const end = std.mem.indexOfScalarPos(u8, table, start, '\n') orelse table.len;
    return @intCast(@min(start + column, end));
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

pub const TestBuild = struct {
    arena: std.heap.ArenaAllocator,
    list: diagnostic.List,
    files: []const File,
    output: Output,

    pub fn deinit(result: *TestBuild) void {
        result.arena.deinit();
    }
};

/// The build of `files` (all of them sources), with `operations` routed.
pub fn test_build(files: []const File, operations: []const Operation) !*TestBuild {
    const result = try testing.allocator.create(TestBuild);
    result.* = .{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .list = .{},
        .files = files,
        .output = undefined,
    };
    const arena = result.arena.allocator();
    const sources = try arena.alloc(u16, files.len);
    for (sources, 0..) |*source, index| source.* = @intCast(index);
    result.output = try build(arena, &result.list, .{
        .files = files,
        .sources = sources,
        .operations = operations,
        .renders = &.{},
        .development = true,
    });
    // Every table a test builds is parsed as the build parses it,
    // whether or not the build refused some piece.
    if (result.output.active) {
        try module_check(arena, &result.list, &result.output, std.io.getStdErr().writer());
    }
    return result;
}

test "client_build: a page's pieces compiled and its literal rewritten on its lines" {
    const source =
        \\export function render() {
        \\  return `<html><head></head><body>
        \\<script type="kissly">sig n = 1;
        \\function add() { n++; }</script>
        \\<button onclick="add()">{{n}}</button>
        \\<input value="{{n}}" oninput="n = this.value">
        \\</body></html>`;
        \\}
    ;
    const result = try test_build(&.{.{ .path = "handlers/page.ts", .content = source }}, &.{});
    defer {
        result.deinit();
        testing.allocator.destroy(result);
    }

    try testing.expectEqual(@as(u32, 0), result.list.errors_total);
    try testing.expect(result.output.active);
    const copy = result.output.copies[0];
    try testing.expectEqual(std.mem.count(u8, source, "\n"), std.mem.count(u8, copy, "\n"));
    try testing.expect(std.mem.indexOf(u8, copy, "data-k-h-click=\"0\"") != null);
    try testing.expect(std.mem.indexOf(u8, copy, "<!--k:0-->1<!--/k-->") != null);
    try testing.expect(std.mem.indexOf(u8, copy, "value=\"1\" data-k-a-0") != null);
    try testing.expect(std.mem.indexOf(u8, copy, "<head><script src=/kissly-") != null);
    const table = result.output.table;
    try testing.expect(std.mem.indexOf(u8, table, "$kf.add()") != null);
    try testing.expect(std.mem.indexOf(u8, table, "$ks.n = this.value") != null);
    try testing.expect(std.mem.indexOf(u8, table, "function add() { $ks.n++; }") != null);
}

test "client_build: a project without the client's syntax is left as it is" {
    const source = "export const page = `<div><script>go()</script></div>`;";
    const result = try test_build(&.{.{ .path = "handlers/page.ts", .content = source }}, &.{});
    defer {
        result.deinit();
        testing.allocator.destroy(result);
    }

    try testing.expect(!result.output.active);
    try testing.expectEqual(@as(u32, 0), result.list.errors_total);
    try testing.expectEqualStrings(source, result.output.copies[0]);
}

test "client_build: a handler awaits an operation; a signal in parentheses is written" {
    const source =
        \\export function render() {
        \\  return `<html><head></head><body>
        \\<script type="kissly">sig n = 1;
        \\async function save() { await operation.save_note(null, {}); }</script>
        \\<button onclick="await operation.save_note(null, {}); (n)++; (n) = 2; (n) += 1">x</button>
        \\<p>{{n}}</p>
        \\</body></html>`;
        \\}
    ;
    const operations = [_]Operation{.{
        .name = "save_note",
        .method = "POST",
        .path = "/notes",
        .params = &.{},
        .live = false,
        .read = false,
    }};
    const result = try test_build(
        &.{.{ .path = "handlers/page.ts", .content = source }},
        &operations,
    );
    defer {
        result.deinit();
        testing.allocator.destroy(result);
    }

    try testing.expectEqual(@as(u32, 0), result.list.errors_total);
    const table = result.output.table;
    const handler = "async function ($ks, $kf, operation, event) {\n" ++
        "await operation.save_note(null, {}); ($ks.n)++; ($ks.n) = 2; ($ks.n) += 1\n}";
    try testing.expect(std.mem.indexOf(u8, table, handler) != null);
    try testing.expect(std.mem.indexOf(u8, table, "async function save()") != null);
}

test "client_build: what a module refuses before it runs, refused at its place" {
    const Case = struct { source: []const u8, kind: Kind, at: []const u8, name: []const u8 };
    const cases = [_]Case{
        .{
            .source = "const a = `<script type=\"kissly\">sig n = 1;\nawait go();</script>`;",
            .kind = .client_await_not_async,
            .at = "await go",
            .name = "",
        },
        .{
            .source = "const a = `<p></p><button onclick=\"xs.forEach(function (x) " ++
                "{ await go(x); })\">x</button>`;",
            .kind = .client_await_not_async,
            .at = "await go",
            .name = "",
        },
        .{
            .source = "const a = `<p></p><button onclick=\"let operation = 1\">x</button>`;",
            .kind = .client_declared_twice,
            .at = "operation = 1",
            .name = "operation",
        },
        .{
            .source = "const a = `<script type=\"kissly\">sig n = 1;\n" ++
                "const $kf = 1;</script>`;",
            .kind = .client_declared_twice,
            .at = "$kf = 1",
            .name = "$kf",
        },
        .{
            .source = "export const go = js(\"var url = 1; let url = 2;\", { url });\n",
            .kind = .client_declared_twice,
            .at = "url = 2",
            .name = "url",
        },
        .{
            .source = "export const go = js(\"let url = 2;\", { url });\n",
            .kind = .client_declared_twice,
            .at = "url = 2",
            .name = "url",
        },
        .{
            .source = "export const go = js(\"await go(url)\", { url });\n",
            .kind = .client_await_not_async,
            .at = "await",
            .name = "",
        },
    };
    for (cases) |case| {
        const file: File = .{ .path = "handlers/page.ts", .content = case.source };
        const result = try test_build(&.{file}, &.{});
        defer {
            result.deinit();
            testing.allocator.destroy(result);
        }

        const at: u32 = @intCast(std.mem.indexOf(u8, case.source, case.at).?);
        const found = for (result.list.errors_slice()) |found| {
            if (found.kind == case.kind and found.span.start == at) break found;
        } else {
            std.debug.print("not refused as {s} at {d}: {s}\n", .{
                @tagName(case.kind),
                at,
                case.source,
            });
            return error.TestNotRefused;
        };
        try testing.expectEqualStrings(case.name, found.name.slice());
    }
}
