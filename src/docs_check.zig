//! The check of the hand-written documentation against the code: the
//! website's chapters (site/docs) and the guide (docs/guide). What a
//! page says in these three forms must exist:
//!
//! - a flag, `--name`: one `kissly` takes (`reference.flags`);
//! - a build error, `error[name]`: a kind the build has
//!   (`build_diagnostic.Kind`);
//! - a number with its unit, `4,096 bytes`, `5 seconds`, `64 KB`: the
//!   value of a limit (`limits_build.zig`).
//!
//! A mention that does not is an error naming the file and line; there
//! are no warnings. `./zig/zig build tidy` runs it (so `ci -- smoke` and
//! the gates do), from the repository's root.
//!
//! And on the pages whose code a reader copies (`code_pages`), each block
//! of code is one a test runs: its text, whole, is in one of the files
//! that test builds. A recipe's (`recipes`) is in its own app.
//!
//! The guide is also in every project, as `framework/guide/`
//! (`project_guide.zig`), so a link of its pages goes to another of them
//! or to the web, and a page is named by where a project has it.
//!
//! And `AGENTS.md`, which `kissly new` writes into a project, is read
//! as a page is, and each thing it names between backticks is known: a
//! page of the guide, a command, a word the tool says (`agents_words`), or
//! one that is the text's own (`agents_own`). So is what the pages name
//! that it opens for a level (`agents_pages`).
//!
//! And on the pages about `kissly check` (`docs/guide/testing*.md`):
//!
//! - what a page shows `check` printing (a block of the language
//!   `output`) is in a file a test compares with what it prints
//!   (`output_files`); a line of `audit.txt` (a block of the language
//!   `audit`) is a line of the shop's;
//! - the table of every step in `testing.md` has each word and method
//!   the parser of tests has (`check_steps.zig`), and each of its
//!   examples is one the parser takes (`steps_table_check`);
//! - a page has at most the words of its budget (`word_budgets`).
//!
//! And `docs/guide/start.md`, the page read before any other, names every
//! other page of the guide, with how many words it has (`start_check`).
//!
//! What is checked is only that the thing exists, not that the sentence
//! around it is true: `5 seconds` passes wherever it is written. What
//! is not checked at all: a count with no unit ("up to 16"), a
//! directive's value written without a space (`// timeout 30s`, any
//! value in its range), and, outside `AGENTS.md`, the names of commands.
//!
//! A page also says things in these forms that are not the framework's:
//! another program's flag, a measurement, the size of a field. Each is
//! named below with what it is, and each entry must still be met by
//! its page: one that no longer is, is an error too, so the lists
//! cannot outlive what they excuse.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

const build_diagnostic = @import("build_diagnostic.zig");
const check_refusal = @import("check_refusal.zig");
const check_steps = @import("check_steps.zig");
const http = @import("dte/http.zig");
const cli_arguments = @import("cli_arguments.zig");
const command_error = @import("command_error.zig");
const failure_record = @import("dte/failure_record.zig");
const failure_words = @import("dte/failure_words.zig");
const start_error = @import("dte/start_error.zig");
const guide_dir = @import("project_guide.zig").guide_dir ++ "/";
const reference = @import("reference.zig");
const stdx = @import("stdx");
const limits = reference.limits;

const guide_root = "docs/guide";
/// The directories read, every `.md` under them.
const roots = [_][]const u8{ guide_root, "site/docs" };

/// What `kissly new` writes for an agent (`cli.zig`).
const agents_path = "templates/ts/AGENTS.md";
/// The same for a project of Zig.
const agents_path_zig = "templates/zig/AGENTS.md";
const agents_paths = [_][]const u8{ agents_path, agents_path_zig };
/// The pages of the guide that are the rest of `AGENTS.md`: a level opens
/// the ones it needs, so that a sketch does not pay for reading them. What
/// they name is held as what it names is.
const agents_pages = [_][]const u8{
    guide_root ++ "/level-choosing.md",
    guide_root ++ "/level-floor.md",
    guide_root ++ "/level-going-up.md",
    guide_root ++ "/level-growing.md",
    guide_root ++ "/level-serious.md",
};

const action_example = "templates/ts/src/create_item.ts";

/// What `AGENTS.md` and its pages say of the tool, and the code that makes
/// it so: when the code changes the word, the text is changed with it. A
/// line's end in the text is a space here.
const agents_words = [_]struct { text: []const u8, file: []const u8, code: []const u8 }{
    .{ .text = "`given`", .file = "src/check_steps.zig", .code = "\"given\"" },
    .{ .text = "`NOT REACHED`", .file = "src/check_audit_list.zig", .code = "\"NOT REACHED\"" },
    .{ .text = "\"Reached by\"", .file = "src/check_audit_list.zig", .code = "\"reached by\"" },
    .{
        .text = "`NOT RUN`",
        .file = "src/check_audit_list.zig",
        .code = "\"NOT RUN: a worker's code does not run in a test\"",
    },
    .{
        .text = "A worker's own code runs in no test",
        .file = "src/check_audit_list.zig",
        .code = "a worker's code does not run in a test",
    },
    .{ .text = "`ann opens`", .file = "src/check_steps.zig", .code = "\"opens\"" },
    .{ .text = "`ann clicks`", .file = "src/check_steps.zig", .code = "\"clicks\"" },
    .{ .text = "a new step", .file = "src/check_audit_list.zig", .code = "error[step_new]" },
    .{ .text = "`audit.txt`", .file = "src/check_main.zig", .code = "\"audit.txt\"" },
    .{ .text = "`git diff audit.txt`", .file = "src/check_main.zig", .code = "\"audit.txt\"" },
    .{ .text = "`workers.txt`", .file = "src/check_worker_code.zig", .code = "\"workers.txt\"" },
    .{
        .text = "exits with 0",
        .file = "src/cli_arguments.zig",
        .code = "Exit 0: every test passed",
    },
    .{ .text = "`tests/*.test`", .file = "src/cli_arguments.zig", .code = "tests/*.test" },
    .{ .text = "`.test`", .file = "src/cli_arguments.zig", .code = ".test" },
    .{ .text = "`src/<name>.ts`", .file = "cli.zig", .code = "actions_dir = \"src\"" },
    .{ .text = "`src/<name>.zig`", .file = "cli.zig", .code = "actions_dir = \"src\"" },
    .{ .text = "`plugins/<name>/`", .file = "cli.zig", .code = "plugins_dir = \"plugins\"" },
    .{ .text = "`framework/`", .file = "templates/ts/dot-gitignore", .code = "\n/framework/\n" },
    .{
        .text = "`framework/guide/`",
        .file = "src/project_guide.zig",
        .code = "guide_dir = \"framework/guide\"",
    },
    .{
        .text = "`schema.sql`",
        .file = "src/annotation_migrations.zig",
        .code = "schema_name = \"schema.sql\"",
    },
    .{
        .text = "`migrations/`",
        .file = "src/annotation_migrations.zig",
        .code = "migrations_dir = \"migrations\"",
    },
    .{ .text = "`route`", .file = action_example, .code = "function route(" },
    .{ .text = "`prefetch`", .file = action_example, .code = "function prefetch(" },
    .{ .text = "`handle`", .file = action_example, .code = "function handle(" },
    .{ .text = "`render`", .file = action_example, .code = "function render(" },
    .{ .text = "`assert`", .file = "packages/ts/src/index.ts", .code = "export { assert }" },
    .{ .text = "`ctx.user`", .file = "packages/ts/src/types.ts", .code = "user: string" },
    .{ .text = "`ctx.visitor`", .file = "packages/ts/src/types.ts", .code = "visitor: string" },
    .{ .text = "`AGENTS.md`", .file = "cli.zig", .code = ".{ \"AGENTS.md\", " },
    .{ .text = "`LIMIT`", .file = "src/build_diagnostic.zig", .code = "a `LIMIT` is not a number" },
    .{ .text = "`CHECK`", .file = guide_root ++ "/rules.md", .code = "`CHECK`" },
};

/// What `AGENTS.md` and its pages name that is not the tool's: the files
/// they have the agent write, the levels, and examples.
const agents_own = [_][]const u8{
    "`RULES.md`",
    "`src/refund.test.ts`",
    "`COMPLAINTS.md`",
    "`total_cents`",
    "`hold_ms`",
    "`starts_at_ms`",
    "`people_max`",
    "`<file>`",
    "`if (a && b || c)`",
    "`if (a and b or c)`",
    "`std.debug.assert`",
    "`std`",
    "`switch`",
    "`else`",
    "`if (booking.paid) assert(booking.paid_cents > 0);`",
    // The level, as its line in `AGENTS.md` says it.
    "`not chosen`",
    "`sketch`",
    "`growing`",
    "`serious`",
};

/// Pages written from the code: they are what the others are read
/// against.
const generated = reference.pages ++ [_][]const u8{
    "docs/guide/build-errors.md",
    "docs/guide/testing-errors.md",
};

/// Flags of other programs that the pages name.
const flags_foreign = [_]struct { flag: []const u8, whose: []const u8 }{
    .{ .flag = "--security-opt", .whose = "docker run" },
    .{ .flag = "--rm", .whose = "docker run" },
    .{ .flag = "--inspect-brk", .whose = "node" },
    .{ .flag = "--cpu-prof", .whose = "node" },
    .{ .flag = "--import", .whose = "node" },
    .{ .flag = "--test", .whose = "node" },
    .{ .flag = "--test-reporter", .whose = "node" },
    .{ .flag = "--strip-components", .whose = "tar" },
    .{ .flag = "--retry", .whose = "curl" },
    .{ .flag = "--retry-connrefused", .whose = "curl" },
    // The program's own too, but not one of a command, so the reference has no row for it.
    .{ .flag = "--version", .whose = "kissly itself, and node" },
    .{ .flag = "--image", .whose = "CSS: a custom property" },
    .{ .flag = "--no", .whose = "tsc: --noEmit, read up to its capital" },
};

/// What a mention is, when it is not the framework's.
const Excused = struct {
    path: []const u8,
    /// The mention as the page writes it.
    text: []const u8,
    why: []const u8,
};

const measurement = "a measurement";
const field_size = "the size of a field, not a limit";
const example = "an example's own value";
const derived = "worked out from limits (a sum, a product or a spread of them), not one itself";
const trace_file_max = "`trace --file-max`'s own default (`trace_file_max_default`, main.zig)";
const tick = "the server's tick, the grain a CALL's time is counted in";

const excused = [_]Excused{
    .{ .path = "docs/guide/assets.md", .text = "16 bytes", .why = field_size },
    .{ .path = "docs/guide/benchmark.md", .text = "0.18 ms", .why = example },
    .{ .path = "docs/guide/benchmark.md", .text = "0.57 ms", .why = example },
    .{ .path = "docs/guide/benchmark.md", .text = "0.08 ms", .why = example },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "12 MB", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "49 MB", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "340 MB", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "130 MB", .why = derived },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "11 MB", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "20.311 ms", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "0.026 ms", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "0.279 ms", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "1.113 ms", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "52428800 bytes", .why = example },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "1.2 GB", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "7 minutes", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "40 s", .why = example },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "62 s", .why = example },
    .{ .path = "docs/guide/your-first-app.md", .text = "2 GB", .why = measurement },
    .{ .path = "docs/guide/zig.md", .text = "4.5 GB", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "50 MB", .why = trace_file_max },
    .{ .path = "docs/guide/failures.md", .text = "10 ms", .why = tick },
    .{ .path = "docs/guide/failures.md", .text = "30 ms", .why = example },
    .{ .path = "docs/guide/failures.md", .text = "130 MB", .why = derived },
    .{ .path = "docs/guide/failures.md", .text = "516 KiB", .why = derived },
    .{ .path = "docs/guide/failures.md", .text = "131 bytes", .why = example },
    .{ .path = "docs/guide/failures.md", .text = "0 bytes", .why = example },
    .{ .path = "docs/guide/failures.md", .text = "15000 bytes", .why = example },
    .{ .path = "docs/guide/failures.md", .text = "47 bytes", .why = example },
    .{ .path = "docs/guide/failures.md", .text = "15 bytes", .why = example },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "5 ms", .why = measurement },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "1.3 seconds", .why = measurement },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "72 seconds", .why = derived },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "8 bytes", .why = field_size },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "2 KB", .why = derived },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "70 seconds", .why = derived },
    .{ .path = "docs/guide/on-the-internet.md", .text = "130 MB", .why = derived },
    .{ .path = "docs/guide/on-the-internet.md", .text = "1.2 GB", .why = measurement },
    .{ .path = "docs/guide/on-the-internet.md", .text = "55 MB", .why = measurement },
    .{ .path = "docs/guide/scaling.md", .text = "50MB", .why = example },
    .{ .path = "docs/guide/scaling.md", .text = "5KB", .why = example },
    .{ .path = "docs/guide/start.md", .text = "2 GB", .why = measurement },
    .{ .path = "docs/guide/workers.md", .text = "4,080 bytes", .why = derived },
    .{ .path = "docs/guide/testing-pages.md", .text = "23 MB", .why = measurement },
    .{
        .path = "docs/guide/testing-check.md",
        .text = "error[step_new]",
        .why = "what `check` says of its list (`check_audit_list.zig`), not the build",
    },
    .{
        .path = "docs/guide/testing-check.md",
        .text = "error[reach_lost]",
        .why = "what `check` says of its list (`check_audit_list.zig`), not the build",
    },
    .{ .path = "site/docs/recipes/keep-old-promises.md", .text = "72 hours", .why = example },
};

/// Files `zig build test-project` builds and runs: the scaffold and the
/// guide's app, in a browser (`project_tests_first_app.zig`), and the
/// shop's own tests (`project_tests_check.zig`).
const code_files = [_][]const u8{
    // A case of gaps/ that `project_tests_check_kept.zig` runs.
    "gaps/old-rows/app/migrations/0002_terms.sql",
    "gaps/old-rows/app/tests/kept/0001_january.sql",
    "gaps/old-rows/app/tests/old_terms.test",
    "templates/ts/src/list_items.ts",
    "templates/ts/src/create_item.ts",
    "templates/zig/src/list_items.zig",
    "templates/zig/src/create_item.zig",
    "examples/first-app-zig/src/add_vote.zig",
    "src/testdata/zig_workers/src/jobs.zig",
    "examples/first-feature/schema.sql",
    "examples/first-feature/src/show_item.ts",
    "examples/first-feature/src/add_vote.ts",
    "examples/first-feature/tests/one_vote.test",
    "examples/first-app/schema.sql",
    "examples/first-app/migrations/0002_add_votes.sql",
    "examples/first-app/migrations/0003_add_items_by_age.sql",
    "examples/first-app/src/list_items.ts",
    "examples/first-app/src/create_item.ts",
    "examples/first-app/src/add_vote.ts",
    "examples/first-app/src/browse_items.ts",
    "examples/first-app/tests/one_vote.test",
    // The steps of the run `project_tests_repl.zig` plays on it.
    "src/testdata/repl_first_app_steps.txt",
    "examples/files/schema.sql",
    "examples/files/src/show_files.ts",
    "examples/files/src/add_photo.ts",
    "examples/files/src/shrink_photo.ts",
    "examples/files/src/add_contract.ts",
    "examples/files/src/get_contract.ts",
    "examples/files/src/remove_contract.ts",
    "examples/files/tests/contract_is_private.test",
    "examples/files/tests/photo_shrinks.test",
    "examples/one-part/src/show_list.ts",
    "examples/one-part/src/get_tasks.ts",
    "examples/one-part/tests/closing.test",
    // Put in the app's page by `project_tests_one_part.zig`.
    "src/testdata/one_part_follow.js",
    "examples/ecommerce-ts/tests/cancel_charged.test",
    "examples/ecommerce-ts/tests/code_expires.test",
    "examples/ecommerce-ts/tests/ended_not_charged.test",
    "examples/ecommerce-ts/tests/page_home.test",
    "examples/ecommerce-ts/tests/page_retry.test",
    "examples/ecommerce-ts/tests/purge_late.test",
    "examples/ecommerce-ts/tests/retry_same_charge.test",
    "examples/ecommerce-ts/tests/sign_in.steps",
};

/// The page read before any other.
const start_page = "docs/guide/start.md";

/// Pages whose blocks of `code_languages` are taken from `code_files`.
/// A block of no language is a command or what one prints.
const code_pages = [_][]const u8{
    start_page,
    "docs/guide/your-first-app.md",
    "docs/guide/pagination.md",
    "docs/guide/testing.md",
    "docs/guide/testing-workers-and-time.md",
    "docs/guide/testing-pages.md",
    "docs/guide/testing-kept-rows.md",
    "docs/guide/testing-repl.md",
    "docs/guide/files.md",
    "docs/guide/update-one-part.md",
    "docs/guide/zig.md",
};

/// The pages about `kissly check`: every page of the guide whose name
/// begins so, and no other.
const testing_prefix = "docs/guide/testing";

/// What `check` prints, each a file a test compares with it
/// (`project_tests_first_app.zig`). A block of the language `output` on a
/// page of `output_pages` is in one of them, whole, without its line that
/// runs a call again (`= again:`): the reference in it is drawn from the
/// SDK's source, so no test states it.
const output_files = [_][]const u8{
    "src/testdata/check_first_app.txt",
    "src/testdata/check_first_app_rule_broken.txt",
    "src/testdata/check_page_press_failed.txt",
    "src/testdata/check_page_not_tested.txt",
    // What `repl` prints (`project_tests_repl.zig`, `first_app`).
    "src/testdata/repl_first_app.txt",
};
const output_again = "= again: kissly replay ";

/// The shop's list, written by `check` and committed: the `example` gate
/// fails when it is stale. Each line of a block of the language `audit`
/// is one of its lines, the spaces that pad it into columns apart.
const audit_file = "examples/ecommerce-ts/audit.txt";

/// The pages whose blocks of `output` and `audit` are read. On those
/// about `check` a block of no language is commands, and nothing printed.
const output_pages = [_][]const u8{
    "docs/guide/your-first-app.md",
    "docs/guide/testing.md",
    "docs/guide/testing-workers-and-time.md",
    "docs/guide/testing-check.md",
    "docs/guide/testing-pages.md",
    "docs/guide/testing-kept-rows.md",
    "docs/guide/testing-repl.md",
};

/// A block of `output` that no test compares, by its first line.
const outputs_unheld = [_]struct { path: []const u8, first: []const u8, why: []const u8 }{
    .{
        .path = "docs/guide/testing-check.md",
        .first = "failed: complete_order: an `assert` in it did not hold",
        .why = "what the random requests find is drawn from the SDK's source: its people " ++
            "and ids differ from one version to the next. Its form is held " ++
            "(`project_tests_check_random.zig`, `mistake_expect`), not its bytes",
    },
};
var outputs_unheld_met = [_]u32{0} ** outputs_unheld.len;

/// What a line of a block of no language begins with, on a page about
/// `check`: a command to type.
const commands = [_][]const u8{ "kissly ", "grep ", "git ", "mv ", "node " };

/// The most words of a page, as `wc -w` counts them, code and tables too.
/// Agents read a short page whole and cut a part out of a long one
/// (`docs/plans/guide-sections.md`), so a page that grows past its budget
/// is cut, or divided where its question changes, not let through. What a
/// tool says itself (its output, `--help`, a refusal) is not said again.
/// A page about `check` that is not named here has `words_max`; any other
/// has no budget yet (step 8 of that plan).
const words_max = 1300;
const word_budgets = [_]struct { path: []const u8, words: u32 }{
    // Read by everybody, before the first line of code.
    .{ .path = start_page, .words = 1200 },
    // One question each, read alone: 1,500 words is one sitting.
    .{ .path = "docs/guide/actions.md", .words = 1500 },
    .{ .path = "docs/guide/rules.md", .words = 1500 },
    .{ .path = "docs/guide/workers.md", .words = 1500 },
    .{ .path = "docs/guide/outside-services.md", .words = 1500 },
    .{ .path = "docs/guide/cron.md", .words = 1500 },
    .{ .path = "docs/guide/forms.md", .words = 1400 },
    .{ .path = "docs/guide/update-one-part.md", .words = 950 },
    // Read beside `actions.md` or `rules.md`, never alone.
    .{ .path = "docs/guide/time.md", .words = 600 },
    // Read before each change of a site in use.
    .{ .path = "docs/guide/changing-a-live-site.md", .words = 1200 },
    // Where both kinds of test go, and the words of `.test`. Ten of them
    // are the row of its last table that leads to `repl`.
    .{ .path = "docs/guide/testing.md", .words = 1360 },
    // Each end of a worker in its examples says what it was told.
    .{ .path = "docs/guide/testing-workers-and-time.md", .words = 850 },
    // 220 of them are `workers.txt`: what `check` does with a worker's own
    // code, which no other page says, and the file's lines as they are.
    .{ .path = "docs/guide/testing-check.md", .words = 1010 },
    // Read on top of `AGENTS.md`, before each feature: a level's page is
    // what the level costs in reading.
    .{ .path = "docs/guide/level-choosing.md", .words = 450 },
    .{ .path = "docs/guide/level-floor.md", .words = 700 },
    .{ .path = "docs/guide/level-going-up.md", .words = 750 },
    .{ .path = "docs/guide/level-growing.md", .words = 900 },
    .{ .path = "docs/guide/level-serious.md", .words = 1100 },
};
/// The website's recipes, each page's code taken from the app of its own
/// that a test runs (`project_tests_recipe_*.zig`): its SQL, its
/// TypeScript or its tests. Every page of `recipes_root` is here.
const recipes_root = "site/docs/recipes/";
const recipes = [_]struct { page: []const u8, app: []const u8 }{
    .{ .page = "chaining-actions.md", .app = "examples/recipes/chaining-actions" },
    .{ .page = "one-source-of-truth.md", .app = "examples/recipes/one-source-of-truth" },
    .{ .page = "ask-dont-trust.md", .app = "examples/recipes/ask-dont-trust" },
    .{ .page = "keep-old-promises.md", .app = "examples/recipes/keep-old-promises" },
};

const code_languages = [_][]const u8{ "ts", "js", "html", "sql", "test", "zig" };

/// How many times each entry of the lists above was met.
var flags_foreign_met = [_]u32{0} ** flags_foreign.len;
var excused_met = [_]u32{0} ** excused.len;

var errors_count: u32 = 0;

fn fail(path: []const u8, line_number: u32, comptime format: []const u8, arguments: anytype) void {
    errors_count += 1;
    // A test counts what is refused, and says nothing.
    if (builtin.is_test) return;
    const stderr = std.io.getStdErr().writer();
    stderr.print("{s}:{d}: error: ", .{ path, line_number }) catch {};
    stderr.print(format ++ "\n", arguments) catch {};
}

fn excused_find(path: []const u8, text: []const u8) bool {
    for (excused, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.path, path) and std.mem.eql(u8, entry.text, text)) {
            excused_met[index] += 1;
            return true;
        }
    }
    return false;
}

// =====================================================================
// Numbers with a unit
// =====================================================================

const Dimension = enum { bytes, milliseconds };

const UnitWord = struct {
    word: []const u8,
    dimension: Dimension,
    size: u64,
    /// A unit prose rounds to: `64 KB` for 65,535 bytes.
    rounded: bool = false,
};

const unit_words = [_]UnitWord{
    .{ .word = "byte", .dimension = .bytes, .size = 1 },
    .{ .word = "bytes", .dimension = .bytes, .size = 1 },
    .{ .word = "KB", .dimension = .bytes, .size = 1024, .rounded = true },
    .{ .word = "KiB", .dimension = .bytes, .size = 1024, .rounded = true },
    .{ .word = "MB", .dimension = .bytes, .size = 1024 * 1024, .rounded = true },
    .{ .word = "MiB", .dimension = .bytes, .size = 1024 * 1024, .rounded = true },
    .{ .word = "GB", .dimension = .bytes, .size = 1024 * 1024 * 1024, .rounded = true },
    .{ .word = "GiB", .dimension = .bytes, .size = 1024 * 1024 * 1024, .rounded = true },
    .{ .word = "ms", .dimension = .milliseconds, .size = 1 },
    .{ .word = "s", .dimension = .milliseconds, .size = std.time.ms_per_s },
    .{ .word = "second", .dimension = .milliseconds, .size = std.time.ms_per_s },
    .{ .word = "seconds", .dimension = .milliseconds, .size = std.time.ms_per_s },
    .{ .word = "minute", .dimension = .milliseconds, .size = std.time.ms_per_min },
    .{ .word = "minutes", .dimension = .milliseconds, .size = std.time.ms_per_min },
    .{ .word = "hour", .dimension = .milliseconds, .size = std.time.ms_per_hour },
    .{ .word = "hours", .dimension = .milliseconds, .size = std.time.ms_per_hour },
    .{ .word = "day", .dimension = .milliseconds, .size = std.time.ms_per_day },
    .{ .word = "days", .dimension = .milliseconds, .size = std.time.ms_per_day },
};

/// A number and its unit as a line writes them.
const Mention = struct {
    text: []const u8,
    /// Null for a number that is not whole (`1.5 seconds`): no limit is.
    number: ?u64,
    unit: UnitWord,
};

/// The numbers with a unit in a line: digits (with commas, or a
/// point), a space or a hyphen, then a unit's word. Without the space
/// only the byte units count (`256KB`): `30s` and `5m` are a
/// directive's values. Digits that end a name (`UTF-8`) are not a
/// number.
const MentionIterator = struct {
    line: []const u8,
    index: usize = 0,

    fn next(iterator: *MentionIterator) ?Mention {
        const line = iterator.line;
        while (iterator.index < line.len) {
            const start = iterator.index;
            if (!std.ascii.isDigit(line[start]) or
                (start > 0 and (std.ascii.isAlphanumeric(line[start - 1]) or
                    line[start - 1] == '.' or line[start - 1] == ',' or line[start - 1] == '_' or
                    line[start - 1] == '-')))
            {
                iterator.index += 1;
                continue;
            }
            var end = start;
            var whole = true;
            var number: u64 = 0;
            while (end < line.len) : (end += 1) {
                const char = line[end];
                if (std.ascii.isDigit(char)) {
                    number = number *| 10 +| (char - '0');
                } else if (end + 1 < line.len and std.ascii.isDigit(line[end + 1]) and
                    (char == ',' or char == '.'))
                {
                    if (char == '.') whole = false;
                } else break;
            }
            iterator.index = end;
            const spaced = end < line.len and (line[end] == ' ' or line[end] == '-');
            const word_start = end + @intFromBool(spaced);
            var word_end = word_start;
            while (word_end < line.len and std.ascii.isAlphabetic(line[word_end])) word_end += 1;
            assert(start < end);
            assert(end <= word_start);
            const word = line[word_start..word_end];
            for (unit_words) |unit| {
                if (!std.mem.eql(u8, unit.word, word)) continue;
                if (!spaced and !unit.rounded) continue;
                iterator.index = word_end;
                return .{
                    .text = line[start..word_end],
                    .number = if (whole) number else null,
                    .unit = unit,
                };
            }
        }
        return null;
    }
};

/// Whether a limit has the value a mention says.
fn limit_exists(mention: Mention) bool {
    assert(mention.unit.size > 0);
    const number = mention.number orelse return false;
    for (limits.all) |limit| {
        const dimension: Dimension = switch (limit.unit) {
            .count => continue,
            .bytes => .bytes,
            .milliseconds => .milliseconds,
        };
        if (dimension != mention.unit.dimension) continue;
        if (limit.value == number *| mention.unit.size) return true;
        if (mention.unit.rounded and
            (limit.value + mention.unit.size / 2) / mention.unit.size == number) return true;
    }
    return false;
}

// =====================================================================
// A page
// =====================================================================

fn page_check(path: []const u8, text: []const u8) void {
    assert(!generated_page(path));
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_number: u32 = 0;
    while (lines.next()) |line| {
        line_number += 1;

        var flag_iterator: reference.FlagIterator = .{ .text = line };
        flags: while (flag_iterator.next()) |flag| {
            for (reference.flags) |known| {
                if (std.mem.eql(u8, known, flag)) continue :flags;
            }
            // Every command's (`stdx/flags.zig`), and no struct's field.
            if (std.mem.eql(u8, flag, "--help")) continue :flags;
            for (flags_foreign, 0..) |foreign, index| {
                if (std.mem.eql(u8, foreign.flag, flag)) {
                    flags_foreign_met[index] += 1;
                    continue :flags;
                }
            }
            fail(path, line_number, "{s} is not a flag of Kissly " ++
                "(docs/guide/reference-cli.md). Another program's flag is named in " ++
                "`flags_foreign`, src/docs_check.zig", .{flag});
        }

        var rest = line;
        while (std.mem.indexOf(u8, rest, "error[")) |at| {
            const name_start = at + "error[".len;
            const name_end = std.mem.indexOfScalarPos(u8, rest, name_start, ']') orelse break;
            const name = rest[name_start..name_end];
            const mention = rest[at .. name_end + 1];
            rest = rest[name_end..];
            // The form itself, `error[kind]: title`, and any of them.
            if (std.mem.eql(u8, name, "kind")) continue;
            if (std.mem.eql(u8, name, "...")) continue;
            if (std.meta.stringToEnum(build_diagnostic.Kind, name) != null) continue;
            // A start's, a command's, and a failed request's.
            if (std.meta.stringToEnum(start_error.Name, name) != null) continue;
            if (std.meta.stringToEnum(command_error.Name, name) != null) continue;
            if (std.meta.stringToEnum(stdx.FlagsError, name) != null) continue;
            if (std.meta.stringToEnum(failure_record.Cause, name) != null) continue;
            // What `check` says of a test it refuses.
            if (std.mem.startsWith(u8, path, testing_prefix) and
                std.meta.stringToEnum(check_refusal.Kind, name) != null) continue;
            if (excused_find(path, mention)) continue;
            fail(path, line_number, "{s}: kissly has no error of that name " ++
                "(docs/guide/build-errors.md, src/dte/start_error.zig, " ++
                "src/command_error.zig, src/dte/failure_record.zig)", .{mention});
        }

        var mentions: MentionIterator = .{ .line = line };
        while (mentions.next()) |mention| {
            if (limit_exists(mention)) continue;
            if (excused_find(path, mention.text)) continue;
            fail(path, line_number, "{s} is not the value of a limit " ++
                "(docs/guide/reference-limits.md). A number that is not a limit is named in " ++
                "`excused`, src/docs_check.zig, with what it is", .{mention.text});
        }
    }
}

/// Every cause of a failed request has its row in the guide, with the
/// words it is told in everywhere else (`failure_words.zig`).
fn causes_check(text: []const u8) void {
    for (std.enums.values(failure_record.Cause)) |cause| {
        const words = failure_words.of(cause);
        var buffer: [512]u8 = undefined;
        const row = std.fmt.bufPrint(&buffer, "\n| `{s}` | {s} | {s} |\n", .{
            @tagName(cause), words.what, words.help,
        }) catch unreachable;
        if (std.mem.indexOf(u8, text, row) != null) continue;
        fail(causes_page, 1, "\"Every cause\" lacks this row: {s}", .{row[1 .. row.len - 1]});
    }
}

const causes_page = "docs/guide/failures.md";

/// The text without its blocks of code, and each line's end a space, so
/// that what is written over two lines is found.
fn prose(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var result = std.ArrayList(u8).init(arena);
    var in_code = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimLeft(u8, line, " "), "```")) {
            in_code = !in_code;
        } else if (!in_code) {
            try result.appendSlice(line);
            try result.append(' ');
        }
    }
    return result.items;
}

fn guide_page_exists(name: []const u8) bool {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, guide_root ++ "/{s}", .{name}) catch return false;
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

/// A page of the guide is read in `docs/guide/` and in a project's
/// `framework/guide/`: its links work in both, and what it names is where a
/// project has it.
fn guide_check(arena: std.mem.Allocator, path: []const u8, text: []const u8) !void {
    var line_number: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        line_number += 1;
        if (std.mem.indexOf(u8, line, guide_root ++ "/") != null) {
            fail(path, line_number, "a project has the guide in " ++ guide_dir ++
                ": name the page there", .{});
        }
        var rest = line;
        while (std.mem.indexOf(u8, rest, guide_dir)) |at| {
            rest = rest[at + guide_dir.len ..];
            const end = std.mem.indexOf(u8, rest, ".md") orelse continue;
            const name = rest[0 .. end + ".md".len];
            if (std.mem.indexOfAny(u8, name, " `") != null) continue;
            if (!guide_page_exists(name)) {
                fail(path, line_number, "the guide has no page {s}", .{name});
            }
        }
    }

    var rest: []const u8 = try prose(arena, text);
    while (std.mem.indexOf(u8, rest, "](")) |at| {
        rest = rest[at + "](".len ..];
        const end = std.mem.indexOfScalar(u8, rest, ')') orelse break;
        const target = rest[0..end];
        // `action[name](...)`, in a sentence: code, not a link.
        if (std.mem.eql(u8, target, "...")) continue;
        if (std.mem.startsWith(u8, target, "https://")) continue;
        const name = target[0 .. std.mem.indexOfScalar(u8, target, '#') orelse target.len];
        if (name.len == 0) continue;
        if (std.mem.indexOfScalar(u8, name, '/') != null or !guide_page_exists(name)) {
            fail(path, 1, "the link to {s} leads to no page of the guide, and the guide is " ++
                "also read in " ++ guide_dir, .{target});
        }
    }
}

fn command_exists(name: []const u8) bool {
    inline for (@typeInfo(cli_arguments.CLIArgs).@"union".fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return true;
    }
    for (cli_arguments.server_commands) |command| {
        if (std.mem.eql(u8, command, name)) return true;
    }
    return false;
}

/// What is between two backticks of `AGENTS.md` or its pages, them
/// included, is something there is.
fn agents_known(span: []const u8) bool {
    assert(span.len > 2);
    assert(span[0] == '`');
    assert(span[span.len - 1] == '`');
    for (agents_words) |word| if (std.mem.eql(u8, word.text, span)) return true;
    for (agents_own) |own| if (std.mem.eql(u8, own, span)) return true;
    const inner = span[1 .. span.len - 1];
    // A flag: `page_check` has read it.
    if (std.mem.startsWith(u8, inner, "--")) return true;
    if (std.mem.endsWith(u8, inner, ".md")) {
        const in_guide = std.mem.startsWith(u8, inner, guide_dir);
        return guide_page_exists(if (in_guide) inner[guide_dir.len..] else inner);
    }
    const command = if (std.mem.startsWith(u8, inner, "kissly "))
        inner["kissly ".len..]
    else
        inner;
    const end = std.mem.indexOfScalar(u8, command, ' ') orelse command.len;
    // `check` alone is the command; `check this` is not one.
    if (command.len == inner.len and end < command.len) return false;
    return command_exists(command[0..end]);
}

/// Each thing `AGENTS.md`, or a page of its own, names is known. Returns
/// its prose.
fn agents_spans_check(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const words = try prose(arena, try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024));
    var spans: u32 = 0;
    var rest = words;
    while (std.mem.indexOfScalar(u8, rest, '`')) |start| {
        const end = std.mem.indexOfScalarPos(u8, rest, start + 1, '`') orelse {
            fail(path, 1, "a backtick is not closed", .{});
            break;
        };
        const span = rest[start .. end + 1];
        rest = rest[end + 1 ..];
        spans += 1;
        if (span.len > 2 and agents_known(span)) continue;
        fail(path, 1, "{s} is no page of the guide, no command, and in neither " ++
            "`agents_words` nor `agents_own`, src/docs_check.zig", .{span});
    }
    assert(spans > 0);
    return words;
}

fn agents_check(arena: std.mem.Allocator) !void {
    var texts: [agents_paths.len + agents_pages.len][]const u8 = undefined;
    for (agents_paths ++ agents_pages, &texts) |path, *text| {
        text.* = try agents_spans_check(arena, path);
    }
    const words = try std.mem.concat(arena, u8, &texts);

    for (agents_words) |word| {
        if (std.mem.indexOf(u8, words, word.text) == null) {
            fail("src/docs_check.zig", 1, "`agents_words` names {s}, which neither " ++
                "{s} nor its pages say any more: remove it", .{ word.text, agents_path });
        }
        const code = try std.fs.cwd().readFileAlloc(arena, word.file, 1024 * 1024);
        if (std.mem.indexOf(u8, code, word.code) == null) {
            fail(agents_path, 1, "it, or a page of its own, says {s}, and {s} has no {s} " ++
                "any more: change the text, and `agents_words`, src/docs_check.zig", .{
                word.text, word.file, word.code,
            });
        }
    }
    for (agents_own) |own| {
        if (std.mem.indexOf(u8, words, own) != null) continue;
        fail("src/docs_check.zig", 1, "`agents_own` names {s}, which neither {s} nor its " ++
            "pages say any more: remove it", .{ own, agents_path });
    }
}

/// Each block of code of a page of `code_pages` or `recipes` is in one of
/// `files`, as it is written, or with each line two spaces further in: a
/// page shows lines of a function's body from its own margin.
fn code_check(
    arena: std.mem.Allocator,
    path: []const u8,
    text: []const u8,
    files: []const []const u8,
) !void {
    assert(files.len > 0);
    const fence = "```";
    var blocks: u32 = 0;
    var line_number: u32 = 1;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "\n" ++ fence)) |at| {
        const language_start = at + 1 + fence.len;
        const language_end = std.mem.indexOfScalarPos(u8, rest, language_start, '\n') orelse break;
        const code_start = language_end + 1;
        const code_end = std.mem.indexOfPos(u8, rest, language_end, "\n" ++ fence) orelse {
            return fail(path, line_number, "a block of code is not closed", .{});
        };
        line_number += @intCast(std.mem.count(u8, rest[0..code_start], "\n"));
        const language = rest[language_start..language_end];
        // With the line end before the fence: whole lines.
        const code = rest[@min(code_start, code_end + 1) .. code_end + 1];
        const read = for (code_languages) |known| {
            if (std.mem.eql(u8, known, language)) break true;
        } else false;
        if (read) {
            blocks += 1;
            const code_inner = try indented(arena, code);
            const found = for (files) |file| {
                if (std.mem.indexOf(u8, file, code) != null) break true;
                if (std.mem.indexOf(u8, file, code_inner) != null) break true;
            } else false;
            if (!found) fail(path, line_number, "this code is in no file that a test runs " ++
                "(`code_files`, `recipes`, src/docs_check.zig): take it from one", .{});
        }
        line_number += @intCast(std.mem.count(u8, rest[code_start .. code_end + 1], "\n"));
        const fence_end = code_end + 1 + fence.len;
        rest = rest[fence_end..];
    }
    if (blocks == 0) fail(path, line_number, "no block of code was read", .{});
}

// =====================================================================
// The pages about `check`
// =====================================================================

/// The blocks of code of a page, in order.
const BlockIterator = struct {
    rest: []const u8,
    line_number: u32 = 1,

    const Block = struct {
        language: []const u8,
        /// Whole lines, each with its line end.
        code: []const u8,
        line_number: u32,
    };

    const fence = "```";

    fn next(blocks: *BlockIterator) ?Block {
        const rest = blocks.rest;
        const at = if (std.mem.startsWith(u8, rest, fence))
            0
        else
            (std.mem.indexOf(u8, rest, "\n" ++ fence) orelse return null) + 1;
        const language_start = at + fence.len;
        const language_end = std.mem.indexOfScalarPos(u8, rest, language_start, '\n') orelse
            return null;
        const code_start = language_end + 1;
        // Not closed: `code_check` says so.
        const close = std.mem.indexOfPos(u8, rest, language_end, "\n" ++ fence) orelse return null;
        const code_end = @max(code_start, close + 1);
        const block: Block = .{
            .language = rest[language_start..language_end],
            .code = rest[code_start..code_end],
            .line_number = blocks.line_number +
                @as(u32, @intCast(std.mem.count(u8, rest[0..code_start], "\n"))),
        };
        const after = close + 1 + fence.len;
        blocks.line_number += @intCast(std.mem.count(u8, rest[0..after], "\n"));
        blocks.rest = rest[after..];
        assert(block.code.len == 0 or block.code[block.code.len - 1] == '\n');
        return block;
    }
};

/// `text` with each run of spaces made one space.
fn spaces_one(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var one = std.ArrayList(u8).init(arena);
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    while (words.next()) |word| {
        if (one.items.len > 0) try one.append(' ');
        try one.appendSlice(word);
    }
    assert(one.items.len <= text.len);
    return one.items;
}

/// `code` without the lines that hold `output_again`.
fn again_left_out(arena: std.mem.Allocator, code: []const u8) ![]const u8 {
    var kept = std.ArrayList(u8).init(arena);
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, output_again) != null) continue;
        try kept.appendSlice(line);
        if (lines.index != null) try kept.append('\n');
    }
    assert(kept.items.len <= code.len);
    return kept.items;
}

/// What a page shows `check` printing is what a test holds it to print:
/// each block of `output` in one of `outputs`, each line of a block of
/// `audit` a line of `audit` (the shop's list). On a page about `check`
/// a block of no language is commands.
fn outputs_check(
    arena: std.mem.Allocator,
    path: []const u8,
    text: []const u8,
    outputs: []const []const u8,
    audit: []const u8,
) !void {
    assert(outputs.len > 0);
    assert(audit.len > 0);
    var audit_lines = std.StringHashMap(void).init(arena);
    var lines_all = std.mem.splitScalar(u8, audit, '\n');
    while (lines_all.next()) |line| try audit_lines.put(try spaces_one(arena, line), {});

    var blocks: BlockIterator = .{ .rest = text };
    while (blocks.next()) |block| {
        if (std.mem.eql(u8, block.language, "output")) {
            const shown = try again_left_out(arena, block.code);
            const held = for (outputs) |output| {
                if (shown.len > 0 and std.mem.indexOf(u8, output, shown) != null) break true;
            } else false;
            if (held) continue;
            const unheld = for (outputs_unheld, 0..) |entry, index| {
                if (!std.mem.eql(u8, entry.path, path)) continue;
                if (!std.mem.startsWith(u8, block.code, entry.first)) continue;
                outputs_unheld_met[index] += 1;
                break true;
            } else false;
            if (!unheld) fail(path, block.line_number, "no test compares this with what " ++
                "`check` prints (`output_files`, src/docs_check.zig): take it from one of " ++
                "those files, whole lines, or have a test hold it", .{});
        } else if (std.mem.eql(u8, block.language, "audit")) {
            var lines = std.mem.tokenizeScalar(u8, block.code, '\n');
            var line_number = block.line_number;
            while (lines.next()) |line| : (line_number += 1) {
                if (audit_lines.contains(try spaces_one(arena, line))) continue;
                fail(path, line_number, "this is no line of {s}: take one from it", .{audit_file});
            }
        } else if (block.language.len == 0 and std.mem.startsWith(u8, path, testing_prefix)) {
            var lines = std.mem.tokenizeScalar(u8, block.code, '\n');
            var line_number = block.line_number;
            while (lines.next()) |line| : (line_number += 1) {
                const command = for (commands) |command| {
                    if (std.mem.startsWith(u8, line, command)) break true;
                } else false;
                if (!command) fail(path, line_number, "a block of no language is commands " ++
                    "here (`commands`, src/docs_check.zig). What `check` prints is a block " ++
                    "of `output`, which a test holds; a line of audit.txt one of `audit`", .{});
            }
        }
    }
}

/// How many words `wc -w` counts.
fn words_count(text: []const u8) u32 {
    var count: u32 = 0;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |_| count += 1;
    return count;
}

fn words_check(path: []const u8, text: []const u8) void {
    assert(std.mem.startsWith(u8, path, guide_root ++ "/"));
    const budget: u32 = for (word_budgets) |entry| {
        if (std.mem.eql(u8, entry.path, path)) break entry.words;
    } else if (std.mem.startsWith(u8, path, testing_prefix)) words_max else return;
    const count = words_count(text);
    if (count > budget) fail(path, 1, "{d} words, and this page has at most {d} " ++
        "(`word_budgets`, src/docs_check.zig): cut what the tool says itself, or divide " ++
        "the page", .{ count, budget });
}

/// How far the words `start.md` gives for a page may be from the page's:
/// it is there to choose by, and a small edit need not change two files.
const start_words_off_max = 100;

/// What `start.md` says of a page's length: the number after its name in
/// backticks, "`rules.md` 1,100". A page named with none is not `sized`.
const StartMention = struct { named: bool = false, words: ?u32 = null };

fn start_mention(text: []const u8, name: []const u8) StartMention {
    assert(name.len > 0);
    var mention: StartMention = .{};
    var rest = text;
    while (std.mem.indexOf(u8, rest, name)) |at| {
        const before = if (at == 0) ' ' else rest[at - 1];
        rest = rest[at + name.len ..];
        if (before != '`' or !std.mem.startsWith(u8, rest, "`")) continue;
        mention.named = true;
        if (!std.mem.startsWith(u8, rest, "` ")) continue;
        var words: ?u32 = null;
        for (rest["` ".len..]) |char| {
            if (std.ascii.isDigit(char)) {
                words = (words orelse 0) *| 10 +| (char - '0');
            } else if (char != ',') break;
        }
        mention.words = mention.words orelse words;
    }
    return mention;
}

/// `start.md` names a page of the guide, and says how long it is: one that
/// it does not name is a page nobody finds. A page written from the code
/// is searched and not read, and has no length to say (`count` is null).
fn start_check(text: []const u8, name: []const u8, count: ?u32) void {
    const mention = start_mention(text, name);
    if (!mention.named) return fail(start_page, 1, "it does not name `{s}`: add the page to " ++
        "its last table, with the moment to open it", .{name});
    const words = count orelse return;
    const said = mention.words orelse return fail(start_page, 1, "it does not say how many " ++
        "words `{s}` has: write {d} after the name", .{ name, words });
    const off = if (said > words) said - words else words - said;
    if (off > start_words_off_max) fail(start_page, 1, "it says {d} words of `{s}`, which " ++
        "has {d}", .{ said, name, words });
}

/// The table of every step, in `docs/guide/testing.md`: the rows of the
/// tables under `steps_heading`, whose first cell is what a person
/// writes, in backticks.
const steps_page = "docs/guide/testing.md";
const steps_heading = "## Every step";

/// What stands under a step so that it is a whole one, tried in turn: a
/// row of the table shows the step's own line.
const step_expectations = [_][]const u8{
    "",
    "    -> an_action ok\n",
    "    -> ok\n",
    "    -> 1\n",
};

/// The steps an expectation is tried under, and what else stands there.
const expectation_hosts = [_][]const u8{
    "ann GET /\n{s}",
    "ann GET /\n    -> an_action ok\n{s}",
    "expect SELECT 1\n{s}",
    "pay $order ends paid\n{s}",
    "pay $order ends paid\n{s}    -> ok\n",
    "pay $order ends threw\n{s}",
    "pay $order ends threw\n{s}    -> an_action ok\n",
};

/// Whether the parser of tests takes `text` with nothing to say of it.
fn test_parses(arena: std.mem.Allocator, text: []const u8) !bool {
    var refusals: check_refusal.Refusals = .{};
    const read = try check_steps.parse(arena, text, &refusals);
    assert((read == null) == (refusals.total > 0));
    return read != null;
}

/// The first cell of a table's row when it is one piece of code, and the
/// row.
fn row_example(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "| `")) return null;
    const start = "| `".len;
    const end = std.mem.indexOfPos(u8, line, start, "` |") orelse return null;
    if (std.mem.indexOfScalar(u8, line[start..end], '`') != null) return null;
    return line[start..end];
}

fn word_in(text: []const u8, word: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, text, " `|:,.\n");
    while (words.next()) |other| {
        if (std.mem.eql(u8, other, word)) return true;
    }
    return false;
}

/// The table is the format: each row's example is taken by the parser, as
/// a step or under one, and every word the parser keeps for itself and
/// every method it takes is in a row. `they` is a list's word, and is in a
/// block of the page, which is a list a test plays (`code_check`).
fn steps_table_check(arena: std.mem.Allocator, text: []const u8) !void {
    const at = std.mem.indexOf(u8, text, "\n" ++ steps_heading ++ "\n") orelse
        return fail(steps_page, 1, "no section `{s}`: the table of every step is held to " ++
            "the parser under that heading (src/docs_check.zig)", .{steps_heading});
    const section_start = at + 1 + steps_heading.len;
    const section_end = std.mem.indexOfPos(u8, text, section_start, "\n## ") orelse text.len;
    const section = text[section_start..section_end];
    var line_number: u32 = @intCast(std.mem.count(u8, text[0..section_start], "\n"));

    var rows: u32 = 0;
    var lines = std.mem.splitScalar(u8, section, '\n');
    while (lines.next()) |line| : (line_number += 1) {
        const example_text = row_example(line) orelse continue;
        rows += 1;
        var taken = false;
        if (std.mem.startsWith(u8, example_text, "test:")) {
            taken = try test_parses(arena, try std.mem.concat(arena, u8, &.{
                example_text, "\nafter 1s\n",
            }));
        } else if (example_text[0] != ' ' and !std.mem.startsWith(u8, example_text, "->") and
            !word_first(example_text, &.{ "shows", "hides", "given" }))
        {
            for (step_expectations) |under| {
                taken = taken or try test_parses(arena, try std.mem.concat(arena, u8, &.{
                    "test: a\n", example_text, "\n", under,
                }));
            }
        } else {
            const expectation = try std.mem.concat(arena, u8, &.{ "    ", example_text, "\n" });
            inline for (expectation_hosts) |host| {
                const steps = try std.fmt.allocPrint(arena, host, .{expectation});
                taken = taken or try test_parses(arena, try std.mem.concat(arena, u8, &.{
                    "test: a\n", steps,
                }));
            }
        }
        if (!taken) fail(steps_page, line_number, "`{s}`: the parser of tests does not take " ++
            "this, as a step or under one (src/check_steps.zig)", .{example_text});
    }
    if (rows == 0) return fail(steps_page, line_number, "the table of every step has no row", .{});

    for (check_steps.words_reserved) |word| {
        if (std.mem.eql(u8, word, check_steps.they)) {
            if (std.mem.indexOf(u8, text, "\n" ++ check_steps.they ++ " ") != null) continue;
        } else {
            var found = false;
            var rows_all = std.mem.splitScalar(u8, section, '\n');
            while (rows_all.next()) |line| {
                const example_text = row_example(line) orelse continue;
                found = found or word_in(example_text, word);
            }
            if (found) continue;
            if (try word_elsewhere(arena, word)) continue;
        }
        fail(steps_page, line_number, "the table of every step has no row for `{s}`, a word " ++
            "of the format (`words_reserved`, src/check_steps.zig)", .{word});
    }
    for (std.enums.values(http.Method)) |method| {
        const name = check_steps.method_text(method);
        const request = try std.fmt.allocPrint(arena, "test: a\nann {s} /\n    -> a ok\n", .{
            name,
        });
        // A method the parser does not take needs no row.
        if (!try test_parses(arena, request)) continue;
        if (word_in(section, name)) continue;
        fail(steps_page, line_number, "the table of every step does not name `{s}`, a method " ++
            "a step may send", .{name});
    }
}

/// Words of the format whose steps have a page of their own, and one
/// row in the table that leads there. The page named has the word.
const words_elsewhere = [_]struct { word: []const u8, path: []const u8 }{
    .{ .word = "clicks", .path = "docs/guide/testing-pages.md" },
    .{ .word = "types", .path = "docs/guide/testing-pages.md" },
    .{ .word = "sees", .path = "docs/guide/testing-pages.md" },
    .{ .word = "nothing", .path = "docs/guide/testing-pages.md" },
    .{ .word = "from", .path = "docs/guide/testing-kept-rows.md" },
};

fn word_elsewhere(arena: std.mem.Allocator, word: []const u8) !bool {
    for (words_elsewhere) |other| {
        if (!std.mem.eql(u8, other.word, word)) continue;
        const page = try std.fs.cwd().readFileAlloc(arena, other.path, 1024 * 1024);
        if (word_in(page, word)) return true;
        fail(other.path, 1, "the page does not have `{s}`, a word of the format that the " ++
            "table of every step leaves to it (`words_elsewhere`, src/docs_check.zig)", .{word});
        return true;
    }
    return false;
}

fn word_first(text: []const u8, words: []const []const u8) bool {
    var all = std.mem.tokenizeScalar(u8, text, ' ');
    const first = all.next() orelse return false;
    for (words) |word| {
        if (std.mem.eql(u8, first, word)) return true;
    }
    return false;
}

/// `code` with two spaces before each line that has text.
fn indented(arena: std.mem.Allocator, code: []const u8) ![]const u8 {
    var text = std.ArrayList(u8).init(arena);
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        if (line.len > 0) try text.appendSlice("  ");
        try text.appendSlice(line);
        if (lines.index != null) try text.append('\n');
    }
    assert(text.items.len >= code.len);
    return text.items;
}

/// The types a recipe's page leaves out, to be read in a minute. The app
/// has them: the SDK's types for a phase's parameters, and what the
/// compiler asks for beside them. Nothing else may differ.
const recipe_types = [_][]const u8{
    ": RouteRequest",
    ": PrefetchContext",
    ": PrefetchDb",
    ": HandleContext",
    ": WriteDb",
    ": RenderContext",
    ": Page",
    ": WorkerContext",
    ": Record<string, string>",
    ": Booking",
    ": number",
    ": any",
};

fn types_removed(arena: std.mem.Allocator, file: []const u8) ![]const u8 {
    var text = file;
    for (recipe_types) |name| {
        assert(std.mem.startsWith(u8, name, ": "));
        text = try std.mem.replaceOwned(u8, arena, text, name, "");
    }
    assert(text.len <= file.len);
    return text;
}

/// A page of `recipes_root` is in `recipes`, and its code in its app.
fn recipe_check(arena: std.mem.Allocator, path: []const u8, text: []const u8) !void {
    assert(std.mem.startsWith(u8, path, recipes_root));
    const recipe = for (recipes) |recipe| {
        if (std.mem.eql(u8, recipe.page, path[recipes_root.len..])) break recipe;
    } else return fail(path, 1, "this recipe's app is not named in `recipes`, " ++
        "src/docs_check.zig", .{});

    var app = try std.fs.cwd().openDir(recipe.app, .{ .iterate = true });
    defer app.close();

    var files = std.ArrayList([]const u8).init(arena);
    var walker = try app.walk(arena);
    while (try walker.next()) |entry| {
        if (entry.kind != .file) continue;
        const read = for ([_][]const u8{ ".sql", ".ts", ".test" }) |extension| {
            if (std.mem.endsWith(u8, entry.basename, extension)) break true;
        } else false;
        if (!read) continue;
        const file = try app.readFileAlloc(arena, entry.path, 1024 * 1024);
        try files.append(try types_removed(arena, file));
    }
    assert(files.items.len > 1);
    try code_check(arena, path, text, files.items);
}

fn generated_page(path: []const u8) bool {
    for (generated) |other| {
        if (std.mem.eql(u8, other, path)) return true;
    }
    return false;
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn main() !void {
    var arena_instance = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    var paths = std.ArrayList([]const u8).init(arena);
    for (roots) |root| {
        var directory = try std.fs.cwd().openDir(root, .{ .iterate = true });
        defer directory.close();

        var walker = try directory.walk(arena);
        while (try walker.next()) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.path, ".md")) continue;
            const path = try std.fs.path.join(arena, &.{ root, entry.path });
            if (std.mem.eql(u8, root, guide_root)) {
                const text = try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024);
                try guide_check(arena, path, text);
            }
            if (!generated_page(path)) try paths.append(path);
        }
    }
    std.mem.sort([]const u8, paths.items, {}, less_than);
    // The chapters and the guide are there: a check that read nothing
    // has checked nothing.
    assert(paths.items.len >= roots.len);
    // Every generated page is where this says it is.
    for (generated) |path| try std.fs.cwd().access(path, .{});

    var recipes_read: u32 = 0;
    for (paths.items) |path| {
        const text = try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024);
        page_check(path, text);
        if (std.mem.eql(u8, path, causes_page)) causes_check(text);
        if (std.mem.startsWith(u8, path, recipes_root)) {
            recipes_read += 1;
            try recipe_check(arena, path, text);
        }
    }
    for (agents_paths) |path| {
        page_check(path, try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024));
    }
    try agents_check(arena);

    // Every page read is in the list once, or was said not to be.
    if (errors_count == 0) assert(recipes_read == recipes.len);

    var files: [code_files.len][]const u8 = undefined;
    for (code_files, &files) |path, *file| {
        file.* = try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024);
    }
    for (code_pages) |path| {
        const text = try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024);
        try code_check(arena, path, text, &files);
    }

    var outputs: [output_files.len][]const u8 = undefined;
    for (output_files, &outputs) |path, *output| {
        output.* = try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024);
    }
    const audit = try std.fs.cwd().readFileAlloc(arena, audit_file, 1024 * 1024);
    for (paths.items) |path| {
        if (!std.mem.startsWith(u8, path, testing_prefix)) continue;
        // Every page about `check` is one whose outputs are read.
        const read = for (output_pages) |other| {
            if (std.mem.eql(u8, other, path)) break true;
        } else false;
        if (!read) fail(path, 1, "a page about `check` that `output_pages` does not name " ++
            "(src/docs_check.zig)", .{});
    }
    const start = try std.fs.cwd().readFileAlloc(arena, start_page, 1024 * 1024);
    for (paths.items) |path| {
        if (!std.mem.startsWith(u8, path, guide_root ++ "/")) continue;
        const text = try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024);
        words_check(path, text);
        if (std.mem.eql(u8, path, start_page)) continue;
        start_check(start, path[guide_root.len + 1 ..], words_count(text));
    }
    for (generated) |path| start_check(start, path[guide_root.len + 1 ..], null);
    for (output_pages) |path| {
        const text = try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024);
        try outputs_check(arena, path, text, &outputs, audit);
    }
    try steps_table_check(arena, try std.fs.cwd().readFileAlloc(arena, steps_page, 1024 * 1024));

    const stderr = std.io.getStdErr().writer();
    for (flags_foreign, flags_foreign_met) |foreign, met| {
        if (met > 0) continue;
        errors_count += 1;
        try stderr.print("src/docs_check.zig: error: `flags_foreign` names {s} ({s}), which " ++
            "no page names any more: remove it\n", .{ foreign.flag, foreign.whose });
    }
    for (excused, excused_met) |entry, met| {
        if (met > 0) continue;
        errors_count += 1;
        try stderr.print("src/docs_check.zig: error: `excused` names \"{s}\" in {s}, which " ++
            "that page does not say any more: remove it\n", .{ entry.text, entry.path });
    }
    for (outputs_unheld, outputs_unheld_met) |entry, met| {
        if (met > 0) continue;
        errors_count += 1;
        try stderr.print("src/docs_check.zig: error: `outputs_unheld` names a block of {s}, " ++
            "which that page does not show any more: remove it\n", .{entry.path});
    }
    if (errors_count > 0) {
        try stderr.print("{d} error(s) in {d} pages read\n", .{ errors_count, paths.items.len });
        std.process.exit(1);
    }
}

test "docs_check: what AGENTS.md may name" {
    const known = [_][]const u8{
        "`workers.md`", "`framework/guide/workers.md`", "`kissly check`",
        "`check`",      "`kissly replay <reference>`",  "`LIMIT`",
    };
    for (known) |span| try std.testing.expect(agents_known(span));
    const unknown = [_][]const u8{
        "`worker.md`", "`framework/guide/worker.md`", "`kissly chek`",
        "`kissly `",   "`check this`",                "`NOT SEEN`",
    };
    for (unknown) |span| try std.testing.expect(!agents_known(span));
}

fn mentions_expect(line: []const u8, expected: []const []const u8) !void {
    var mentions: MentionIterator = .{ .line = line };
    for (expected) |text| try std.testing.expectEqualStrings(text, mentions.next().?.text);
    try std.testing.expect(mentions.next() == null);
}

test "docs_check: the numbers with a unit in a line" {
    try mentions_expect(
        "up to 4,096 bytes, 5 seconds or a 16-byte id; 256KB, 1.5 seconds, 10 s",
        &.{ "4,096 bytes", "5 seconds", "16-byte", "256KB", "1.5 seconds", "10 s" },
    );
    // A directive's value, a version, an identifier, a count.
    try mentions_expect("// timeout 30s, every 5m; v1.2, sha256, ?1, 16 queries", &.{});
    try mentions_expect("64 characters' worth of UTF-8 bytes", &.{});
}

test "docs_check: a block of code is in a file, or is said not to be" {
    var arena_instance = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    const files = [_][]const u8{"first\nsecond {\n  a;\n\n    b;\n}\n"};
    const page = "Text.\n\n```\na command\n```\n\n```ts\n{s}\n```\n";
    // Passes with nothing said: a failure would be printed and counted.
    const before = errors_count;
    // As the file has it, and from the margin of the page.
    try code_check(arena, "page.md", try std.fmt.allocPrint(arena, page, .{"  a;"}), &files);
    try code_check(arena, "page.md", try std.fmt.allocPrint(arena, page, .{"a;\n\n  b;"}), &files);
    try std.testing.expectEqual(before, errors_count);

    try std.testing.expectEqualStrings("  a;\n\n    b;\n", try indented(arena, "a;\n\n  b;\n"));
}

test "docs_check: a mention is a limit's value or it is not" {
    const cases = [_]struct { []const u8, bool }{
        .{ "4,096 bytes", true },
        .{ "4 KB", true },
        .{ "64 KB", true }, // 65,535 bytes, rounded.
        .{ "256 KiB", true },
        .{ "5 seconds", true },
        .{ "10 minutes", true },
        .{ "24 hours", true },
        .{ "30 days", true },
        .{ "500 ms", true },
        .{ "6 seconds", false },
        .{ "1.5 seconds", false },
        .{ "3 KB", false },
        .{ "4,097 bytes", false },
    };
    for (cases) |case| {
        var mentions: MentionIterator = .{ .line = case[0] };
        try std.testing.expectEqual(case[1], limit_exists(mentions.next().?));
    }
}

/// How many errors a check of `page` adds.
fn outputs_errors(arena: std.mem.Allocator, path: []const u8, page: []const u8) !u32 {
    const before = errors_count;
    const outputs = [_][]const u8{ "1 test passed\n", "failed: a\n  = page: b\n\n1 of 1 failed\n" };
    try outputs_check(arena, path, page, &outputs, "rule     buy ok  src/buy.ts     NOT REACHED\n");
    return errors_count - before;
}

test "docs_check: what a page shows `check` printing is what a test holds" {
    var arena_instance = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    const page = "docs/guide/testing.md";
    const cases = [_]struct { u32, []const u8 }{
        .{ 0, "```output\n1 test passed\n```\n" },
        // Whole lines of a file, the line that runs a call again apart.
        .{ 0, "A.\n\n```output\nfailed: a\n  = page: b\n  = again: kissly replay 1f\n```\n" },
        .{ 1, "```output\n2 tests passed\n```\n" },
        .{ 1, "```output\n1 test\n```\n" },
        .{ 1, "```output\n```\n" },
        // A line of the list, however it is padded; and one that is none.
        .{ 0, "```audit\nrule  buy ok  src/buy.ts  NOT REACHED\n```\n" },
        .{ 1, "```audit\nrule  buy ok  src/buy.ts  reached by a.test\n```\n" },
        // With no language: commands, and nothing printed.
        .{ 0, "```\nkissly check\ngrep \"NOT REACHED\" audit.txt\n```\n" },
        .{ 1, "```\n1 test passed\n```\n" },
        .{ 0, "```test\ntest: a\n```\n\n```ts\nconst a = 1;\n```\n" },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[0], try outputs_errors(arena, page, case[1]));
    }
    // Only the pages about `check` are held to commands.
    const other = "docs/guide/your-first-app.md";
    try std.testing.expectEqual(0, try outputs_errors(arena, other, "```\n1 test passed\n```\n"));
    try std.testing.expectEqual(1, try outputs_errors(arena, other, "```output\n2 tests\n```\n"));
}

test "docs_check: the first page names every other, and its length" {
    const text = "| Write a rule | `rules.md` 1,100 |\n| Search | `errors.md`, `old-rules.md` |\n";
    const cases = [_]struct { u32, []const u8, ?u32 }{
        .{ 0, "rules.md", 1100 },
        .{ 0, "rules.md", 1000 },
        .{ 0, "rules.md", 1200 },
        .{ 1, "rules.md", 999 },
        .{ 1, "rules.md", 1201 },
        // One that is searched has no length, and one that is read has.
        .{ 0, "errors.md", null },
        .{ 1, "errors.md", 300 },
        // The end of another's name is not its name.
        .{ 1, "les.md", null },
        .{ 1, "new.md", 300 },
    };
    for (cases) |case| {
        const before = errors_count;
        start_check(text, case[1], case[2]);
        try std.testing.expectEqual(before + case[0], errors_count);
    }
}

test "docs_check: a page about `check` is counted as `wc -w` counts" {
    try std.testing.expectEqual(0, words_count(""));
    try std.testing.expectEqual(7, words_count("# One\n\n| `a b` |\n\ttwo\n"));

    const before = errors_count;
    const word = "word ";
    words_check("docs/guide/testing-check.md", word ** 1010);
    words_check("docs/guide/testing-pages.md", word ** words_max);
    words_check("docs/guide/testing-new.md", word ** words_max);
    words_check(start_page, word ** 1200);
    // Another page has no budget yet.
    words_check("docs/guide/assets.md", word ** (words_max + 1));
    try std.testing.expectEqual(before, errors_count);
    words_check("docs/guide/testing-check.md", word ** 1011);
    words_check("docs/guide/testing-pages.md", word ** (words_max + 1));
    words_check("docs/guide/testing-new.md", word ** (words_max + 1));
    words_check(start_page, word ** 1201);
    try std.testing.expectEqual(before + 4, errors_count);
}

const steps_table_test =
    \\# A page
    \\
    \\## Every step
    \\
    \\| You write | It does |
    \\|---|---|
    \\| `test: a rule` | The first line |
    \\| `ann GET /orders/$order` | Opens a path |
    \\| `ann POST /orders {"id": "$order"}` | Sends. Also `PUT`, `DELETE` |
    \\| `ann opens /orders/$order` | Opens the page |
    \\| `expect SELECT 1` | Reads |
    \\| `let code = SELECT 1` | Keeps |
    \\| `ann plays sign_in {"email": "a@b.c"}` | Plays |
    \\| `ann packs $photo jpg 48213 private` | Adds a file |
    \\| `after 10m` | Time passes |
    \\| `at 2026-12-24 18:00` | Until then |
    \\| `pay $order ends paid {"id": "c"}` | A worker ends |
    \\
    \\| You write | Under | It expects |
    \\|---|---|---|
    \\| `-> create_order ok` | a request | The answer |
    \\| `shows "Cancelled"` | a request | The page says it |
    \\| `hides "39.98"` | a request | The page does not |
    \\| `-> Lamp, 5` | `expect` | A row |
    \\| `given {"amount": 3998}` | a worker's end | What it was told |
    \\| `-> ok` | `ends <action>` | Its status |
    \\
    \\## After
    \\
    \\```test
    \\they GET /
    \\    -> home ok
    \\```
    \\
;

test "docs_check: the table of every step is the parser's" {
    var arena_instance = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    const before = errors_count;
    try steps_table_check(arena, steps_table_test);
    try std.testing.expectEqual(before, errors_count);

    // Each is one error: a row the parser does not take, a word or a
    // method with no row, no table at all.
    for ([_][2][]const u8{
        .{ "`after 10m`", "`after 10 minutes`" },
        .{ "`at 2026-12-24 18:00`", "`at 18:00`" },
        .{ "`ann GET /orders/$order`", "`ann GET orders/$order`" },
        .{ "`shows \"Cancelled\"`", "`shows 'Cancelled'`" },
        .{ "`given {\"amount\": 3998}`", "`given 3998`" },
        .{ "`-> Lamp, 5`", "`-> Lamp, true`" },
        .{ "| `let code = SELECT 1` | Keeps |\n", "" },
        .{ "| `hides \"39.98\"` | a request | The page does not |\n", "" },
        .{ " Also `PUT`, `DELETE`", " Also `PUT`" },
        .{ "\nthey GET /", "\nann GET /" },
        .{ "## Every step", "## Steps" },
    }) |change| {
        const page = try std.mem.replaceOwned(u8, arena, steps_table_test, change[0], change[1]);
        try std.testing.expect(!std.mem.eql(u8, page, steps_table_test));
        const errors = errors_count;
        try steps_table_check(arena, page);
        try std.testing.expectEqual(errors + 1, errors_count);
    }
}
