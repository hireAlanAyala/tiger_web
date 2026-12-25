//! A `[render]` held to its `[handle]`'s statuses, both ways
//! (`docs/plans/syntax-audit.md`, piece 5): it covers every status the
//! handle returns (`render_status_missing`), and tests for none it does
//! not (`render_status_unreturned`), a typo or a branch left behind.
//!
//! What a sidecar's render tests is read as code, by the walk that reads
//! its handle (`annotation_handle_checks.zig`, `render_read`): a
//! `case "x":` of a `switch (ctx.status)`, or `ctx.status === "x"` with
//! its sides either way round, in the render itself. `ctx.status !== "x"`
//! covers nothing, as it does not say which statuses it is for, and
//! names `x`. Not read: a comment, a string, a `switch` on anything
//! else, a `default`, a status taken into a variable or a parameter
//! (`const { status } = ctx`), and a function, written inside the render
//! or not. `ctx` is whatever name the render gives its first parameter.
//!
//! A handle that returns one status needs no test of it: the render is
//! that status's.
//!
//! A Zig render's arms are read by its adapter's patterns, for the first
//! rule alone: its `switch` is on an enum, which the Zig compiler holds
//! it to, and arms of other enums' switches are among those read.
//!
//! In a file of its own because the scanner is near the 256 KiB a file
//! may have.

const std = @import("std");
const assert = std.debug.assert;
const scanner = @import("annotation_scanner.zig");
const body_checks = @import("annotation_body_checks.zig");
const handle_checks = @import("annotation_handle_checks.zig");
const annotation_queries = @import("annotation_queries.zig");
const diagnostic = @import("build_diagnostic.zig");

const Annotation = scanner.Annotation;
const Diagnostics = diagnostic.List;
const FileRecord = scanner.FileRecord;
const StatusSet = scanner.StatusSet;

/// An operation's `[handle]`, as read.
pub const Handle = struct {
    handle: Annotation,
    /// What it returns, and `ok`, whether it returns it or not.
    statuses: *const StatusSet,
    /// Every return of it was read: a status not among `statuses` is one
    /// it does not return. False when one was refused, and for a Zig
    /// handle, read by patterns.
    read_whole: bool,
};

/// The render of `read`'s operation, against its statuses. An operation
/// with none (a worker's, a cron's: `phases_check`) or whose render was
/// refused (`file_scan`) has nothing to check.
pub fn check(
    allocator: std.mem.Allocator,
    diagnostics: *Diagnostics,
    annotations: []const Annotation,
    files: []const FileRecord,
    read: Handle,
) !void {
    const handle = read.handle;
    assert(handle.phase == .execute);
    assert(scanner.has_name(read.statuses, "ok"));
    const render = for (annotations) |ann| {
        if (ann.phase == .render and std.mem.eql(u8, ann.operation, handle.operation)) break ann;
    } else return;
    const function = switch (render.binding) {
        .function => |function| function,
        .refused => return,
        .none, .skipped => unreachable, // A render binds its function.
    };
    const adapter = scanner.find_adapter(render.file) orelse unreachable;
    const content = files[render.file_index].content;
    const returned = statuses_returned(read, files);
    // Never run: nothing to hold it to.
    if (returned.len == 0) return;

    if (adapter.runtime == .native) {
        const body = function.body.text(content);
        const shown = scanner.extract_statuses_from_body(body, adapter.render_patterns);
        for (0..returned.len) |index| {
            const status = returned.get(index);
            if (returned.len == 1 or scanner.has_name(&shown, status)) continue;
            missing_say(diagnostics, handle, render, files, status);
        }
        return;
    }

    var code = try handle_checks.render_read(
        allocator,
        content,
        function,
        adapter.comment_prefix,
        context_name(function.header.text(content), adapter.comment_prefix),
    );
    defer code.deinit();

    const tests = code.status_tests.items;
    for (0..returned.len) |index| {
        const status = returned.get(index);
        const covered = for (tests) |status_test| {
            if (!status_test.covers) continue;
            if (std.mem.eql(u8, status_test.name(content), status)) break true;
        } else returned.len == 1;
        if (!covered) missing_say(diagnostics, handle, render, files, status);
    }
    if (!read.read_whole) return;
    for (tests) |status_test| {
        const name = status_test.name(content);
        if (scanner.has_name(&returned, name)) continue;
        var words_buf: [diagnostic.name_size_max]u8 = undefined;
        diagnostics.add(diagnostic.make(
            .render_status_unreturned,
            render.file_index,
            status_test.literal,
            .{
                .annotation = render.span,
                .name = instead(&words_buf, name, &returned),
                .related = .{ .file = handle.file_index, .span = handle.span },
            },
        ));
    }
}

/// The statuses the render may be given: those the handle's code
/// returns. An `ok` the build added is one of them only when it stands
/// for the handle: for one with no function, which answers it, and for a
/// Zig handle, whose status is `ok` unless it says another. Empty for a
/// handle that only throws, or none of whose returns could be read.
fn statuses_returned(read: Handle, files: []const FileRecord) StatusSet {
    const handle = read.handle;
    const adapter = scanner.find_adapter(handle.file) orelse unreachable;
    if (handle.binding == .skipped or adapter.runtime == .native) return read.statuses.*;
    const content = files[handle.file_index].content;
    var returned: StatusSet = .{};
    for (0..read.statuses.len) |index| {
        const status = read.statuses.get(index);
        if (scanner.status_returned(handle, content, status) == null) {
            assert(std.mem.eql(u8, status, "ok"));
            continue;
        }
        returned.add(status);
    }
    return returned;
}

fn missing_say(
    diagnostics: *Diagnostics,
    handle: Annotation,
    render: Annotation,
    files: []const FileRecord,
    status: []const u8,
) void {
    const related = switch (handle.binding) {
        .function => scanner.status_returned(handle, files[handle.file_index].content, status),
        .none, .skipped, .refused => null,
    };
    diagnostics.add(diagnostic.make(.render_status_missing, render.file_index, render.span, .{
        .annotation = render.span,
        .name = status,
        .related = related,
    }));
}

/// The name a render gives its first parameter, by which its status is
/// read (`ctx.status`). Null when it is not a name (`{ status }`), or
/// there is none.
fn context_name(header: []const u8, line_comment: []const u8) ?[]const u8 {
    const open = std.mem.indexOfScalar(u8, header, '(') orelse return null;
    const start = body_checks.skip_space_and_comments(header, open + 1, line_comment);
    var end = start;
    while (end < header.len and body_checks.is_identifier_char(header[end])) end += 1;
    if (end == start) return null;
    return header[start..end];
}

/// What to write in the place of `name`: the one status near it, or
/// which there are. Those that do not fit are left out, with `...`.
fn instead(buffer: []u8, name: []const u8, returned: *const StatusSet) []const u8 {
    assert(returned.len > 0);
    var stream = std.io.fixedBufferStream(buffer);
    const w = stream.writer();
    if (near(name, returned)) |status| {
        if (w.print("`{s}`, which the handle returns", .{status})) {
            return stream.getWritten();
        } else |_| stream.reset();
    }
    const close = ")";
    const cut = ", ...";
    w.writeAll("a status the handle returns (") catch unreachable;
    for (0..returned.len) |index| {
        const status = returned.get(index);
        const separator = if (index == 0) "" else ", ";
        const size = separator.len + status.len + "``".len;
        if (stream.pos + size + cut.len + close.len > buffer.len) {
            w.writeAll(if (index == 0) "..." else cut) catch unreachable;
            break;
        }
        w.print("{s}`{s}`", .{ separator, status }) catch unreachable;
    }
    w.writeAll(close) catch unreachable;
    return stream.getWritten();
}

/// The one status near `name`, as near as a column's name has to be to
/// be named (`annotation_queries.near_find`). Null when there is none,
/// or two as near: a guess is not named.
fn near(name: []const u8, returned: *const StatusSet) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_distance: usize = @max(1, name.len / 3);
    var ties = false;
    for (0..returned.len) |index| {
        const status = returned.get(index);
        const away = annotation_queries.distance(name, status) orelse continue;
        if (away > best_distance) continue;
        ties = best != null and away == best_distance;
        best = status;
        best_distance = away;
    }
    return if (ties) null else best;
}
