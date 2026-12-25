//! Why a sidecar process could not start, said by the process itself, so
//! that the server says it once and not once for each start it tries.
//!
//! A process that cannot load the project's handlers exits before it
//! connects, and the supervisor starts it again, at longer and longer
//! waits, for as long as it takes someone to fix them. Each start is
//! another process, which cannot know what the ones before it printed:
//! printed by them, one mistake filled a screen (nine times in four
//! seconds), and with worker processes each printed it too. Only the
//! server sees them all, and what they print it does not read (their
//! output is the server's own, inherited).
//!
//! So a process leaves the reason with the server instead: at each start
//! the supervisor makes an empty file beside the sidecar's socket and
//! names it in the process's environment (`TIGERWEB_START_FAILURE`). A
//! process that cannot start writes why in it, as text, and exits; the
//! supervisor reads it at the reap, says it when no process has said the
//! same (`Supervisor.failure_say`), and removes the file. A process that
//! finds no such file (none named, or not there: another machine's or
//! container's file system) prints the reason itself, as any program:
//! nothing is lost, only said again.
//!
//! Why a file: the process has no other way to reach the server before it
//! is paired (the control socket's first frame is READY), and holds none
//! of the server's descriptors (`OS.spawn`).
//!
//! The file is made and never opened through a link (`O_EXCL`), readable
//! by the server's user only: the socket's directory may be /tmp. What a
//! SIGKILL of the server leaves of them, one for each process that had not
//! paired, the next server on the same socket path removes.

const std = @import("std");
const assert = std.debug.assert;

/// The most bytes of a reason that are read, and what the SDK cuts its own
/// at (`load_failure_size_max`, packages/ts/src/load_failure.ts): a few
/// screens of text. The rest of a longer one is not read.
pub const size_max = 8 * 1024;

/// The environment variable that names a process's file.
pub const env_name = "TIGERWEB_START_FAILURE";

/// A socket's path is at most 107 bytes (`sockaddr_un`); what is added
/// to it is ".start-" and a place, a u8.
pub const PathBuffer = [107 + ".start-255".len]u8;

/// The file of the process in place `place` of the supervisor's, beside
/// the socket at `socket_path`.
fn path_of(buffer: *PathBuffer, socket_path: []const u8, place: u8) []const u8 {
    assert(socket_path.len > 0);
    assert(socket_path.len <= 107);
    return std.fmt.bufPrint(buffer, "{s}.start-{d}", .{ socket_path, place }) catch unreachable;
}

/// Make the file, empty, for a process about to start. Its path.
pub fn create(buffer: *PathBuffer, socket_path: []const u8, place: u8) ![]const u8 {
    const path = path_of(buffer, socket_path, place);
    remove(socket_path, place);
    const file = try std.fs.cwd().createFile(path, .{ .exclusive = true, .mode = 0o600 });
    file.close();
    return path;
}

/// What the process that exited wrote. Null when it wrote nothing, or the
/// file cannot be read. Its control bytes are shown as `?`: the text goes
/// into a log.
pub fn read(buffer: *[size_max]u8, socket_path: []const u8, place: u8) ?[]const u8 {
    var path_buffer: PathBuffer = undefined;
    const path = path_of(&path_buffer, socket_path, place);
    const text = std.fs.cwd().readFile(path, buffer) catch return null;
    for (text) |*byte| {
        if (byte.* == '\n' or byte.* == '\t') continue;
        if (std.ascii.isControl(byte.*)) byte.* = '?';
    }
    const trimmed = std.mem.trimRight(u8, text, "\n");
    return if (trimmed.len == 0) null else trimmed;
}

pub fn remove(socket_path: []const u8, place: u8) void {
    var path_buffer: PathBuffer = undefined;
    std.fs.cwd().deleteFile(path_of(&path_buffer, socket_path, place)) catch {};
}

/// A reason in one line, for a reminder: its first, and the first place
/// it names (`--> path:line:column`, as the build writes one).
pub const Summary = struct {
    text: []const u8,

    pub fn format(
        summary: Summary,
        comptime fmt: []const u8,
        options: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        _ = fmt;
        _ = options;
        var lines = std.mem.splitScalar(u8, summary.text, '\n');
        try writer.writeAll(lines.first());
        while (lines.next()) |line| {
            const place = std.mem.trimLeft(u8, line, " ");
            if (!std.mem.startsWith(u8, place, "--> ")) continue;
            return writer.print(" {s}", .{place});
        }
    }
};

const testing = std.testing;

test "start_failure: a file made for a start, written, read and removed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var base_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const socket = try std.fmt.bufPrint(&base_buffer, ".zig-cache/tmp/{s}/s", .{tmp.sub_path});

    var path_buffer: PathBuffer = undefined;
    var text_buffer: [size_max]u8 = undefined;
    // Nothing made: nothing said.
    try testing.expectEqual(null, read(&text_buffer, socket, 1));

    const path = try create(&path_buffer, socket, 1);
    try testing.expect(std.mem.endsWith(u8, path, "/s.start-1"));
    try testing.expectEqual(null, read(&text_buffer, socket, 1));

    try tmp.dir.writeFile(.{ .sub_path = "s.start-1", .data = "error: \x1b[2Jno\n\t--> a:1\n\n" });
    try testing.expectEqualStrings("error: ?[2Jno\n\t--> a:1", read(&text_buffer, socket, 1).?);

    // More than is read: the first of it.
    try tmp.dir.writeFile(.{ .sub_path = "s.start-1", .data = &(.{'a'} ** (size_max + 1)) });
    try testing.expectEqual(size_max, read(&text_buffer, socket, 1).?.len);

    // Made again for the next start: empty.
    _ = try create(&path_buffer, socket, 1);
    try testing.expectEqual(null, read(&text_buffer, socket, 1));
    remove(socket, 1);
    try testing.expectError(error.FileNotFound, tmp.dir.access("s.start-1", .{}));

    // A link in its place is replaced, never written through.
    try tmp.dir.writeFile(.{ .sub_path = "other", .data = "kept" });
    try tmp.dir.symLink("other", "s.start-1", .{});
    _ = try create(&path_buffer, socket, 1);
    try testing.expectEqualStrings("kept", try tmp.dir.readFile("other", &text_buffer));
}

test "start_failure: a reason in one line" {
    const text = "error: it threw\n --> src/a.ts:3:1\n  |\n --> src/b.ts:4:1\n  = why: x";
    try testing.expectFmt("error: it threw --> src/a.ts:3:1", "{}", .{Summary{ .text = text }});
    try testing.expectFmt("error: alone", "{}", .{Summary{ .text = "error: alone" }});
}
