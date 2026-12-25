//! Project tests: a project type-checks.
//!
//! `npx tsc --noEmit` in a project as `tiger-web new --ts` makes it, with
//! the settings and packages it writes: no error, and none in the SDK,
//! whose types are its own source (packages/ts/src), so TypeScript checks
//! that source under the project's settings. A developer whose own code is
//! right once got fourteen errors, all in files they cannot change.
//!
//! The check runs in the projects other tests make (`check`): the starter
//! and the guide's app (`project_tests_first_app.zig`), and the example
//! shop's handlers (`project_tests.zig`). A developer's own mistake is
//! still an error, at their line (`mistake_check`).
//!
//! Imported by `project_tests.zig`: it is in its binary.

const std = @import("std");
const Shell = @import("shell.zig");

/// The project has no type error. Run once the SDK is in the project:
/// its first build puts it there.
pub fn check(shell: *Shell, project: []const u8) !void {
    const result = try tsc(shell, project);
    if (result.term == .Exited and result.term.Exited == 0) {
        return std.testing.expectEqualStrings("", result.stdout);
    }
    std.debug.print("\n{s}: tsc --noEmit: {}\n{s}{s}\n", .{
        project,
        result.term,
        result.stdout,
        result.stderr,
    });
    return error.ProjectHasTypeErrors;
}

/// A handler with a mistake of type in it: that error, at its line, and
/// nothing else.
pub fn mistake_check(shell: *Shell, project: []const u8) !void {
    const path = "src/mistaken.ts";
    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{
        .sub_path = path,
        .data =
        \\import type { RouteRequest } from "tigerweb-node";
        \\
        \\export function id_of(req: RouteRequest): number {
        \\  return req.params.id;
        \\}
        \\
        ,
    });
    defer dir.deleteFile(path) catch {};

    const result = try tsc(shell, project);
    try std.testing.expectEqualStrings(
        "src/mistaken.ts(4,3): error TS2322: " ++
            "Type 'string' is not assignable to type 'number'.\n",
        result.stdout,
    );
    try std.testing.expect(result.term.Exited != 0);
}

fn tsc(shell: *Shell, project: []const u8) !std.process.Child.RunResult {
    try shell.pushd(project);
    defer shell.popd();

    // `--no`: the project's own compiler, never one fetched. The types of
    // packages from the project's own `node_modules/` only: TypeScript
    // looks in every directory above it too, and this one is below the
    // repository's, whose packages a developer does not have.
    return shell.exec_raw("npx --no -- tsc --noEmit --typeRoots ./node_modules/@types", .{});
}
