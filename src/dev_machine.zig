//! Whether `tiger-web dev` can work on this machine and in this folder,
//! asked before anything is built. Two things a person on Windows (WSL)
//! or macOS (a Linux virtual machine) meets first, and that otherwise
//! show late and say little:
//!
//! - the project is in a folder shared with the other system. A file
//!   saved from that side is not told to Linux (inotify), so `dev` sits
//!   still, and SQLite's log needs memory shared through the file system;
//! - io_uring, which the server does all its input and output with, is
//!   not there (WSL 1, an old kernel) or is blocked (a container's
//!   default profile, a sysctl). The server ends at its start then, after
//!   the first compile.
//!
//! What it cannot tell apart it lets through: the server has its own
//! words for a kernel that refuses it (`framework/io/linux.zig`).

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub const Refusal = union(enum) {
    /// The project is on this file system, by its name in mountinfo.
    shared_folder: []const u8,
    /// Windows Subsystem for Linux 1: no Linux kernel at all.
    wsl_1,
    /// The kernel has no io_uring, or one too old.
    kernel_old,
    /// `kernel.io_uring_disabled` is not 0.
    io_uring_sysctl,
    /// Something else forbids it: a container's seccomp profile.
    io_uring_blocked,
};

/// The file systems a virtual machine or a container gives a folder of
/// its host as. By name, and not by `statfs`'s number: every FUSE file
/// system has one number, and one that is a disk of this machine
/// (ntfs-3g, mergerfs) works. A network's (NFS, SMB) is not here: it is
/// not refused, and `docs/guide/build-dev-deploy.md` says what it costs.
const shared_folder_types = [_][]const u8{
    "9p", // WSL 2 (/mnt/c), QEMU, Lima
    "drvfs", // WSL 1
    "virtiofs", // OrbStack, Lima, Docker Desktop
    "fakeowner", // Docker Desktop
    "fuse.sshfs", // Lima
    "fuse.osxfs", // Docker Desktop, older
    "fuse.grpcfuse", // Docker Desktop, older
    "fuse.vmhgfs-fuse", // VMware
    "vmhgfs", // VMware, older
    "vboxsf", // VirtualBox
    "prl_fs", // Parallels
};

/// The oldest kernel the server runs on (`framework/io/linux.zig`).
const kernel_min: std.SemanticVersion = .{ .major = 5, .minor = 5, .patch = 0 };

/// The most of /proc/self/mountinfo that is read: a line is about 100
/// bytes, and a machine full of containers has a few thousand.
const mountinfo_size_max = 4 * 1024 * 1024;

/// Why `dev` cannot work here, for the project in the current directory;
/// null when nothing says it cannot. `arena` holds what a refusal names.
pub fn check(arena: std.mem.Allocator) !?Refusal {
    if (builtin.os.tag != .linux) return null;

    const release = std.posix.uname().release;
    const release_text = std.mem.sliceTo(&release, 0);
    // Before the folder: on WSL 1 every folder is wrong, and moving the
    // project would not help.
    if (wsl_1(release_text)) return .wsl_1;

    if (try file_system_type(arena)) |name| {
        if (shared_folder(name)) return .{ .shared_folder = name };
    }
    if (kernel_old(release_text)) return .kernel_old;

    var ring = std.os.linux.IoUring.init(1, 0) catch |err| return switch (err) {
        error.SystemOutdated => .kernel_old,
        error.PermissionDenied => if (io_uring_sysctl_off())
            .io_uring_sysctl
        else
            .io_uring_blocked,
        else => null,
    };
    ring.deinit();
    return null;
}

pub fn write(writer: anytype, refusal: Refusal, project_path: []const u8) !void {
    switch (refusal) {
        .shared_folder => |name| try writer.print(
            "error: this project is in a folder shared with another system\n" ++
                "  --> {s} ({s})\n" ++
                "  = why: Linux is not told of a file saved there from the other side, so " ++
                "`dev` would not build it, and a database there is not safe\n" ++
                "  = help: keep the project in Linux's own file system, in your home " ++
                "directory: `cp -r . ~/myapp`, and run `tiger-web dev` there. Your editor " ++
                "can open it from the other side\n",
            .{ project_path, name },
        ),
        .wsl_1 => try writer.writeAll(
            "error: this is WSL 1, and the server needs WSL 2\n" ++
                "  = why: WSL 1 has no Linux kernel, and so no io_uring, which the server " ++
                "does its input and output with\n" ++
                "  = help: in PowerShell, `wsl --list --verbose` names your distribution, " ++
                "and `wsl --set-version <name> 2` moves it to WSL 2\n",
        ),
        .kernel_old => try writer.print(
            "error: this Linux kernel has no io_uring the server can use\n" ++
                "  = why: the server does its input and output with io_uring, of Linux " ++
                "{d}.{d} or later\n" ++
                "  = help: update the system, or run it in a virtual machine with a newer " ++
                "one\n",
            .{ kernel_min.major, kernel_min.minor },
        ),
        .io_uring_sysctl => try writer.writeAll(
            "error: io_uring is turned off on this machine\n" ++
                "  = why: the server does its input and output with io_uring, and the " ++
                "setting kernel.io_uring_disabled is not 0\n" ++
                "  = help: `sudo sysctl -w kernel.io_uring_disabled=0` turns it on until " ++
                "the machine restarts\n",
        ),
        .io_uring_blocked => try writer.writeAll(
            "error: io_uring is blocked here\n" ++
                "  = why: the server does its input and output with io_uring, and Docker " ++
                "and Podman do not let a container use it unless told to\n" ++
                "  = help: run `dev` outside the container, or start the container with " ++
                "`--security-opt seccomp=unconfined`\n",
        ),
    }
}

fn shared_folder(name: []const u8) bool {
    for (shared_folder_types) |shared| {
        if (std.mem.eql(u8, name, shared)) return true;
    }
    return false;
}

/// WSL 1 says "4.4.0-19041-Microsoft"; WSL 2, a kernel of its own,
/// "5.15.90.1-microsoft-standard-WSL2".
fn wsl_1(release: []const u8) bool {
    return std.mem.endsWith(u8, release, "-Microsoft");
}

/// A release that does not begin with two numbers is not judged.
fn kernel_old(release: []const u8) bool {
    var numbers = std.mem.tokenizeAny(u8, release, ".-+_ ");
    const major = std.fmt.parseInt(u32, numbers.next() orelse return false, 10) catch return false;
    const minor = std.fmt.parseInt(u32, numbers.next() orelse return false, 10) catch return false;
    if (major != kernel_min.major) return major < kernel_min.major;
    return minor < kernel_min.minor;
}

fn io_uring_sysctl_off() bool {
    var buffer: [16]u8 = undefined;
    const text = std.fs.cwd().readFile(
        "/proc/sys/kernel/io_uring_disabled",
        &buffer,
    ) catch return false;
    return !std.mem.eql(u8, std.mem.trim(u8, text, " \n"), "0");
}

/// The name of the file system the current directory is on. Null when it
/// cannot be told: no /proc, or a file system that gives its files
/// another device number than its mount has (btrfs).
fn file_system_type(arena: std.mem.Allocator) !?[]const u8 {
    const stat = std.posix.fstatat(std.fs.cwd().fd, ".", 0) catch return null;
    const mountinfo = std.fs.cwd().readFileAlloc(
        arena,
        "/proc/self/mountinfo",
        mountinfo_size_max,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return mountinfo_type(mountinfo, device_major(stat.dev), device_minor(stat.dev));
}

/// The type of the mount whose device is `major`:`minor`. A line is
/// `36 35 0:33 /root /mount/point options [optional ...] - type source
/// options` (proc_pid_mountinfo(5)): spaces inside a field are escaped.
fn mountinfo_type(mountinfo: []const u8, major: u32, minor: u32) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, mountinfo, '\n');
    while (lines.next()) |line| {
        const separator = std.mem.indexOf(u8, line, " - ") orelse continue;
        var fields = std.mem.splitScalar(u8, line[0..separator], ' ');
        _ = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const device = fields.next() orelse continue;
        const colon = std.mem.indexOfScalar(u8, device, ':') orelse continue;
        const device_first = std.fmt.parseInt(u32, device[0..colon], 10) catch continue;
        const device_second = std.fmt.parseInt(u32, device[colon + 1 ..], 10) catch continue;
        if (device_first != major or device_second != minor) continue;

        var after = std.mem.splitScalar(u8, line[separator + 3 ..], ' ');
        const name = after.first();
        return if (name.len == 0) null else name;
    }
    return null;
}

/// As glibc's `gnu_dev_major` and `gnu_dev_minor` take a number apart.
fn device_major(device: u64) u32 {
    return @truncate(((device >> 8) & 0xfff) | ((device >> 32) & 0xffff_f000));
}

fn device_minor(device: u64) u32 {
    return @truncate((device & 0xff) | ((device >> 12) & 0xffff_ff00));
}

test "dev machine: the file system of a device, from mountinfo" {
    const mountinfo =
        \\24 1 259:2 / / rw,relatime shared:1 - ext4 /dev/nvme0n1p2 rw
        \\61 24 0:45 / /mnt/c rw,noatime - 9p C:\134 rw,aname=drvfs;path=C:\;uid=1000
        \\62 24 0:46 / /Users/ada\040l rw shared:2 master:1 - virtiofs mac rw
        \\63 24 0:47 / /data rw - fuseblk /dev/sdb1 rw
        \\broken
        \\64 24 x:y / /z rw - ext4 z rw
        \\
    ;
    try std.testing.expectEqualStrings("ext4", mountinfo_type(mountinfo, 259, 2).?);
    try std.testing.expectEqualStrings("9p", mountinfo_type(mountinfo, 0, 45).?);
    try std.testing.expectEqualStrings("virtiofs", mountinfo_type(mountinfo, 0, 46).?);
    try std.testing.expectEqual(null, mountinfo_type(mountinfo, 0, 99));
    try std.testing.expectEqual(null, mountinfo_type("", 0, 0));

    try std.testing.expect(shared_folder("9p"));
    try std.testing.expect(shared_folder("virtiofs"));
    // A disk of this machine, and the other half of a name.
    try std.testing.expect(!shared_folder("fuseblk"));
    try std.testing.expect(!shared_folder("ext4"));
    try std.testing.expect(!shared_folder("fuse"));
}

test "dev machine: a device number is taken apart as Linux makes it" {
    try std.testing.expectEqual(@as(u32, 259), device_major(0x10302));
    try std.testing.expectEqual(@as(u32, 2), device_minor(0x10302));
    try std.testing.expectEqual(@as(u32, 0), device_major(0x2d));
    try std.testing.expectEqual(@as(u32, 45), device_minor(0x2d));
    // A minor over 255 is in two parts: 0:300.
    try std.testing.expectEqual(@as(u32, 0), device_major(0x10002c));
    try std.testing.expectEqual(@as(u32, 300), device_minor(0x10002c));
}

test "dev machine: the kernels that are refused" {
    try std.testing.expect(wsl_1("4.4.0-19041-Microsoft"));
    try std.testing.expect(!wsl_1("5.15.90.1-microsoft-standard-WSL2"));
    try std.testing.expect(!wsl_1("6.8.0-31-generic"));

    const old = [_][]const u8{ "4.19.0", "5.4.0-150-generic", "3.10" };
    for (old) |release| try std.testing.expect(kernel_old(release));
    const new = [_][]const u8{
        "5.5.0", "5.10.0-28-amd64", "6.8", "7.3.9-arch1-1", "5.15.90.1-microsoft-standard-WSL2",
        // Not judged.
        "",      "custom",
    };
    for (new) |release| try std.testing.expect(!kernel_old(release));
}

test "dev machine: this one is not refused, and every refusal says what to do" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    // The tests of the server run here, so io_uring does. The folder may
    // be a shared one.
    if (try check(arena)) |refusal| try std.testing.expect(refusal == .shared_folder);

    const refusals = [_]Refusal{
        .{ .shared_folder = "9p" }, .wsl_1,            .kernel_old,
        .io_uring_sysctl,           .io_uring_blocked,
    };
    comptime assert(refusals.len == std.meta.fields(Refusal).len);
    for (refusals) |refusal| {
        var text = std.ArrayList(u8).init(arena);
        try write(text.writer(), refusal, "/mnt/c/myapp");
        try std.testing.expect(std.mem.startsWith(u8, text.items, "error: "));
        try std.testing.expect(std.mem.indexOf(u8, text.items, "\n  = why: ") != null);
        try std.testing.expect(std.mem.indexOf(u8, text.items, "\n  = help: ") != null);
        try std.testing.expect(std.mem.endsWith(u8, text.items, "\n"));
    }
}
