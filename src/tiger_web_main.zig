//! Root file of the `tiger-web` server binary.
//!
//! The server is in the `tiger_web` module (`main.zig`); this file is
//! only where the binary starts. TigerBeetle's shape: its binary's
//! root imports `vsr` by name. It is a separate file because a file
//! cannot belong to two modules: the framework's files are the module
//! a project's Zig handlers import, so no binary's root may also reach
//! them by path.

const tiger_web = @import("tiger_web");

pub const std_options = tiger_web.main.std_options;

pub fn main() !void {
    return tiger_web.main.main();
}
