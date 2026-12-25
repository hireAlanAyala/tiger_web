//! The throughput of the working tree against the last commit measured,
//! on this machine: `zig build scripts -- compare [--base=<commit>]`.
//!
//! Why by hand and here: the same code measured 3,000 to 24,000
//! requests a second on CI's machines, so no threshold there means
//! anything. On one quiet machine two versions run in turn differ by
//! what the code does (docs/internal/decision-bounded-work.md).
//!
//! What it does:
//!
//! 1. Builds the TypeScript example's server for production at the base
//!    commit, in a git worktree under .zig-cache/compare/, and in the
//!    working tree.
//! 2. Runs the base against the base. A machine on which those two
//!    differ by more than 3% gives no verdict, and neither does one
//!    whose cores are at work for others.
//! 3. Runs base and head in turn, five times each, and compares the
//!    medians: under 0.93 of the base fails, under 0.97 is a warning.
//! 4. A pass of a clean tree appends a line to
//!    docs/internal/throughput-log.md, whose last line names the next
//!    base. The base is the last commit measured and not the parent, so
//!    that five losses of 3% do not pass one by one. Committed on main
//!    only: a branch's commits are not in main's history once squashed.
//!
//! A run is a server of its own with a database of its own, one product,
//! and its page asked for by 64 connections through the real sidecar.
//! The page is a read over one trip: writes, workers, streams and two
//! trips are not measured. It stops the processes it started, by their
//! ids, and no others: it refuses to start beside a server it did not.
//!
//! It exits 0 when the head passed, 1 when it is slower, 2 when there is
//! no verdict. (`zig build` exits 1 for both of the last; the words say
//! which. zig-out/bin/tiger-scripts gives the code.)

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const log = std.log;

const stdx = @import("stdx");
const paths = @import("../framework/testing/paths.zig");
const Shell = @import("../shell.zig");

pub const CLIArgs = struct {
    /// The commit to compare with; the last line of the log's when not
    /// given.
    base: ?[]const u8 = null,
};

const log_path = "docs/internal/throughput-log.md";
/// From the root of either checkout.
const example = "./examples/ecommerce-ts";

/// The least of the base's throughput the head may have. The same code
/// has measured 85 to 92 thousand, about 4% either side of its middle;
/// medians of five of it do not differ by 7%.
const ratio_fail = 0.93;
const ratio_warn = 0.97;
/// How far apart two measurements of the base may be.
const noise_max = 0.03;

const pairs = 5;
const connections = 64;
/// About four seconds of load, after one of warming up. At 60,000
/// requests a run was 0.7 s.
const requests = 360_000;
const requests_warm = requests / 4;

/// The server, the sidecar that answers requests, and the load, on
/// cores of their own: 0, 2 and 4 to 15 of the owner's machine are
/// threads of its fast cores, and 1 and 3 are left idle because they
/// share a core with 0 and 2.
const core_server = "0";
const core_sidecar = "2";
const cores_load = "4-15";
const cores_min = 16;

/// How much of the time those cores may be at work for others when a run
/// starts: the server's, the sidecar's, and the load's together. A second
/// load that is steady slows the base and the head alike, so the base
/// against itself does not show it: with a loop on cores 0 and 2 it was
/// 1.003, at 62 thousand requests a second in place of 104. A desktop at
/// rest is under a tenth.
const busy_max = 0.25;
const busy_sample_ms = 500;
/// Ten seconds of waiting for the cores.
const busy_samples_max = 20;

const product_id = "000000000000000000000000000003e9";
const product_body = "{\"id\":\"" ++ product_id ++ "\",\"name\":\"Product 1\"," ++
    "\"description\":\"Bench product\",\"price_cents\":999,\"inventory\":100}";

/// The example's start hook (`.tigerweb`), its request process on a core
/// of its own.
const sidecar_script = "S=\"node --import tsx " ++
    "node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts $SHM $SOCK\"; " ++
    "if [ \"$TIGERWEB_ROLE\" = worker ]; then exec $S; " ++
    "else exec taskset -c " ++ core_sidecar ++ " $S; fi";

const Verdict = enum(u8) { pass = 0, slower = 1, none = 2 };

pub fn main(shell: *Shell, gpa: std.mem.Allocator, cli_args: CLIArgs) !void {
    _ = gpa;
    // A build or a run that failed says nothing of the head's speed.
    const verdict = compare(shell, cli_args) catch |err| verdict: {
        log.err("compare: {s}", .{@errorName(err)});
        break :verdict .none;
    };
    if (verdict == .none) shell.echo("compare: no verdict", .{});
    if (verdict != .pass) std.process.exit(@intFromEnum(verdict));
}

fn compare(shell: *Shell, cli_args: CLIArgs) !Verdict {
    if (builtin.os.tag != .linux) return error.LinuxOnly;
    if (try std.Thread.getCpuCount() < cores_min) return error.TooFewCores;
    shell.exec("which hey taskset curl", .{}) catch return error.ToolMissing;

    const base = try base_commit(shell, cli_args.base);
    const head = try shell.exec_stdout("git rev-parse HEAD", .{});
    const head_clean = (try shell.exec_stdout("git status --porcelain", .{})).len == 0;
    shell.echo("compare: base {s}, head {s}{s}", .{
        base[0..commit_digits],
        head[0..commit_digits],
        if (head_clean) "" else " and what is not committed",
    });

    const root = try shell.project_root.realpathAlloc(shell.arena.allocator(), ".");
    const base_dir = try shell.fmt("{s}/.zig-cache/compare/{s}", .{ root, base });
    try base_checkout(shell, base_dir, base);
    try example_build(shell, base_dir);
    try example_build(shell, root);

    // The sidecars of a server that was killed become this process's
    // children, so that it can stop them (`children_stop`).
    _ = try std.posix.prctl(.SET_CHILD_SUBREAPER, .{1});
    try strangers_refuse(shell);

    const noise_first = try measure(shell, "base", base_dir);
    const noise_second = try measure(shell, "base", base_dir);
    const noise = ratio(noise_first, noise_second);
    shell.echo("base against base: {d:.3}", .{noise});
    if (@abs(noise - 1.0) > noise_max) {
        shell.echo("the same server twice differs by more than {d}%: this machine is " ++
            "too busy to compare on", .{noise_max * 100});
        return .none;
    }

    var base_runs: [pairs]u32 = undefined;
    var head_runs: [pairs]u32 = undefined;
    for (&base_runs, &head_runs) |*base_run, *head_run| {
        base_run.* = try measure(shell, "base", base_dir);
        head_run.* = try measure(shell, "head", root);
    }
    const entry: Entry = .{
        .base = base[0..commit_digits],
        .head = head[0..commit_digits],
        .base_median = median(base_runs),
        .head_median = median(head_runs),
    };
    shell.echo("medians: base {d}, head {d}, ratio {d:.3}", .{
        entry.base_median,
        entry.head_median,
        ratio(entry.base_median, entry.head_median),
    });
    return conclude(shell, entry, head_clean);
}

fn conclude(shell: *Shell, entry: Entry, head_clean: bool) !Verdict {
    const verdict = verdict_of(entry);
    if (verdict == .slower) {
        shell.echo("slower: under {d:.2} of the base", .{ratio_fail});
        return verdict;
    }
    assert(verdict == .pass);
    if (ratio(entry.base_median, entry.head_median) < ratio_warn) {
        shell.echo("warning: under {d:.2} of the base", .{ratio_warn});
    }
    if (head_clean) {
        const file = try shell.project_root.openFile(log_path, .{ .mode = .write_only });
        defer file.close();

        try file.seekFromEnd(0);
        const now = stdx.InstantUnix.now().date_time();
        try file.writer().print("| {d:0>4}-{d:0>2}-{d:0>2} | {s} | {s} | {d} | {d} | {d:.3} |\n", .{
            now.year,          now.month,                                   now.day,
            entry.base,        entry.head,                                  entry.base_median,
            entry.head_median, ratio(entry.base_median, entry.head_median),
        });
        shell.echo("passed: a line added to {s}, to be committed on main only", .{log_path});
    } else {
        shell.echo("passed; not logged: the head is not a commit", .{});
    }
    return verdict;
}

// ---------------------------------------------------------------------
// The log and the arithmetic.
// ---------------------------------------------------------------------

const commit_digits = 12;

const Entry = struct {
    base: []const u8,
    head: []const u8,
    base_median: u32,
    head_median: u32,
};

/// The head's requests a second for each of the base's.
fn ratio(base: u32, head: u32) f64 {
    assert(base > 0);
    return @as(f64, @floatFromInt(head)) / @as(f64, @floatFromInt(base));
}

fn verdict_of(entry: Entry) Verdict {
    return if (ratio(entry.base_median, entry.head_median) < ratio_fail) .slower else .pass;
}

fn median(runs: [pairs]u32) u32 {
    comptime assert(pairs % 2 == 1);
    var sorted = runs;
    std.mem.sort(u32, &sorted, {}, std.sort.asc(u32));
    return sorted[pairs / 2];
}

/// The commit of the log's last line: its head. Null when nothing was
/// measured yet.
fn log_head_last(text: []const u8) ?[]const u8 {
    const row = std.mem.trimRight(u8, text, "\n");
    const line = row[if (std.mem.lastIndexOfScalar(u8, row, '\n')) |index| index + 1 else 0..];
    // "", date, base, head, ...
    var columns = std.mem.splitScalar(u8, line, '|');
    for (0..3) |_| _ = columns.next() orelse return null;
    const head = std.mem.trim(u8, columns.next() orelse return null, " ");
    if (head.len != commit_digits) return null;
    for (head) |digit| if (!std.ascii.isHex(digit)) return null;
    return head;
}

fn base_commit(shell: *Shell, requested: ?[]const u8) ![]const u8 {
    const text = try shell.project_root.readFileAlloc(shell.arena.allocator(), log_path, stdx.MiB);
    const name = requested orelse log_head_last(text) orelse {
        shell.echo("{s} has no line yet: name the commit to compare with, --base=<commit>", .{
            log_path,
        });
        return error.BaseUnknown;
    };
    return shell.exec_stdout("git rev-parse --verify {name}^{commit}", .{
        .name = name,
        .commit = "{commit}",
    }) catch {
        shell.echo("{s} is no commit of this repository: name one, --base=<commit>", .{name});
        return error.BaseUnknown;
    };
}

// ---------------------------------------------------------------------
// The two builds.
// ---------------------------------------------------------------------

/// The base's files, as a worktree of this repository, with this
/// checkout's compiler. Kept for the next comparison; the gates empty
/// .zig-cache when it is over its bound, and git is told so here.
fn base_checkout(shell: *Shell, dir: []const u8, commit: []const u8) !void {
    try shell.exec("git worktree prune", .{});
    if (!try shell.dir_exists(dir)) {
        try shell.exec("git worktree add --detach {dir} {commit}", .{
            .dir = dir,
            .commit = commit,
        });
    }
    try shell.exec("cp -a --update=none zig/. {dir}/zig/", .{ .dir = dir });
    try shell.pushd(dir);
    defer shell.popd();

    // The directory's name says which commit it is; so does git.
    const checked_out = try shell.exec_stdout("git rev-parse HEAD", .{});
    if (!std.mem.eql(u8, checked_out, commit)) return error.BaseMoved;
    if (!try shell.dir_exists(example ++ "/node_modules")) {
        try shell.pushd(example);
        defer shell.popd();

        try shell.exec("npm ci", .{});
    }
}

/// The example's server for production, as the gates' `example` builds
/// it: the CLI of this tree, then the example's own build with it.
fn example_build(shell: *Shell, dir: []const u8) !void {
    shell.echo("building {s}", .{dir});
    try shell.pushd(dir);
    defer shell.popd();

    try shell.exec("./zig/zig build cli", .{});
    try shell.exec("ln -sfn zig-out/dist/tiger-web tiger-web", .{});
    try shell.env.put("TIGERWEB_ZIG", try shell.fmt("{s}/zig/zig", .{dir}));
    try shell.env.put("TIGERWEB_CACHE", try shell.fmt("{s}/.zig-cache/tmp/tigerweb-cache", .{dir}));
    try shell.cwd.makePath(".zig-cache/tmp/tigerweb-cache");
    try shell.pushd(example);
    defer shell.popd();

    try shell.exec("npm run build", .{});
}

// ---------------------------------------------------------------------
// One run.
// ---------------------------------------------------------------------

/// Requests a second of the server built in `dir`.
fn measure(shell: *Shell, name: []const u8, dir: []const u8) !u32 {
    try shell.pushd(dir);
    defer shell.popd();

    try shell.pushd(example);
    defer shell.popd();

    try strangers_refuse(shell);
    try cores_wait(shell);
    database_remove();
    defer database_remove();

    var db_buf: [paths.path_max]u8 = undefined;
    const db = paths.temporary(&db_buf, "compare", ".db");
    // A server makes its tables as it starts, from what its build put in
    // tigerweb/schema/. One from before that (#89, 2026-12-25) is given
    // them by its own command, which is gone since.
    if (!try shell.dir_exists("tigerweb/schema")) {
        try shell.exec("tigerweb/bin/tiger-web schema --db={db} apply schema.sql", .{ .db = db });
    }

    // A key to sign cookies with: any will do.
    try shell.env.put("SECRET_KEY", "0123456789abcdef0123456789abcdef");
    try shell.env.put("COMPARE_SIDECAR", sidecar_script);
    var sock_buf: [paths.path_max]u8 = undefined;
    var log_buf: [paths.path_max]u8 = undefined;
    const server_log = paths.temporary(&log_buf, "compare", ".log");
    // `exec`: the process started is the server.
    const script = try shell.fmt("exec taskset -c {s} tigerweb/bin/tiger-web start --port=0 " ++
        "--db={s} --sidecar={s} -- sh -c \"$COMPARE_SIDECAR\" 2>{s}", .{
        core_server,
        db,
        paths.temporary(&sock_buf, "compare", ".sock"),
        server_log,
    });
    var port_buf: [6]u8 = undefined;
    var spawned = shell.spawn_server_read_port(
        &port_buf,
        "sh -c {script}",
        .{ .script = script },
    ) catch |err| {
        log.err("the server did not start: {s}", .{server_log});
        return err;
    };
    const port = try std.fmt.parseInt(u16, spawned.port, 10);
    defer paths.shared_memory_remove(port);

    const result = load(shell, port);
    // Stopped before anything else is said or done, and whatever the
    // load came to.
    try server_stop(&spawned.child);
    try strangers_refuse(shell);
    const requests_per_second = result catch |err| {
        log.err("{s}: {s}; the server's log: {s}", .{ name, @errorName(err), server_log });
        return err;
    };
    std.fs.cwd().deleteFile(server_log) catch {};
    shell.echo("{s}: {d} requests/s", .{ name, requests_per_second });
    return requests_per_second;
}

fn load(shell: *Shell, port: u16) !u32 {
    const products = try shell.fmt("http://127.0.0.1:{d}/products", .{port});
    const page = try shell.fmt("{s}/{s}", .{ products, product_id });
    // The product is there, and the sidecar writes its page. Ten seconds:
    // it is ready in one.
    for (0..100) |_| {
        _ = try shell.exec_raw("curl -s -m 1 -X POST -d {body} {url}", .{
            .body = @as([]const u8, product_body),
            .url = products,
        });
        const answer = try shell.exec_raw("curl -s -m 1 {url}", .{ .url = page });
        if (std.mem.indexOf(u8, answer.stdout, "Product 1") != null) break;
        std.time.sleep(100 * std.time.ns_per_ms);
    } else return error.ServerNotReady;

    _ = try hey(shell, page, requests_warm);
    return try hey(shell, page, requests);
}

fn hey(shell: *Shell, url: []const u8, count: u32) !u32 {
    return hey_parse(try shell.exec_stdout(
        "taskset -c {cores} hey -n {count} -c {connections} {url}",
        .{
            .cores = @as([]const u8, cores_load),
            .count = count,
            .connections = connections,
            .url = url,
        },
    ), count);
}

/// Requests a second, when every request was answered 200.
fn hey_parse(output: []const u8, count: u32) !u32 {
    _, const rate_rest = stdx.cut(output, "Requests/sec:") orelse return error.HeyOutput;
    const rate_text, _ = stdx.cut(rate_rest, "\n") orelse return error.HeyOutput;
    const rate = std.fmt.parseFloat(f64, std.mem.trim(u8, rate_text, " \t")) catch
        return error.HeyOutput;
    if (!(rate >= 1.0 and rate < 1e9)) return error.HeyOutput;

    _, const answered_rest = stdx.cut(output, "[200]") orelse return error.RequestsFailed;
    const answered_text, _ = stdx.cut(answered_rest, " responses") orelse return error.HeyOutput;
    const answered = std.fmt.parseInt(u32, std.mem.trim(u8, answered_text, " \t"), 10) catch
        return error.HeyOutput;
    // hey gives each connection the same number of requests: rounded down.
    if (answered != count - count % connections) return error.RequestsFailed;
    return @intFromFloat(rate);
}

fn database_remove() void {
    inline for (.{
        ".db",
        ".db-wal",
        ".db-shm",
        ".db.wal",
        ".db.failures",
        ".sock",
    }) |suffix| {
        var buf: [paths.path_max]u8 = undefined;
        std.fs.cwd().deleteFile(paths.temporary(&buf, "compare", suffix)) catch {};
    }
}

// ---------------------------------------------------------------------
// Processes: this one's, and nobody else's.
// ---------------------------------------------------------------------

/// Stop the server and the sidecars it started. A killed server's
/// children become this process's (`SET_CHILD_SUBREAPER`), and theirs
/// after them, so its own children are all there is to stop: a child not
/// waited for keeps its id, so no other process is ever sent the signal.
fn server_stop(server: *std.process.Child) !void {
    std.posix.kill(server.id, std.posix.SIG.KILL) catch {};
    _ = try server.wait();
    // Ten seconds; they end at once.
    for (0..1_000) |_| {
        if (try children_kill() == 0) return;
        for (0..processes_max) |_| {
            var status: u32 = 0;
            const rc = std.os.linux.waitpid(-1, &status, std.posix.W.NOHANG);
            // None has ended, or there is none.
            if (std.posix.errno(rc) != .SUCCESS or rc == 0) break;
        }
        std.time.sleep(10 * std.time.ns_per_ms);
    }
    return error.SidecarsLeft;
}

/// Far more than a server's sidecars, and the bound of the loops.
const processes_max = 1024;

fn children_kill() !u32 {
    var count: u32 = 0;
    var proc = try std.fs.openDirAbsolute("/proc", .{ .iterate = true });
    defer proc.close();

    var entries = proc.iterate();
    while (try entries.next()) |entry| {
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        var path_buf: [32]u8 = undefined;
        var stat_buf: [1024]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{d}/stat", .{pid}) catch unreachable;
        // Ended since it was listed.
        const stat = proc.readFile(path, &stat_buf) catch continue;
        if (stat_parent(stat) != std.os.linux.getpid()) continue;
        count += 1;
        assert(count <= processes_max);
        std.posix.kill(pid, std.posix.SIG.KILL) catch {};
    }
    return count;
}

/// The parent in a line of /proc/<pid>/stat: "pid (name) state parent
/// ...", where the name may hold spaces and parentheses.
fn stat_parent(stat: []const u8) ?std.posix.pid_t {
    const name_end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[name_end + 1 ..], ' ');
    _ = fields.next() orelse return null;
    return std.fmt.parseInt(std.posix.pid_t, fields.next() orelse return null, 10) catch null;
}

/// A server or a sidecar this process did not start, or one left behind,
/// takes the cores and the memory the runs are measured on. It is
/// somebody's: named, not stopped.
fn strangers_refuse(shell: *Shell) !void {
    var count: u32 = 0;
    var proc = try std.fs.openDirAbsolute("/proc", .{ .iterate = true });
    defer proc.close();

    var entries = proc.iterate();
    while (try entries.next()) |entry| {
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        var path_buf: [32]u8 = undefined;
        var command_buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{d}/cmdline", .{pid}) catch unreachable;
        const command = proc.readFile(path, &command_buf) catch continue;
        if (!command_is_server(command)) continue;
        count += 1;
        shell.echo("process {d} is a server or a sidecar", .{pid});
    }
    if (count == 0) return;
    shell.echo("nothing is measured beside another server: stop it, then compare again", .{});
    return error.OtherServerRunning;
}

/// Wait until the cores of the runs are free of others' work.
fn cores_wait(shell: *Shell) !void {
    var text_buf: [2][32 * 1024]u8 = undefined;
    for (0..busy_samples_max) |_| {
        const before = try std.fs.cwd().readFile("/proc/stat", &text_buf[0]);
        std.time.sleep(busy_sample_ms * std.time.ns_per_ms);
        const after = try std.fs.cwd().readFile("/proc/stat", &text_buf[1]);
        if (try cores_busy(before, after) <= busy_max) return;
    }
    shell.echo("the cores the runs are pinned to (0, 2, 4 to 15) are at work for others", .{});
    return error.CoresBusy;
}

/// The part of the time between two readings of /proc/stat that the
/// busiest of the three was at work: the server's core, the sidecar's,
/// the load's together.
fn cores_busy(before: []const u8, after: []const u8) !f64 {
    var busiest: f64 = 0;
    for ([_][2]u32{ .{ 0, 0 }, .{ 2, 2 }, .{ 4, 15 } }) |cores| {
        var total: u64 = 0;
        var idle: u64 = 0;
        for (cores[0]..cores[1] + 1) |core| {
            const from = try core_times(before, core);
            const to = try core_times(after, core);
            total += to.total -| from.total;
            idle += to.idle -| from.idle;
        }
        if (total == 0) return error.ProcStat;
        const busy = 1.0 - @as(f64, @floatFromInt(idle)) / @as(f64, @floatFromInt(total));
        busiest = @max(busiest, busy);
    }
    return busiest;
}

/// A core's line of /proc/stat: "cpu<N> user nice system idle iowait irq
/// softirq steal guest guest_nice", in ticks since the machine started.
/// A guest's are in the user's.
fn core_times(stat: []const u8, core: usize) !struct { total: u64, idle: u64 } {
    var name_buf: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "\ncpu{d} ", .{core}) catch unreachable;
    _, const rest = stdx.cut(stat, name) orelse return error.ProcStat;
    const line, _ = stdx.cut(rest, "\n") orelse return error.ProcStat;
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    var total: u64 = 0;
    var idle: u64 = 0;
    for (0..8) |index| {
        const text = fields.next() orelse return error.ProcStat;
        const ticks = std.fmt.parseInt(u64, text, 10) catch return error.ProcStat;
        total += ticks;
        if (index == 3 or index == 4) idle += ticks;
    }
    return .{ .total = total, .idle = idle };
}

/// Whether /proc/<pid>/cmdline (arguments, each ended by a zero) is
/// `tiger-web start`, or a sidecar of the SDK's.
fn command_is_server(command: []const u8) bool {
    var arguments = std.mem.splitScalar(u8, command, 0);
    const program = std.fs.path.basename(arguments.next().?);
    const first = arguments.next() orelse return false;
    if (std.mem.eql(u8, program, "tiger-web")) return std.mem.eql(u8, first, "start");
    if (!std.mem.eql(u8, program, "node")) return false;
    return std.mem.indexOf(u8, command, "tigerweb-sidecar.ts") != null;
}

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

test "compare: the median, the ratio and the verdict at its edges" {
    try std.testing.expectEqual(3, median(.{ 5, 1, 3, 2, 4 }));
    try std.testing.expectEqual(9, median(.{ 9, 9, 1, 9, 100 }));
    const T = struct {
        fn check(head_median: u32, want: Verdict) !void {
            try std.testing.expectEqual(want, verdict_of(.{
                .base = "",
                .head = "",
                .base_median = 100_000,
                .head_median = head_median,
            }));
        }
    };
    try T.check(100_000, .pass);
    try T.check(93_000, .pass);
    try T.check(92_999, .slower);
    try T.check(120_000, .pass);
}

test "compare: the log's last head" {
    const head =
        \\| date | base | head | base, requests/s | head, requests/s | ratio |
        \\|---|---|---|---|---|---|
        \\
    ;
    try std.testing.expectEqual(null, log_head_last(head));
    try std.testing.expectEqual(null, log_head_last(""));
    try std.testing.expectEqualStrings("bbbbbbbbbbbb", log_head_last(head ++
        \\| 2026-12-25 | 952810c5d04c | aaaaaaaaaaaa | 90000 | 91000 | 1.011 |
        \\| 2026-12-26 | aaaaaaaaaaaa | bbbbbbbbbbbb | 91000 | 91000 | 1.000 |
        \\
    ).?);
}

test "compare: hey's output" {
    const output = "Summary:\n  Total:\t0.6545 secs\n  Requests/sec:\t91624.7970\n\n" ++
        "Status code distribution:\n  [200]\t60032 responses\n";
    try std.testing.expectEqual(91_624, try hey_parse(output, 60_032));
    // Some were not answered, or not with the page.
    try std.testing.expectError(error.RequestsFailed, hey_parse(output, 90_000));
    try std.testing.expectError(error.HeyOutput, hey_parse("", 64));
    try std.testing.expectError(
        error.RequestsFailed,
        hey_parse("  Requests/sec:\t10.0\n  [500]\t64 responses\n", 64),
    );
}

test "compare: which processes are servers" {
    try std.testing.expect(command_is_server("tigerweb/bin/tiger-web\x00start\x00--port=0\x00"));
    try std.testing.expect(command_is_server(
        "node\x00--import\x00tsx\x00node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts\x00",
    ));
    try std.testing.expect(!command_is_server("tiger-web\x00build\x00handlers/\x00"));
    try std.testing.expect(!command_is_server("vim\x00src/bin/tigerweb-sidecar.ts\x00"));
    try std.testing.expect(!command_is_server(""));
    try std.testing.expectEqual(7, stat_parent("12 (a (b) c) S 7 12 12 0"));
    try std.testing.expectEqual(null, stat_parent("12"));
}

test "compare: how busy the cores are" {
    const T = struct {
        /// /proc/stat with core 0 at `busy` ticks of work and the rest
        /// idle, `total` ticks after the start.
        fn stat(buf: []u8, total: u64, busy: u64) ![]const u8 {
            var stream = std.io.fixedBufferStream(buf);
            try stream.writer().writeAll("cpu  1 2 3 4 5 6 7 8 9 10\n");
            for (0..cores_min) |core| {
                const work = if (core == 0) busy else 0;
                try stream.writer().print("cpu{d} {d} 0 0 {d} 0 0 0 0 0 0\n", .{
                    core, work, total - work,
                });
            }
            return stream.getWritten();
        }
    };
    var before_buf: [2048]u8 = undefined;
    var after_buf: [2048]u8 = undefined;
    const before = try T.stat(&before_buf, 100, 10);
    try std.testing.expectEqual(0.0, try cores_busy(before, try T.stat(&after_buf, 200, 10)));
    try std.testing.expectEqual(0.5, try cores_busy(before, try T.stat(&after_buf, 200, 60)));
    // Nothing between them, and not a /proc/stat.
    try std.testing.expectError(error.ProcStat, cores_busy(before, before));
    try std.testing.expectError(error.ProcStat, cores_busy("", ""));
}
