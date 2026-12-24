//! The server's side of the files it serves (`files.zig`,
//! `docs/plans/client-travel.md`, section 4): the browser engine's one
//! file and the project's own, compiled into the binary
//! (`App.files`), each at an address that holds the digest of its bytes.
//!
//! `respond` is asked first of every request, before it is anyone's: a
//! GET or a HEAD whose whole path is a file's address is answered from
//! the binary's memory (`Connection.file`), with no cross-site check, no
//! visitor and no cookie, no slot, no sidecar and no CALL, on a
//! connection that is kept if the request asked. Every other request is
//! left to the routes: an address of the files' shape that names no
//! file (another digest, an old build's) gets what an unmapped address
//! gets.
//!
//! A HEAD is answered here whatever its path: a file's headers, or the
//! unmapped answer's headers. No route answers one.
//!
//! A plain `/assets/...` path is never served: a page or a stylesheet
//! names a file by its plain path and the build rewrites it to the
//! address with the digest, or refuses the build where it cannot
//! (`client_assets.zig`). So a plain path that reaches the server was
//! put together from parts none of which names `/assets/` whole, or by
//! code in the browser. It gets the unmapped answer, and in development
//! (`Server.failure_development`) the log says what to do.
//!
//! Its own file because `server.zig` is near the blob limit. Functions
//! that take the server (`Server.Files`), as `server_answers.zig`'s do.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const files = @import("files.zig");
const marks = @import("marks.zig");
// The server's scope: these lines are the server's, wherever they are.
const log = marks.wrap_log(std.log.scoped(.server));

pub fn ServerFilesType(comptime App: type, comptime Server: type) type {
    return struct {
        const Connection = @typeInfo(@FieldType(Server, "connections")).pointer.child;

        comptime {
            files.check(App.files, App.engine_build);
        }

        /// Answer the ready request on `conn` if it is a file's or a
        /// HEAD: true when it was answered. `parsed` is the request as
        /// `http.parse_request` read it.
        pub fn respond(server: *const Server, conn: *Connection, parsed: anytype) bool {
            assert(conn.state == .ready);
            if (parsed.head) assert(parsed.method == .get);
            // Before the request is anyone's.
            assert(conn.identity == null);
            if (parsed.method != .get) return false;
            if (App.files.len > 0) {
                if (files.find(App.files, parsed.path)) |file| {
                    const header_len = files.header_write(&conn.send_buf, file, conn.keep_alive);
                    const body: []const u8 = if (parsed.head) &.{} else file.bytes;
                    Connection.file.respond(conn, header_len, body);
                    return true;
                }
            }
            if (std.mem.startsWith(u8, parsed.path, files.assets_prefix)) {
                plain_path_report(server, parsed.path);
            }
            if (!parsed.head) return false;
            log.mark.warn("unmapped request: HEAD {s} fd={d}", .{ parsed.path, conn.fd });
            const response = unmapped_head;
            stdx.copy_disjoint(.exact, u8, conn.send_buf[0..response.len], response);
            conn.keep_alive = false;
            conn.set_response(0, response.len);
            return true;
        }

        /// What a GET of an unmapped address is answered with
        /// (`Server.unmapped_response`), without its body: its headers
        /// state no length, and the connection closes.
        const unmapped_head = "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/plain\r\n" ++
            "Connection: close\r\n" ++
            "\r\n";

        /// A path under `/assets/` that is no file's address. In
        /// development the log says why, once a request: a server that
        /// users reach says nothing more than for any unmapped address
        /// (the caller's line), so that a scan of the address space
        /// writes one line a request, not two.
        fn plain_path_report(server: *const Server, path: []const u8) void {
            if (server.failure_development == null) return;
            log.mark.warn("{s} is not served: a project's file is served only at the " ++
                "address the build gives it, and the build rewrites a path where it is " ++
                "written whole (src=\"/assets/app.css\", url(\"/assets/a.png\") in a " ++
                "stylesheet, a <style> or a style attribute, or a string that is the " ++
                "path and nothing else). This path was put together when the page was " ++
                "made or in the browser, from parts the build could not read as one, " ++
                "or it is the address of an earlier build: write each file's path " ++
                "whole, and choose among the whole paths", .{path});
        }
    };
}
