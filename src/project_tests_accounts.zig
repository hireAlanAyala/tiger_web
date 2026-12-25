//! Project tests: two accounts made on one browser, end to end.
//!
//! The example shop's login (`examples/ecommerce-ts/handlers/`,
//! `request_login_code.ts` and `verify_login_code.ts`) makes an account
//! the first time an email signs in. The account's id is its own and
//! not the browser's: with the browser's, the second email to sign up
//! there broke the table's primary key, and never could.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;
const cookie_user = project_tests.cookie_user;
const cookie_visitor = project_tests.cookie_visitor;

const emails = [_][]const u8{ "first@example.com", "second@example.com" };

// One browser signs up each email, then signs in again as each: every
// time as the account of that email, and out in between.
test "example shop: two emails sign up on one browser, and each signs in again as itself" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const first = try dev.request_with_cookie(.GET, "/login", null, null);
    try first.response.expect_ok();
    var cookie = first.set_cookie orelse return error.TestUnexpectedResult;
    const visitor = try shell.fmt("{s}", .{cookie_visitor(cookie)});

    var users: [emails.len][]const u8 = undefined;
    for (0..2) |round| {
        for (emails, &users) |email, *user| {
            cookie = try project_tests.login(&dev, shell, project, email, cookie);
            // The same browser throughout.
            try std.testing.expectEqualStrings(visitor, cookie_visitor(cookie));
            if (round == 0) {
                user.* = try shell.fmt("{s}", .{cookie_user(cookie)});
            } else {
                try std.testing.expectEqualStrings(user.*, cookie_user(cookie));
            }

            // The page reads the account by the cookie's user.
            const page = try dev.request_with_cookie(.GET, "/login", null, cookie);
            try page.response.expect_ok();
            const signed_in = try shell.fmt(
                "<div data-user=\"{s}\">Signed in as {s}</div>",
                .{ user.*, email },
            );
            try std.testing.expect(std.mem.indexOf(u8, page.response.body, signed_in) != null);

            const out = try dev.request_with_cookie(.POST, "/logout", null, cookie);
            try out.response.expect_ok();
            cookie = out.set_cookie orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("0" ** 32, cookie_user(cookie));
        }
    }

    // Two accounts, neither the browser.
    try std.testing.expect(!std.mem.eql(u8, users[0], users[1]));
    for (users) |user| {
        try std.testing.expect(!std.mem.eql(u8, user, visitor));
        try std.testing.expect(!std.mem.eql(u8, user, "0" ** 32));
    }
}
