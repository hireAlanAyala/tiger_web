//! The record of builds (`compile_record.zig`), with the program a developer
//! has and the application that keeps it: run by `compiler_app_test.zig`, which
//! built that.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const testing = std.testing;

const BuildLock = @import("build_lock.zig").BuildLock;
const c = @import("dte/sqlite.zig").c;
const place = @import("compile_record_place.zig");
const product = @import("product.zig");
const record = @import("compile_record.zig");
const Shell = @import("shell.zig");
const tree = @import("compile_compare_tree.zig");
const working = @import("working.zig");

/// The project it is done with: small, and the application takes it.
const project_source = "examples/first-app-zig";

/// The file that is another in every build.
const edited_path = "src/list_items.zig";

/// More steps than one process has that hands one build on: each request is
/// one, and a project this small needs some ten.
const steps_max = 64;
/// How many it has at the least, or it is not killed where it matters.
const steps_min = 10;

/// `app` is the application's folder in the cache, `compiler-<id>`.
pub fn record_check(shell: *Shell, cli: []const u8, zig: []const u8, app: []const u8) !void {
    const folder = try shell.create_tmp_dir();
    defer std.fs.cwd().deleteTree(folder) catch {};

    var work = try std.fs.cwd().openDir(folder, .{ .iterate = true });
    defer work.close();

    // A cache of its own, in which the application is the one that was
    // built: no other project's builds are kept by this test.
    const name = std.fs.path.basename(app);
    assert(std.mem.startsWith(u8, name, place.app_prefix));
    const id: place.Id = name[place.app_prefix.len..][0..32].*;
    try work.makeDir("cache");
    var cache = try work.openDir("cache", .{});
    defer cache.close();

    try cache.symLink(app, name, .{ .is_directory = true });
    try shell.env.put(product.env_zig, zig);
    try shell.env.put(product.env_cache, try shell.fmt("{s}/cache", .{folder}));
    try shell.env.put(product.env_generate_only, "1");

    var session: Session = .{ .shell = shell, .cli = cli, .folder = folder, .id = id };
    try session.same_without(work, cache);
    try session.killed_at_each_step(work);
    try session.faults_kept(work);
}

const Session = struct {
    shell: *Shell,
    cli: []const u8,
    folder: []const u8,
    id: place.Id,
    /// The hash of `edited_path` in each build that was made.
    hashes: stdx.BoundedArrayType([32]u8, 2 * steps_max) = .{},

    /// A build leaves the same with the record and without, but for the
    /// record's own folder.
    fn same_without(session: *Session, work: std.fs.Dir, cache: std.fs.Dir) !void {
        const arena = session.shell.arena.allocator();
        try session.project_make(work);
        const without = try session.build();
        try work.rename("p", "without");

        try place.pointer_write(cache, session.id);
        try session.project_make(work);
        const with = try session.build();
        try testing.expectEqualStrings(without.stdout, with.stdout);
        try testing.expectEqualStrings(
            try working.lines_left_out(arena, without.stderr),
            try working.lines_left_out(arena, with.stderr),
        );
        // The process that the build started, and did not wait for.
        try session.processes_wait();
        try testing.expectEqual(0, try session.spool_count(work));

        var a = try work.openDir("without", .{ .iterate = true });
        defer a.close();

        var b = try work.openDir("p", .{ .iterate = true });
        defer b.close();

        var kept: u32 = 0;
        for (try tree.compare(arena, a, b)) |*difference| {
            if (std.mem.startsWith(u8, difference.path, record.folder_all)) {
                kept += 1;
                continue;
            }
            try difference.print(std.io.getStdErr().writer());
            return error.BuildDiffers;
        }
        try testing.expect(kept > 0);
        try session.record_whole(work);
    }

    /// A process that is killed at any of its steps loses no build, and the
    /// next one goes on and keeps none twice. Each step has a build of its
    /// own: one that was begun before has fewer steps left.
    fn killed_at_each_step(session: *Session, work: std.fs.Dir) !void {
        for (1..steps_max) |step| {
            {
                // Held: the process that the build starts ends at once.
                const lock = (try BuildLock.take_now(try session.path(record.lock_name))) orelse
                    return error.RecordBusy;
                defer lock.release();

                try testing.expectEqual(0, try session.spool_count(work));
                try session.edit(work, @intCast(step));
                _ = try session.build();
                try session.processes_wait();
                try testing.expectEqual(1, try session.spool_count(work));
            }
            const ended = try session.shell_feed(
                "{cli} __feed --stop-at={step}",
                .{ .cli = session.cli, .step = step },
            );
            // The server it started is killed with it.
            try session.processes_wait();
            switch (ended.term) {
                .Signal => |signal| try testing.expectEqual(std.posix.SIG.KILL, signal),
                .Exited => |code| {
                    try testing.expectEqual(0, code);
                    // Past its last step: it was killed at each before.
                    try testing.expect(step > steps_min);
                    return session.record_whole(work);
                },
                else => return error.FeederStopped,
            }
            const next = try session.shell_feed("{cli} __feed", .{ .cli = session.cli });
            try testing.expectEqual(std.process.Child.Term{ .Exited = 0 }, next.term);
            try session.record_whole(work);
        }
        return error.StepsTooMany;
    }

    /// A damaged build and one that was tried too often are put aside, and
    /// the one after them is kept.
    fn faults_kept(session: *Session, work: std.fs.Dir) !void {
        {
            const lock = (try BuildLock.take_now(try session.path(record.lock_name))) orelse
                return error.RecordBusy;
            defer lock.release();

            try session.edit(work, steps_max);
            _ = try session.build();
            try session.processes_wait();

            var spool = try work.openDir(try session.path_in(record.spool_name), .{});
            defer spool.close();

            try spool.writeFile(.{ .sub_path = "1000000000000-1.0", .data = "damaged" });
            try spool.writeFile(.{ .sub_path = "1000000000000-2.3", .data = "tried" });
        }
        const ended = try session.shell_feed("{cli} __feed", .{ .cli = session.cli });
        try testing.expectEqual(std.process.Child.Term{ .Exited = 0 }, ended.term);
        try testing.expectEqual(0, try session.spool_count(work));
        try session.record_whole(work);

        var failed = try work.openDir(try session.path_in(record.failed_name), .{
            .iterate = true,
        });
        defer failed.close();

        const names = try record.names_read(session.shell.arena.allocator(), failed);
        try testing.expectEqual(2, names.len);
        try testing.expectEqual(1, names[0].tries);
        try testing.expectEqual(3, names[1].tries);
    }

    fn project_make(session: *Session, work: std.fs.Dir) !void {
        var source = try session.shell.project_root.openDir(project_source, .{ .iterate = true });
        defer source.close();

        var project = try work.makeOpenPath("p", .{});
        defer project.close();

        try tree.copy(session.shell.arena.allocator(), source, project, &.{"framework"});
        try project.writeFile(.{
            .sub_path = ".framework",
            .data = "version = 0.1.0\n",
        });
        try session.hash_add(project);
    }

    fn edit(session: *Session, work: std.fs.Dir, number: u32) !void {
        const shell = session.shell;
        var project = try work.openDir("p", .{});
        defer project.close();

        const text = try project.readFileAlloc(shell.arena.allocator(), edited_path, 1024 * 1024);
        try project.writeFile(.{
            .sub_path = edited_path,
            .data = try shell.fmt("{s}\n// {d}\n", .{ text, number }),
        });
        try session.hash_add(project);
    }

    fn hash_add(session: *Session, project: std.fs.Dir) !void {
        const arena = session.shell.arena.allocator();
        const text = try project.readFileAlloc(arena, edited_path, 1024 * 1024);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
        const hash = std.fmt.bytesToHex(digest[0..16].*, .lower);
        for (session.hashes.slice()) |*before| if (std.mem.eql(u8, before, &hash)) return;
        session.hashes.push(hash);
    }

    fn build(session: *Session) !std.process.Child.RunResult {
        const shell = session.shell;
        try shell.pushd(try shell.fmt("{s}/p", .{session.folder}));
        defer shell.popd();

        const ended = try shell.exec_raw("{cli} build", .{ .cli = session.cli });
        if (ended.term == .Exited and ended.term.Exited == 0) return ended;
        std.debug.print("{s}{s}\n", .{ ended.stdout, ended.stderr });
        return error.BuildFailed;
    }

    fn shell_feed(
        session: *Session,
        comptime command: []const u8,
        arguments: anytype,
    ) !std.process.Child.RunResult {
        const shell = session.shell;
        try shell.pushd(try shell.fmt("{s}/p", .{session.folder}));
        defer shell.popd();

        return shell.exec_raw(command, arguments);
    }

    /// Until no process works in the project: neither one that hands builds
    /// on, nor a server one of them started.
    fn processes_wait(session: *Session) !void {
        const project = try session.shell.fmt("{s}/p", .{session.folder});
        const poll_ms = 20;
        for (0..60 * std.time.ms_per_s / poll_ms) |_| {
            if (!try process_in(project)) return;
            std.time.sleep(poll_ms * std.time.ns_per_ms);
        }
        return error.ProcessLeft;
    }

    fn process_in(folder: []const u8) !bool {
        var all = try std.fs.openDirAbsolute("/proc", .{ .iterate = true });
        defer all.close();

        var entries = all.iterate();
        while (try entries.next()) |entry| {
            _ = std.fmt.parseInt(u32, entry.name, 10) catch continue;
            var name_buffer: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buffer, "{s}/cwd", .{entry.name});
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            // Another person's, or gone meanwhile.
            const at = all.readLink(name, &buffer) catch continue;
            if (std.mem.startsWith(u8, at, folder)) return true;
        }
        return false;
    }

    /// Every build that was made is kept, sealed, with the text it was of,
    /// and once: no two builds of this test have the same text.
    fn record_whole(session: *Session, work: std.fs.Dir) !void {
        const shell = session.shell;
        try testing.expectEqual(0, try session.spool_count(work));
        const database = try shell.arena.allocator().dupeZ(
            u8,
            try session.path(record.data_name ++ "/site.db"),
        );
        var db: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(db);

        try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open_v2(
            database,
            &db,
            c.SQLITE_OPEN_READONLY,
            null,
        ));
        var statement: ?*c.sqlite3_stmt = null;
        defer _ = c.sqlite3_finalize(statement);

        try testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(
            db,
            "SELECT count(*) FROM builds JOIN named USING (build) " ++
                "WHERE sealed = 1 AND path = ?1 AND text_hash = ?2",
            -1,
            &statement,
            null,
        ));
        for (session.hashes.slice()) |*hash| {
            _ = c.sqlite3_reset(statement);
            _ = c.sqlite3_bind_text(statement, 1, edited_path, edited_path.len, null);
            _ = c.sqlite3_bind_text(statement, 2, hash, hash.len, null);
            try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(statement));
            try testing.expectEqual(1, c.sqlite3_column_int(statement, 0));
        }
    }

    fn path_in(session: *Session, name: []const u8) ![]const u8 {
        return session.shell.fmt("p/{s}/{s}/{s}", .{ record.folder_all, &session.id, name });
    }

    fn path(session: *Session, name: []const u8) ![]const u8 {
        return session.shell.fmt("{s}/{s}", .{ session.folder, try session.path_in(name) });
    }

    fn spool_count(session: *Session, work: std.fs.Dir) !usize {
        var spool = work.openDir(try session.path_in(record.spool_name), .{
            .iterate = true,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.NoSpool,
            else => return err,
        };
        defer spool.close();

        return (try record.names_read(session.shell.arena.allocator(), spool)).len;
    }
};
