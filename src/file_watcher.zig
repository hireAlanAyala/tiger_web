//! What `kissly dev` waits for: a save of a file the build reads. Inotify on
//! Linux, the files' times on macOS.
//!
//! Everything else in the project's folder is no save, and so never begins
//! a build: what the server writes (its database and its logs), and what a
//! build itself leaves (`framework/`), where the record of builds goes on
//! being written for seconds after the build (`compile_record.zig`). Were
//! that a save, each build would begin the next.

const std = @import("std");
const builtin = @import("builtin");

const annotation_migrations = @import("annotation_migrations.zig");
const check_folders = @import("check_folders.zig");
const compile_record = @import("compile_record.zig");

/// What the watcher asks the kernel to tell it of a directory: every
/// way a file in it comes, goes or changes. A file written in place
/// (`MODIFY`), made or removed (`CREATE`, `DELETE`), and renamed into
/// or out of it (`MOVED_TO`, `MOVED_FROM`): an editor that saves by
/// writing a temporary file and renaming it over the old one, `mv`, and
/// `git checkout` make only the last two.
const watch_mask: u32 = if (builtin.os.tag == .linux)
    std.os.linux.IN.MODIFY | std.os.linux.IN.CREATE | std.os.linux.IN.DELETE |
        std.os.linux.IN.MOVED_TO | std.os.linux.IN.MOVED_FROM
else
    0;

/// The project's own files (`src/annotation_files.zig`): the build
/// compiles them in, so a change to one is a change.
const watch_assets = "assets";
/// Its plugins, each folder but their tests, which are not built.
const watch_plugins = "plugins";
/// The project's tables (`src/annotation_migrations.zig`), as well.
const watch_migrations = annotation_migrations.migrations_dir;
const watch_schema = annotation_migrations.schema_name;

pub const FileWatcher = struct {
    inotify_fd: if (builtin.os.tag == .linux) i32 else void,
    /// The project's directory itself: watched for `assets`, `plugins`,
    /// `migrations` and `schema.sql` being made, renamed or removed, and
    /// for nothing else (the server writes its database and its logs
    /// there). `schema.sql` has a watch of its own for a save in place.
    project_watch: i32,
    gpa: std.mem.Allocator,
    /// The project's folder, and in it the folder of its actions.
    project: std.fs.Dir,
    path: []const u8,
    last_mtime: i128,

    pub fn init(gpa: std.mem.Allocator, project: std.fs.Dir, path: []const u8) !FileWatcher {
        if (builtin.os.tag == .linux) {
            const fd = try std.posix.inotify_init1(0); // blocking
            const project_watch = try watch_add(
                fd,
                project,
                ".",
                std.os.linux.IN.CREATE | std.os.linux.IN.DELETE |
                    std.os.linux.IN.MOVED_TO | std.os.linux.IN.MOVED_FROM,
            );
            var watcher: FileWatcher = .{
                .inotify_fd = fd,
                .project_watch = project_watch,
                .gpa = gpa,
                .project = project,
                .path = path,
                .last_mtime = 0,
            };
            try watcher.watch_trees(true);
            return watcher;
        } else {
            // macOS: no inotify. Use stat polling (walks subdirs naturally).
            return .{
                .inotify_fd = {},
                .project_watch = 0,
                .gpa = gpa,
                .project = project,
                .path = path,
                .last_mtime = project_mtime(project, path) catch 0,
            };
        }
    }

    /// Watch every directory of the source tree, of `plugins/` and of
    /// `assets/` as they are now. Asked again whenever a directory comes or goes: a
    /// watch of a directory already watched is the same watch.
    fn watch_trees(self: *FileWatcher, first: bool) !void {
        if (builtin.os.tag != .linux) return;
        self.add_watches_recursive(self.path) catch |err| {
            // The source directory is there when `dev` starts.
            if (first) return err;
        };
        for ([_][]const u8{ watch_plugins, watch_assets, watch_migrations }) |tree| {
            self.add_watches_recursive(tree) catch |err| switch (err) {
                error.FileNotFound => {},
                else => if (first) return err,
            };
        }
        const modified = std.os.linux.IN.MODIFY;
        _ = watch_add(self.inotify_fd, self.project, watch_schema, modified) catch |err| {
            switch (err) {
                error.FileNotFound => {},
                else => if (first) return err,
            }
        };
    }

    /// Wait for a file change. Returns true if a change was detected,
    /// false if the timeout expired without a change.
    pub fn wait(self: *FileWatcher, timeout_ms: i32) bool {
        if (builtin.os.tag == .linux) {
            // Poll the inotify fd with a timeout.
            var fds = [_]std.posix.pollfd{.{
                .fd = self.inotify_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const n = std.posix.poll(&fds, timeout_ms) catch return false;
            if (n == 0) return false; // timeout
            var changed = self.drain_and_update_watches();
            // Brief pause to coalesce rapid saves (editor write + rename),
            // then drain what arrived during it: one save is one change,
            // not two rebuilds.
            std.time.sleep(200 * std.time.ns_per_ms);
            if (std.posix.poll(&fds, 0) catch 0 > 0) {
                if (self.drain_and_update_watches()) changed = true;
            }
            return changed;
        } else {
            // macOS: poll every second, up to timeout.
            const iterations: u32 = if (timeout_ms < 0) std.math.maxInt(u32) else blk: {
                const t: u32 = @intCast(timeout_ms);
                break :blk @intCast(@divTrunc(t, 1000) + 1);
            };
            for (0..iterations) |_| {
                std.time.sleep(1 * std.time.ns_per_s);
                const new_mtime = project_mtime(self.project, self.path) catch continue;
                if (new_mtime != self.last_mtime) {
                    self.last_mtime = new_mtime;
                    return true;
                }
            }
            return false;
        }
    }

    /// Watch a directory of the project and all its subdirectories.
    fn add_watches_recursive(self: *FileWatcher, root: []const u8) !void {
        _ = try watch_add(self.inotify_fd, self.project, root, watch_mask);

        var dir = self.project.openDir(root, .{ .iterate = true }) catch return;
        defer dir.close();

        var walker = dir.walk(self.gpa) catch return;
        defer walker.deinit();

        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        while (walker.next() catch null) |entry| {
            if (entry.kind != .directory) continue;
            // `check` plays them, and the build reads none of them.
            const plugin = std.mem.eql(u8, root, watch_plugins);
            if (plugin and check_folders.in_tests(entry.path)) continue;
            const path = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ root, entry.path }) catch continue;
            _ = watch_add(self.inotify_fd, self.project, path, watch_mask) catch continue;
        }
    }

    /// Drain inotify events: whether any is a change to what is
    /// watched. An event of a directory (made, removed, renamed, in
    /// either tree or `assets` itself) has the trees watched again.
    fn drain_and_update_watches(self: *FileWatcher) bool {
        if (builtin.os.tag != .linux) return false;
        var changed = false;
        var directories = false;
        var buf: [4096]u8 align(@alignOf(std.os.linux.inotify_event)) = undefined;
        while (true) {
            const len = std.posix.read(self.inotify_fd, &buf) catch break;
            if (len == 0) break;

            var offset: usize = 0;
            while (offset < len) {
                const event: *const std.os.linux.inotify_event = @alignCast(@ptrCast(&buf[offset]));
                offset += @sizeOf(std.os.linux.inotify_event) + event.len;
                if (event.wd == self.project_watch) {
                    // Of the project's directory, only what the build
                    // reads there.
                    const name = event.getName() orelse continue;
                    const watched = std.mem.eql(u8, name, watch_plugins) or
                        std.mem.eql(u8, name, watch_assets) or
                        std.mem.eql(u8, name, watch_migrations) or
                        std.mem.eql(u8, name, watch_schema);
                    if (!watched) continue;
                    directories = true;
                    changed = true;
                    continue;
                }
                changed = true;
                if (event.mask & std.os.linux.IN.ISDIR != 0) directories = true;
            }

            // Non-blocking: check if more events available.
            var poll_fds = [_]std.posix.pollfd{.{
                .fd = self.inotify_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = std.posix.poll(&poll_fds, 0) catch break;
            if (ready == 0) break;
        }
        if (directories) self.watch_trees(false) catch {};
        return changed;
    }
};

/// Watch `path` of the project. The kernel takes a path and no handle beside
/// it: for a project that is not where this process is, as in a test, the
/// handle is in the path.
fn watch_add(fd: i32, project: std.fs.Dir, path: []const u8, mask: u32) !i32 {
    if (project.fd == std.posix.AT.FDCWD) return std.posix.inotify_add_watch(fd, path, mask);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const whole = try std.fmt.bufPrintZ(&buffer, "/proc/self/fd/{d}/{s}", .{ project.fd, path });
    return std.posix.inotify_add_watchZ(fd, whole, mask);
}

/// Get the most recent mtime of any source file in a directory (recursive).
fn get_dir_mtime(project: std.fs.Dir, path: []const u8) !i128 {
    var dir = try project.openDir(path, .{ .iterate = true });
    defer dir.close();

    var walker = try dir.walk(std.heap.page_allocator);
    defer walker.deinit();

    var max_mtime: i128 = 0;
    while (try walker.next()) |entry| {
        if (entry.kind != .file) continue;
        const stat = dir.statFile(entry.path) catch continue;
        const mtime = stat.mtime;
        if (mtime > max_mtime) max_mtime = mtime;
    }
    return max_mtime;
}

/// The latest change of the source tree, of the plugins and of the
/// project's tables.
fn project_mtime(project: std.fs.Dir, path: []const u8) !i128 {
    return @max(
        try get_dir_mtime(project, path),
        get_dir_mtime(project, watch_plugins) catch 0,
        get_dir_mtime(project, watch_migrations) catch 0,
        get_file_mtime(project, watch_schema),
    );
}

/// Get mtime of a single file (0 if not found).
fn get_file_mtime(project: std.fs.Dir, path: []const u8) i128 {
    const file = project.openFile(path, .{}) catch return 0;
    defer file.close();

    const stat = file.stat() catch return 0;
    return stat.mtime;
}

/// What a build and the processes after it write, each way a file comes or
/// goes: none is a save.
fn framework_write(project: std.fs.Dir, round: u32) !void {
    for ([_][]const u8{
        compile_record.folder_all ++ "/0123/" ++ compile_record.spool_name,
        compile_record.folder_all ++ "/0123/" ++ compile_record.data_name,
        "framework/bin",
        "data",
    }) |path| {
        var folder = try project.makeOpenPath(path, .{});
        defer folder.close();

        var buffer: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{d}", .{round});
        try folder.writeFile(.{ .sub_path = "a.next", .data = text });
        try folder.rename("a.next", "a");
        try folder.writeFile(.{ .sub_path = "b", .data = text });
        try folder.deleteFile("b");
    }
}

test "file watcher: what a build leaves is no save, and a source's is" {
    const gpa = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const project = temporary.dir;
    try project.makeDir("src");
    try project.writeFile(.{ .sub_path = "src/a.zig", .data = "1" });

    var watcher = try FileWatcher.init(gpa, project, "src");
    defer if (builtin.os.tag == .linux) std.posix.close(watcher.inotify_fd);

    // The first makes the folders, and the second writes in them.
    for (0..2) |round| {
        try framework_write(project, @intCast(round));
        try std.testing.expect(!watcher.wait(0));
    }
    try project.writeFile(.{ .sub_path = "src/a.zig", .data = "2" });
    try std.testing.expect(watcher.wait(1000));
    // And once the trees were watched again, as a new folder has them be.
    try project.makeDir("src/orders");
    try std.testing.expect(watcher.wait(1000) or builtin.os.tag != .linux);
    try framework_write(project, 2);
    try std.testing.expect(!watcher.wait(0));
    try project.writeFile(.{ .sub_path = "src/orders/b.zig", .data = "1" });
    try std.testing.expect(watcher.wait(1000));
}
