//! Project tests: the mistakes of `build_diagnostic_mistakes.zig`, each
//! made in the project `kissly new` writes and given to the real
//! build. Each is one error, of its kind, at its place, and nothing that
//! follows from it: a second error sends a developer to a line with
//! nothing wrong. Then what is no mistake, in one build: ordinary words
//! that are also the SDK's, SQL's or Zig's.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const diagnostic = @import("build_diagnostic.zig");
const Shell = @import("shell.zig");

const cli_exe = project_tests.cli_exe;
const zig_exe = project_tests.zig_exe;

const create = "src/create_item.ts";
const list = "src/list_items.ts";
pub const note = "src/note.ts";

/// A file's text changed at one place (`from` empty: the file is new, and
/// `to` is all of it), and the one error: at the first `at` in the file
/// from where the change begins.
pub const Mistake = struct {
    kind: diagnostic.Kind,
    path: []const u8,
    from: []const u8,
    to: []const u8,
    at: []const u8,
};

pub const worker_file =
    \\import { action, WorkerContext, ReadDb } from "kissly";
    \\
    \\// [worker] .send_note
    \\// timeout 30s
    \\// failed .note_ended
    \\
++ "export async function send_note(ctx: WorkerContext, db: ReadDb): Promise<void> {\n" ++
    \\  const item = await db.query("SELECT name FROM items WHERE id = ?1", [ctx.id]);
    \\  if (!item) throw new Error("no such item");
    \\  action.note_sent(ctx.id, {});
    \\}
    \\
    \\// [prefetch] .note_ended
    \\export function prefetch_ended() { return {}; }
    \\// [handle] .note_ended
    \\export function handle_ended(): string { return "ok"; }
    \\
    \\// [prefetch] .note_sent
    \\export function prefetch_sent() { return {}; }
    \\// [handle] .note_sent
    \\export function handle_sent(): string { return "ok"; }
    \\
;

const mistakes_annotation = [_]Mistake{
    .{
        .kind = .annotation_not_read,
        .path = create,
        .from = "// [prefetch] .create_item",
        .to = "// [prefecth] .create_item",
        .at = "// [prefecth]",
    },
    .{
        .kind = .annotation_not_read,
        .path = create,
        .from = "// [handle] .create_item",
        .to = "/* [Handle] create_item */",
        .at = "/* [Handle]",
    },
    .{
        .kind = .action_name_spelling,
        .path = create,
        .from = "// [handle] .create_item",
        .to = "// [handle] .create_item-now",
        .at = "-now",
    },
    .{
        .kind = .action_name_near,
        .path = create,
        .from = "// [handle] .create_item",
        .to = "// [handle] .create_itme",
        .at = "[handle]",
    },
    .{
        .kind = .action_without_route,
        .path = note,
        .from = "",
        .to = "// [prefetch] .note_sent\nexport function prefetch() { return {}; }\n" ++
            "// [handle] .note_sent\nexport function handle(): string { return \"ok\"; }\n",
        .at = "[prefetch]",
    },
    .{
        .kind = .action_in_two_files,
        .path = note,
        .from = "",
        .to = "// [route] .list_items\n// match GET /\n" ++
            "export function route() { return {}; }\n" ++
            "// [prefetch] .list_items\nexport function prefetch() { return {}; }\n" ++
            "// [handle] .list_items\nexport function handle(): string { return \"ok\"; }\n" ++
            "// [render] .list_items\n" ++
            "export function render(_ctx: any, page: any): void { page.html(\"\", {}); }\n",
        .at = "[route]",
    },
    .{
        .kind = .code_under_annotation,
        .path = create,
        .from = "// [handle] .create_item\n",
        .to = "// [handle] .create_item\nconst LIMIT = 100;\n",
        .at = "LIMIT",
    },
    .{
        .kind = .function_default_export,
        .path = create,
        .from = "export function handle",
        .to = "export default function handle",
        .at = "default",
    },
    .{
        .kind = .function_name_repeated,
        .path = create,
        .from = "export function handle",
        .to = "export function prefetch",
        .at = "export function prefetch",
    },
};

const mistakes_route = [_]Mistake{
    .{
        .kind = .route_without_match,
        .path = create,
        .from = "// match POST /items/:id\n",
        .to = "",
        .at = "",
    },
    .{
        .kind = .route_method_unknown,
        .path = create,
        .from = "POST",
        .to = "PATCH",
        .at = "PATCH",
    },
    .{
        .kind = .match_malformed,
        .path = create,
        .from = "// match POST /items/:id",
        .to = "// match /items/:id",
        .at = "// match /items/:id",
    },
    .{
        .kind = .query_malformed,
        .path = list,
        .from = "// match GET /\n",
        .to = "// match GET /\n// query q, sort\n",
        .at = "// query q, sort",
    },
    .{
        .kind = .match_words_after,
        .path = create,
        .from = "/items/:id\n",
        .to = "/items/:id adds one\n",
        .at = "adds one",
    },
    .{
        .kind = .route_path_character,
        .path = create,
        .from = "/items/:id\n",
        .to = "/items/{id}\n",
        .at = "{id}",
    },
    .{
        .kind = .route_pattern_too_long,
        .path = create,
        .from = "/items/:id\n",
        .to = "/items" ** 90 ++ "/:id\n",
        .at = "/items",
    },
    .{
        .kind = .query_too_many,
        .path = create,
        .from = "/items/:id\n",
        .to = "/a/:b/c/:d/items/:id\n// query e\n// query f\n",
        .at = "// query f",
    },
    .{
        .kind = .route_return_key_unknown,
        .path = create,
        .from = "data: { name: text }",
        .to = "name: \"x\"",
        .at = "name",
    },
};

const mistakes_sdk = [_]Mistake{
    .{
        .kind = .worker_not_declared,
        .path = note,
        .from = "",
        .to = "import { worker, HandleContext, Page } from \"kissly\";\n" ++
            "// [route] .ask_note\n// match POST /notes/:id\n" ++
            "export function route(req: any) { return { id: req.params.id }; }\n" ++
            "// [prefetch] .ask_note\nexport function prefetch() { return {}; }\n" ++
            "// [handle] .ask_note\nexport function handle(ctx: HandleContext): string {\n" ++
            "  worker.send_mail(ctx.id, {});\n  return \"ok\";\n}\n" ++
            "// [render] .ask_note\n" ++
            "export function render(_ctx: any, page: Page): void { page.html(\"\", {}); }\n",
        .at = "send_mail",
    },
    .{
        .kind = .sdk_name_not_imported,
        .path = note,
        .from = "import { action, WorkerContext",
        .to = "import { WorkerContext",
        .at = "action",
    },
    .{
        .kind = .db_method_unknown,
        .path = list,
        .from = "db.queryAll(",
        .to = "db.all(",
        .at = "all",
    },
    // A prefetch all of whose queries are elsewhere: one error, and not
    // also that it returns no query.
    .{
        .kind = .db_not_called,
        .path = list,
        .from = "    items: db.queryAll(\"SELECT id, name FROM items ORDER BY created_at " ++
            "DESC, id LIMIT 50\", []),",
        .to = "    items: load(db),",
        .at = "db)",
    },
    .{
        .kind = .db_not_called,
        .path = list,
        .from = "return {\n    items: db.queryAll(\"SELECT id, name FROM items ORDER BY " ++
            "created_at DESC, id LIMIT 50\", []),\n  };",
        .to = "return load(ctx, db);",
        .at = "db)",
    },
    // The handle of a GET: not also that it writes.
    .{
        .kind = .db_not_called,
        .path = list,
        .from = "_ctx: HandleContext): string {",
        .to = "_ctx: HandleContext, db: any): string {\n  save({ db });",
        .at = "db }",
    },
    .{
        .kind = .db_not_named,
        .path = list,
        .from = "_ctx: HandleContext): string {",
        .to = "_ctx: HandleContext, store: any): string {\n  store.execute(\"DELETE\");",
        .at = "store: ",
    },
    .{
        .kind = .db_call_not_read,
        .path = create,
        .from = "  db.execute(",
        .to = "  db?.execute(",
        .at = "db?.",
    },
    .{
        .kind = .render_reads_database,
        .path = list,
        .from = "  page.html(`<!DOCTYPE",
        .to = "  const more = db.query(\"SELECT 1\", []);\n  page.html(`<!DOCTYPE",
        .at = "db",
    },
    .{
        .kind = .await_not_needed,
        .path = create,
        .from = "  db.execute(",
        .to = "  await db.execute(",
        .at = "await",
    },
    .{
        .kind = .request_body_is_text,
        .path = create,
        .from = "JSON.parse(req.body)",
        .to = "await req.json()",
        .at = "await",
    },
    .{
        .kind = .worker_not_async,
        .path = note,
        .from = "export async function",
        .to = "export function",
        .at = "send_note",
    },
    .{
        .kind = .worker_read_not_awaited,
        .path = note,
        .from = "item = await db",
        .to = "item = db",
        .at = "item",
    },
    .{
        .kind = .worker_names_missing_action,
        .path = note,
        .from = "action.note_sent",
        .to = "action.note_snt",
        .at = "note_snt",
    },
    .{
        .kind = .worker_names_no_action,
        .path = note,
        .from = "  action.note_sent(ctx.id, {});\n",
        .to = "",
        .at = "",
    },
};

const mistakes_sql = [_]Mistake{
    .{
        .kind = .render_sql_not_select,
        .path = create,
        .from = "  const { existing, items } = ctx.prefetched;\n",
        .to = "  const { existing, items } = ctx.prefetched;\n" ++
            "  const sql = \"UPDATE items SET name = ?1\";\n",
        .at = "UPDATE items",
    },
    .{
        .kind = .query_used_as_list,
        .path = create,
        .from = "  const { existing, items } = ctx.prefetched;\n",
        .to = "  const items = ctx.prefetched.existing.map((item: any) => item);\n" ++
            "  const existing = null;\n",
        .at = "map((item: any)",
    },
    .{
        .kind = .prefetch_key_not_name,
        .path = list,
        .from = "    items: db",
        .to = "    \"the-items\": db",
        .at = "\"the-items\"",
    },
    .{
        .kind = .prefetch_name_twice,
        .path = list,
        .from = "    items: db",
        .to = "    items: db.queryAll(\"SELECT id FROM items LIMIT 5\", []),\n    items : db",
        .at = "items :",
    },
    .{
        .kind = .prefetch_name_too_long,
        .path = list,
        .from = "    items: db",
        .to = "    " ++ "i" ** 256 ++ ": db",
        .at = "iii",
    },
    .{
        .kind = .sql_two_statements,
        .path = create,
        .from = "VALUES (?1, ?2, ?3)",
        .to = "VALUES (?1, ?2, ?3); DELETE FROM items",
        .at = "DELETE",
    },
    .{
        .kind = .handle_sql_returns_rows,
        .path = create,
        .from = "VALUES (?1, ?2, ?3)",
        .to = "VALUES (?1, ?2, ?3) RETURNING id",
        .at = "RETURNING",
    },
    .{
        .kind = .sql_column_required,
        .path = create,
        .from = "INSERT OR IGNORE INTO items (id, name, created_at) VALUES (?1, ?2, ?3)",
        .to = "INSERT INTO items (id, created_at) VALUES (?1, ?3 || ?2)",
        .at = "items",
    },
    .{
        .kind = .write_before_refusal,
        .path = create,
        .from = "  return \"ok\";",
        .to = "  if (ctx.data.name === \"x\") return \"name_missing\";\n  return \"ok\";",
        .at = "\"name_missing\"",
    },
};

const mistakes_client = [_]Mistake{
    .{
        .kind = .client_action_unknown,
        .path = list,
        .from = "action.create_item",
        .to = "action.createItem",
        .at = "createItem",
    },
    .{
        .kind = .client_action_without_id,
        .path = list,
        .from = "(genId(), { name })",
        .to = "({ name }, {})",
        .at = "",
    },
    .{
        .kind = .client_binding_half_closed,
        .path = list,
        .from = "{{message}}",
        .to = "{{message}",
        .at = "{{",
    },
    // With neither brace, before a closing tag.
    .{
        .kind = .client_binding_half_closed,
        .path = list,
        .from = "{{message}}",
        .to = "{{message",
        .at = "{{",
    },
    .{
        .kind = .client_string_cut,
        .path = list,
        .from = "  await action.",
        .to = "  alert(\"a\\nb\"); await action.",
        .at = "\\n",
    },
    .{
        .kind = .client_script_syntax,
        .path = list,
        .from = "async function add() {",
        .to = "async function add(button: HTMLElement) {",
        .at = "button",
    },
    .{
        .kind = .file_holds_jsx,
        .path = list,
        .from = "  page.html(`<!DOCTYPE",
        .to = "  page.html(<p>None.</p>, {});\n  page.html(`<!DOCTYPE",
        .at = "<p>",
    },
    .{
        .kind = .file_not_utf8,
        .path = create,
        .from = "\"ok\";",
        .to = "\"ok\"; // caf\xe9",
        .at = "\xe9",
    },
};

/// What a regular expression holds hides nothing after it, and of a file
/// that does not parse nothing is said but that: what the checks that
/// read text made of it (`annotation_code.zig`), a clock read here, is not.
const mistakes_code = [_]Mistake{
    .{
        .kind = .clock_read,
        .path = create,
        .from = "  db.execute(",
        .to = "  const name = ctx.data.name.replace(/[\"']/g, \"\"); const t = Date.now();\n" ++
            "  db.execute(",
        .at = "Date.now()",
    },
    .{
        .kind = .client_file_not_parsed,
        .path = create,
        .from = "  db.execute(",
        .to = "  const t = Date.now();\n  const x = (;\n  db.execute(",
        .at = "",
    },
    // More of them than a build shows.
    .{
        .kind = .client_file_not_parsed,
        .path = create,
        .from = "  db.execute(",
        .to = "  Date.now();\n" ** (diagnostic.errors_max + 1) ++
            "  const x = (;\n  db.execute(",
        .at = "",
    },
};

/// Every one. `compile_compare_samples.zig` builds each two ways.
pub const mistakes_all = mistakes_annotation ++ mistakes_route ++ mistakes_sdk ++ mistakes_sql ++
    mistakes_client ++ mistakes_code;

test "scaffolded project: each mistake is one error, of its kind, at its place" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var failed: u32 = 0;
    for (mistakes_all) |mistake| {
        mistake_check(shell, project, mistake) catch |err| switch (err) {
            error.MistakeNotSaid => failed += 1,
            else => return err,
        };
    }
    try std.testing.expectEqual(@as(u32, 0), failed);
}

fn mistake_check(shell: *Shell, project: []const u8, mistake: Mistake) !void {
    const arena = shell.arena.allocator();
    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    const own = !std.mem.eql(u8, mistake.path, note);
    const before = if (own) try dir.readFileAlloc(arena, mistake.path, 1 << 20) else worker_file;
    const from = std.mem.indexOf(u8, before, mistake.from) orelse return error.TestUnexpectedResult;
    const after = if (mistake.from.len == 0)
        mistake.to
    else
        try std.mem.concat(arena, u8, &.{
            before[0..from], mistake.to, before[from + mistake.from.len ..],
        });
    try dir.writeFile(.{ .sub_path = mistake.path, .data = after });
    defer {
        if (own) {
            dir.writeFile(.{ .sub_path = mistake.path, .data = before }) catch
                @panic("the file could not be put back");
        } else {
            dir.deleteFile(mistake.path) catch @panic("the file could not be removed");
        }
    }

    const said = try build_said(shell, project);
    // Refused before anything is generated.
    try std.testing.expectError(
        error.FileNotFound,
        dir.access("framework/project.generated.zig", .{}),
    );
    const kind = @tagName(mistake.kind);
    const title = try shell.fmt("error[{s}]: ", .{kind});
    const count = std.mem.count(u8, said, "error[");
    // An empty `at` is a place that is not in the change: the kind alone.
    const place = if (mistake.at.len == 0) "" else place: {
        const at = std.mem.indexOfPos(u8, after, from, mistake.at) orelse
            return error.TestUnexpectedResult;
        const line_start = if (std.mem.lastIndexOfScalar(u8, after[0..at], '\n')) |newline|
            newline + 1
        else
            0;
        break :place try shell.fmt("--> {s}:{d}:{d}\n", .{
            mistake.path,
            std.mem.count(u8, after[0..at], "\n") + 1,
            at - line_start + 1,
        });
    };
    if (count == 1 and std.mem.startsWith(u8, said, title) and
        std.mem.indexOf(u8, said, place) != null) return;
    std.debug.print("{s} at {s}: the build said:\n{s}\n", .{ kind, place, said });
    return error.MistakeNotSaid;
}

/// What the build of the project says of a mistake: all of its stderr.
pub fn build_said(shell: *Shell, project: []const u8) ![]const u8 {
    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    const build = try shell.exec_raw("{cli} build", .{ .cli = cli_exe });
    if (build.term == .Exited and build.term.Exited == 1) return build.stderr;
    return "nothing: it did not stop with exit code 1\n";
}

test "scaffolded project: ordinary words that are also the SDK's, SQL's or Zig's build" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const arena = shell.arena.allocator();
    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = note, .data = worker_file });
    // An action and statuses named with words Zig keeps, `action` and
    // `worker` as a variable and a field, a query's name in quotes, a
    // number no 64-bit integer holds, pages that begin like SQL, and
    // quotes, brackets and slashes in regular expressions.
    try dir.writeFile(.{ .sub_path = "src/test.ts", .data = 
        \\import type { RouteRequest, HandleContext, PrefetchContext } from "kissly";
        \\import type { PrefetchDb, RenderContext, Page } from "kissly";
        \\
        \\// [route] .test
        \\// match POST /test/:id
        \\export function route(req: RouteRequest) {
        \\  const id = req.params.id.replace(/`/g, "");
        \\  return { id, data: { action: "keep", worker: "none" } };
        \\}
        \\// [prefetch] .test
        \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
        \\  return { "item": db.query("SELECT id FROM items WHERE created_at < 99999999999999999999", []) };
        \\}
        \\// [handle] .test
        \\export function handle(ctx: HandleContext): string {
        \\  const action = ctx.data.action;
        \\  if (/[{"']/.test(action)) return "error";
        \\  if (action === "resume") return "error";
        \\  return "ok";
        \\}
        \\// [render] .test
        \\export function render(ctx: RenderContext, page: Page): void {
        \\  let title = "";
        \\  if (ctx.status === "ok") title = "Update from the shop";
        \\  if (ctx.status === "error") title = "Delete it";
        \\  title = title.replace(/`|}/g, "");
        \\  page.html(`<!DOCTYPE html><html lang="en"><head><title>${title}</title></head></html>`, {});
        \\}
        \\
    });
    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    // Every command says how it is used, on stdout, and that is success:
    // before the first build too, when no server is there to be asked.
    for ([_][]const u8{
        "new",   "build", "check",    "dev",    "start",
        "trace", "reset", "failures", "replay", "create",
    }) |command| {
        const help = try shell.exec_raw(
            "{cli} {command} --help",
            .{ .cli = cli_exe, .command = command },
        );
        try std.testing.expectEqual(@as(u32, 0), help.term.Exited);
        const usage = try shell.fmt("kissly {s}: ", .{command});
        try std.testing.expect(std.mem.startsWith(u8, help.stdout, usage));
        try std.testing.expectEqual(@as(usize, 0), help.stderr.len);
    }

    const build = try shell.exec_raw("{cli} build", .{ .cli = cli_exe });
    if (build.term != .Exited or build.term.Exited != 0) {
        std.debug.print("stderr: {s}\n", .{build.stderr});
        return error.TestUnexpectedResult;
    }
    const generated = try dir.readFileAlloc(arena, "framework/project.generated.zig", 1 << 20);
    try std.testing.expect(std.mem.indexOf(u8, generated, "@\"test\" = ") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "@\"error\"") != null);

    // The server that ships is of this build, so `start` passes it on (to
    // be told the flag is unknown). Once another scan has written the
    // tables, as `dev` does, `start` says so before a page fails.
    const passed = try shell.exec_raw("{cli} start --no-such-flag", .{ .cli = cli_exe });
    try std.testing.expect(std.mem.indexOf(u8, passed.stderr, "no-such-flag") != null);
    const manifest = try dir.readFileAlloc(arena, "framework/manifest.json", 1 << 20);
    const digest_at = std.mem.indexOf(u8, manifest, "\"build_digest\": \"").? + 17;
    const digest = manifest[digest_at..];
    digest[0] = if (digest[0] == '0') '1' else '0';
    try dir.writeFile(.{ .sub_path = "framework/manifest.json", .data = manifest });
    const stale = try shell.exec_raw("{cli} start --no-such-flag", .{ .cli = cli_exe });
    try std.testing.expectEqual(@as(u32, 1), stale.term.Exited);
    try std.testing.expect(std.mem.startsWith(u8, stale.stderr, "error[server_stale]: " ++
        "framework/bin/server is not the build of the files beside it\n"));
}

test "scaffolded project: a cache that is named by a relative path is said before a build" {
    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try shell.pushd(project);
    defer shell.popd();

    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", "cache");
    // `--timeout`: a `dev` that took it would go on for ever.
    inline for (.{ "build", "dev --port=0 --timeout=1", "check" }) |command| {
        const ended = try shell.exec_raw("{cli} " ++ command, .{ .cli = cli_exe });
        errdefer std.debug.print("{s}:\n{s}{s}\n", .{ command, ended.stdout, ended.stderr });
        try std.testing.expectEqual(std.process.Child.Term{ .Exited = 1 }, ended.term);
        // That and nothing more: no stack of the program.
        try std.testing.expect(std.mem.startsWith(u8, ended.stderr, "error[path_relative]: "));
        try std.testing.expectEqual(4, std.mem.count(u8, ended.stderr, "\n"));
    }
    try std.testing.expectError(error.FileNotFound, std.fs.cwd().access(
        try shell.fmt("{s}/cache", .{project}),
        .{},
    ));
}
