//! The files a server serves: the ones compiled into it, and no others
//! (`docs/plans/client-travel.md`, section 4). The browser engine's one
//! file and the files of a project's `assets/` directory are embedded
//! when the project's server is compiled, and each is served at an
//! address that holds the digest of its bytes:
//!
//!     /kissly-<digest>.js                     the engine's file
//!     /assets/<path>.<digest>.<extension>     a project's file
//!
//! so a browser may keep it for ever (`cache_control`) and an address
//! never names other bytes. No file is read at run time and no path is
//! taken from a request: a request's path is looked up, whole, in the
//! table the build wrote (`find`).
//!
//! Pure: no server and no connection. The table's type and its limits,
//! which the build holds a project to (`src/client_assets.zig`) and the
//! binding checks again at compile time (`check`, from `src/app.zig`);
//! the content types, by extension; the lookup; the response's headers;
//! and the check a server makes of its own files when it starts
//! (`verify`). The server's side is `server_files.zig`, the
//! connection's `connection_files.zig`.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const http = @import("http.zig");

/// One file of the table: the project file gives them
/// (`files(comptime File: type)`), sorted by address.
pub const File = struct {
    /// The address, whole, as a request line holds it.
    path: []const u8,
    /// The `Content-Type` header's value.
    content_type: []const u8,
    /// The digest of `bytes` (`digest_of`), which `path` holds as 32
    /// hex digits.
    digest: u128,
    /// Memory the binary holds for its whole life.
    bytes: []const u8,
};

/// The most bytes of one file. What it bounds: one response's body,
/// which is sent from memory the binary already holds, so no buffer
/// depends on it; the bound is on what a page should make a browser
/// fetch in one piece. Why 4 MiB: a font is 20 to 200 KiB, a
/// stylesheet or a library under 1 MiB, a photograph prepared for a
/// page under 2 MiB; what is larger (video, downloads) wants ranges
/// and a server made for files, which this is not. An excess: the
/// build refuses the file by name with both sizes (`asset_too_large`);
/// a project file written by hand fails to compile (`check`).
pub const file_size_max = 4 * 1024 * 1024;

/// The most bytes of a project's files together (the engine's file is
/// not counted: it is the framework's, about 80 KiB). What it bounds:
/// what the files add to the server's binary and to its resident
/// memory once every one has been sent. Why 16 MiB: four files of the
/// largest size, or a few hundred of an ordinary one; a development
/// build embeds them again at every build, and 16 MiB adds well under a
/// second to it. An excess: the build refuses, with the sizes
/// (`assets_too_large`); `check` again at compile time.
pub const files_size_max = 16 * 1024 * 1024;

/// The most files in the table, the engine's included. What it bounds:
/// the lookup (a binary search: 10 comparisons of a path at 1,024) and
/// the build's loops over a project's files. Why 1,024: 16 MiB in all
/// is 16 KiB a file at this count, the size of a small icon; a project
/// with more files than that is serving a tree, not a page's files. An
/// excess: the build refuses (`assets_too_many`); `check` again.
pub const files_max = 1024;

/// The most files of a project's `assets/`: the table less the one
/// place kept for the engine's file, whether or not the project has
/// client syntax, so that adding a first handler attribute to a page
/// never takes a file's place.
pub const assets_max = files_max - 1;

/// The longest address. What it bounds: the response's `Content-Type`
/// and the address fit the header reserve and a request line fits the
/// parser's header limit with room for its other headers. Why 256: a
/// path under `assets/` of 200 bytes is deeper than any tree of a
/// page's files, and the digest and the prefix add 42.
pub const path_size_max = 256;

/// The most directories under a project's `assets/` the build lists,
/// `assets/` itself not counted. What it bounds: the build's walk of
/// `assets/` (`annotation_files.zig`), its list of directories still to
/// be listed and the system calls that list them, which the count of
/// files alone does not: empty directories hold no file. Why 4,096:
/// four for each file the table holds, so that every file can be in a
/// directory of its own with room for the directories above them; a
/// page's files sit in a few directories (`css/`, `fonts/`, `images/`).
/// An excess: the build stops listing and refuses
/// (`assets_too_many_directories`), naming the directory it was
/// listing. Only the build checks it: the server never sees a
/// directory.
pub const assets_directories_max = 4 * files_max;

/// The most entries of `assets/` and the directories under it that the
/// build is given while listing them: files, directories, links and
/// hidden files alike. What it bounds: the rest of the walk's work, the
/// entries it is given and skips (hidden ones, which are never served)
/// as well as those it reads. Why 16,384: the files of the table
/// (1,023) and the most directories (4,096), each also an entry of the
/// directory above it, leave room for two hidden files (a `.gitkeep`, a
/// `.DS_Store`) beside every one of those directories; each entry is a
/// part of a directory read and at most one `stat`, milliseconds in
/// all. An excess: the build stops listing and refuses
/// (`assets_too_many_entries`), naming the directory it was listing.
/// Only the build checks it.
pub const assets_entries_max = 4 * assets_directories_max;

comptime {
    assert(assets_entries_max >= assets_max + assets_directories_max * 3);
}

pub const engine_prefix = "/kissly-";
pub const engine_suffix = ".js";
pub const assets_prefix = "/assets/";
pub const digest_hex_size = 32;

/// A year, and never asked for again: the address holds the digest of
/// the bytes, so the bytes at an address never change.
pub const cache_control = "public, max-age=31536000, immutable";

/// The content type of each extension the build takes (lowercase). A
/// file of any other extension is refused by the build, which lists
/// these: the type decides what a browser does with a file, so it is
/// never guessed. No HTML: a document is a render's, under the policy.
/// No web manifest: it names its icons by paths inside JSON, which the
/// build does not rewrite, so they would name no address.
pub const content_types = [_]struct { extension: []const u8, content_type: []const u8 }{
    .{ .extension = "avif", .content_type = "image/avif" },
    .{ .extension = "css", .content_type = "text/css; charset=utf-8" },
    .{ .extension = "gif", .content_type = "image/gif" },
    .{ .extension = "ico", .content_type = "image/x-icon" },
    .{ .extension = "jpeg", .content_type = "image/jpeg" },
    .{ .extension = "jpg", .content_type = "image/jpeg" },
    .{ .extension = "js", .content_type = "text/javascript; charset=utf-8" },
    .{ .extension = "json", .content_type = "application/json; charset=utf-8" },
    .{ .extension = "map", .content_type = "application/json; charset=utf-8" },
    .{ .extension = "mjs", .content_type = "text/javascript; charset=utf-8" },
    .{ .extension = "otf", .content_type = "font/otf" },
    .{ .extension = "png", .content_type = "image/png" },
    .{ .extension = "svg", .content_type = "image/svg+xml" },
    .{ .extension = "ttf", .content_type = "font/ttf" },
    .{ .extension = "txt", .content_type = "text/plain; charset=utf-8" },
    .{ .extension = "webp", .content_type = "image/webp" },
    .{ .extension = "woff", .content_type = "font/woff" },
    .{ .extension = "woff2", .content_type = "font/woff2" },
};

pub const engine_content_type = content_type_of("js").?;

/// The content type of a file whose name ends `.<extension>`, compared
/// as written: the build takes lowercase extensions only.
pub fn content_type_of(extension: []const u8) ?[]const u8 {
    for (content_types) |entry| {
        if (std.mem.eql(u8, entry.extension, extension)) return entry.content_type;
    }
    return null;
}

/// The digest of a file's bytes: the first 16 bytes of SHA-256, most
/// significant first, as the engine's build is (`kissly.zig`,
/// `client_build.zig`).
pub fn digest_of(bytes: []const u8) u128 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.mem.readInt(u128, hash[0..16], .big);
}

pub fn digest_hex(digest: u128) [digest_hex_size]u8 {
    var hex: [digest_hex_size]u8 = undefined;
    const digits = "0123456789abcdef";
    for (&hex, 0..) |*digit, index| {
        const shift: u7 = @intCast(4 * (digest_hex_size - 1 - index));
        digit.* = digits[@as(u4, @truncate(digest >> shift))];
    }
    return hex;
}

/// The engine's address for `build`.
pub fn engine_path(build: u128) [engine_prefix.len + digest_hex_size + engine_suffix.len]u8 {
    return (engine_prefix ++ digest_hex(build) ++ engine_suffix).*;
}

/// The address of the project's file `assets/<relative>` whose bytes
/// have `digest`: the digest goes before the extension, which stays
/// last so that the name still says what the file is. `relative` has an
/// extension (the build refused it otherwise).
pub fn asset_path(buffer: *[path_size_max]u8, relative: []const u8, digest: u128) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, relative, '.').?;
    assert(dot > 0);
    assert(dot + 1 < relative.len);
    assert(asset_path_size(relative) <= path_size_max);
    var stream = std.io.fixedBufferStream(buffer);
    stream.writer().print("{s}{s}.{s}{s}", .{
        assets_prefix,
        relative[0..dot],
        digest_hex(digest),
        relative[dot..],
    }) catch unreachable;
    return stream.getWritten();
}

pub fn asset_path_size(relative: []const u8) usize {
    return assets_prefix.len + relative.len + 1 + digest_hex_size;
}

/// The shortest name a served file can have: one character, a dot and
/// the shortest extension of `content_types`.
pub const file_name_size_min = file_name_size_min: {
    var extension_size_min: usize = std.math.maxInt(usize);
    for (content_types) |entry| {
        extension_size_min = @min(extension_size_min, entry.extension.len);
    }
    break :file_name_size_min 1 + ".".len + extension_size_min;
};

/// The longest path under `assets/` of a directory that can hold a file
/// the build serves: a longer one gives even the shortest name in it an
/// address over `path_size_max`. Not a limit of its own but
/// `path_size_max` read for a directory: the build lists no directory
/// past it (`asset_directory_too_deep`), which bounds how deep it walks.
pub const directory_size_max = path_size_max - asset_path_size("") - "/".len - file_name_size_min;

comptime {
    // The deepest file a directory of the longest path can hold has an
    // address of exactly the longest; one byte more and it has none.
    const deepest = "d" ** directory_size_max ++ "/f.js";
    assert(file_name_size_min == "f.js".len);
    assert(asset_path_size(deepest) == path_size_max);
}

/// A byte an address may hold: what a request line carries as written
/// and a markup literal of any quoting holds unescaped.
pub fn path_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '/' or char == '.' or char == '_' or
        char == '-';
}

/// The table of a project, checked when its server is compiled: what
/// the build wrote, and what a project file written by hand must be.
/// `engine_build` is the project's (`src/app.zig`): zero when its pages
/// do not use the engine.
pub fn check(comptime files: []const File, comptime engine_build: u128) void {
    comptime {
        @setEvalBranchQuota(files_max * path_size_max * 64);
        if (files.len > files_max) {
            @compileError(std.fmt.comptimePrint(
                "the project has {d} files to serve, and the most is {d}",
                .{ files.len, files_max },
            ));
        }
        var engines: usize = 0;
        var assets_size: usize = 0;
        for (files, 0..) |file, index| {
            if (file.path.len > path_size_max) {
                @compileError("the address of a file is too long: " ++ file.path);
            }
            for (file.path) |char| {
                if (!path_char(char)) @compileError("a file's address holds a byte that " ++
                    "is not a letter, a digit or one of / . _ - : " ++ file.path);
            }
            if (index > 0 and !std.mem.lessThan(u8, files[index - 1].path, file.path)) {
                @compileError("the files are not sorted by address, or one is there twice: " ++
                    file.path);
            }
            if (file.bytes.len > file_size_max) {
                @compileError(std.fmt.comptimePrint(
                    "{s} is {d} bytes, and a file is at most {d}",
                    .{ file.path, file.bytes.len, file_size_max },
                ));
            }
            if (file.content_type.len == 0) @compileError("no content type: " ++ file.path);
            for (file.content_type) |char| {
                if (char < ' ' or char > '~') @compileError("a content type that is not " ++
                    "printable ASCII: " ++ file.path);
            }
            if (std.mem.indexOf(u8, file.path, &digest_hex(file.digest)) == null) {
                @compileError("the address does not hold the file's digest: " ++ file.path);
            }
            if (std.mem.startsWith(u8, file.path, engine_prefix)) {
                engines += 1;
                if (file.digest != engine_build or
                    !std.mem.eql(u8, file.path, &engine_path(engine_build)))
                {
                    @compileError("the engine's file is not at the address of the " ++
                        "project's engine_build: " ++ file.path);
                }
            } else if (std.mem.startsWith(u8, file.path, assets_prefix)) {
                assets_size += file.bytes.len;
            } else {
                @compileError("a file is served under " ++ engine_prefix ++ " or " ++
                    assets_prefix ++ ": " ++ file.path);
            }
        }
        if (assets_size > files_size_max) {
            @compileError(std.fmt.comptimePrint(
                "the project's files are {d} bytes in all, and the most is {d}",
                .{ assets_size, files_size_max },
            ));
        }
        if (engine_build == 0 and engines != 0) {
            @compileError("the project has the engine's file and no engine_build");
        }
        if (engine_build != 0 and engines != 1) {
            @compileError("the project has an engine_build and not the engine's file");
        }
    }
}

/// Whether `path` could be a file's address at all: the two prefixes
/// every address has (`check`). The one test an ordinary request pays.
pub fn prefixed(path: []const u8) bool {
    comptime assert(engine_prefix.len == assets_prefix.len);
    if (path.len < engine_prefix.len) return false;
    // Told apart by their second byte, so most paths stop at it.
    if (path[1] != engine_prefix[1] and path[1] != assets_prefix[1]) return false;
    return std.mem.eql(u8, path[0..engine_prefix.len], engine_prefix) or
        std.mem.eql(u8, path[0..assets_prefix.len], assets_prefix);
}

/// The file at `path`, the whole of a request's path (a query is part
/// of it: an address with one is no file's). A binary search of the
/// sorted table.
pub fn find(files: []const File, path: []const u8) ?*const File {
    assert(files.len <= files_max);
    if (!prefixed(path)) return null;
    var low: usize = 0;
    var high: usize = files.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        switch (std.mem.order(u8, files[middle].path, path)) {
            .eq => return &files[middle],
            .lt => low = middle + 1,
            .gt => high = middle,
        }
    }
    return null;
}

/// The most bytes of a file's response before its body.
pub const header_size_max = status_line.len +
    "Content-Type: ".len + content_type_size_max + "\r\n".len +
    "Content-Length: ".len + 7 + "\r\n".len +
    cache_line.len + nosniff_line.len + sandbox_line.len + close_line.len + "\r\n".len;

// The headers of a file's answer, every one, and why each is there:
//
// | Header                            | Why                                   |
// |-----------------------------------|---------------------------------------|
// | `Content-Type`                    | From the extension, by the fixed      |
// |                                   | table: what a browser does with the   |
// |                                   | file, never guessed.                  |
// | `Content-Length`                  | The body's exact size: the connection |
// |                                   | is kept, and the next answer follows. |
// | `Cache-Control: ... immutable`    | The address holds the digest of the   |
// |                                   | bytes, so the bytes at it never       |
// |                                   | change: kept a year, never asked for  |
// |                                   | again.                                |
// | `X-Content-Type-Options: nosniff` | A file is what its type says and      |
// |                                   | nothing a browser guesses: a script   |
// |                                   | only when it is sent as one.          |
// | `Content-Security-Policy: sandbox`| A file opened as a document of its    |
// |                                   | own (an SVG's address in the address  |
// |                                   | bar, a link to it) runs no script and |
// |                                   | has an origin of its own: it cannot   |
// |                                   | act as the site on its visitor. It    |
// |                                   | changes nothing for a file a page     |
// |                                   | loads: the policy of a stylesheet, an |
// |                                   | image, a font or a script is its      |
// |                                   | page's, not its own answer's.         |
// | `Connection: close`               | Only when the request asked for it.   |
//
// No cookie and no `Vary`: a file is nobody's, the same for every
// visitor. No `ETag` or `Last-Modified`: an address is never asked for
// again, so nothing is revalidated.
const content_type_size_max = 64;
const status_line = "HTTP/1.1 200 OK\r\n";
const cache_line = "Cache-Control: " ++ cache_control ++ "\r\n";
const nosniff_line = "X-Content-Type-Options: nosniff\r\n";
const sandbox_line = "Content-Security-Policy: sandbox\r\n";
const close_line = "Connection: close\r\n";

comptime {
    assert(header_size_max <= http.send_buf_max);
    // Seven digits hold the largest Content-Length.
    assert(file_size_max < 10_000_000);
    for (content_types) |entry| assert(entry.content_type.len <= content_type_size_max);
    // Sorted, no extension twice: the list a refusal prints.
    for (content_types[1..], content_types[0 .. content_types.len - 1]) |entry, before| {
        assert(std.mem.lessThan(u8, before.extension, entry.extension));
    }
}

/// The response's status line and headers for `file`, into `buffer`:
/// the headers of the table above, and `Connection: close` when the
/// connection is not kept. No cookie: a file is
/// nobody's. Returns the bytes written.
pub fn header_write(buffer: []u8, file: *const File, keep_alive: bool) u32 {
    assert(buffer.len >= header_size_max);
    assert(file.bytes.len <= file_size_max);
    assert(file.content_type.len > 0);
    assert(file.content_type.len <= content_type_size_max);
    var stream = std.io.fixedBufferStream(buffer);
    const writer = stream.writer();
    writer.writeAll(status_line) catch unreachable;
    writer.writeAll("Content-Type: ") catch unreachable;
    writer.writeAll(file.content_type) catch unreachable;
    writer.writeAll("\r\nContent-Length: ") catch unreachable;
    var digits: [10]u8 = undefined;
    writer.writeAll(stdx.format_u32(&digits, @intCast(file.bytes.len))) catch unreachable;
    writer.writeAll("\r\n" ++ cache_line ++ nosniff_line ++ sandbox_line) catch unreachable;
    if (!keep_alive) writer.writeAll(close_line) catch unreachable;
    writer.writeAll("\r\n") catch unreachable;
    assert(stream.pos > 0);
    assert(stream.pos <= header_size_max);
    return @intCast(stream.pos);
}

/// The first file whose bytes are not the ones its address was made
/// from, or null: what a server asks of its own table when it starts,
/// before it serves anything. The build made each address from the
/// bytes it wrote beside the project file; the compiler embedded what
/// was there when it ran. If the two differ (a generated file edited,
/// or replaced between the build's two steps) a browser would keep the
/// wrong bytes for a year under an address that says otherwise.
/// Hashes every file once: 16 MiB takes about 10 ms.
pub fn verify(files: []const File) ?*const File {
    assert(files.len <= files_max);
    for (files) |*file| {
        if (digest_of(file.bytes) != file.digest) return file;
    }
    return null;
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

fn test_file(comptime path: []const u8, comptime bytes: []const u8) File {
    return .{
        .path = path,
        .content_type = content_type_of("css").?,
        .digest = 0,
        .bytes = bytes,
    };
}

test "files: find takes a whole address and nothing else" {
    const table = [_]File{
        test_file("/assets/a.00000000000000000000000000000000.css", "a"),
        test_file("/assets/b/c.00000000000000000000000000000000.css", "c"),
        test_file("/kissly-00000000000000000000000000000000.js", "k"),
    };
    for (&table) |*file| try testing.expectEqual(@as(?*const File, file), find(&table, file.path));
    const absent = [_][]const u8{
        "/",
        "/a",
        "/assets/",
        "/assets/a.css",
        "/assets/a.00000000000000000000000000000000.css?v=1",
        "/assets/a.00000000000000000000000000000000.cs",
        "/assets/a.00000000000000000000000000000000.csss",
        "/kissly-00000000000000000000000000000001.js",
        "/kissly-.js",
        "/kissly",
        "/zzz",
    };
    for (absent) |path| try testing.expectEqual(@as(?*const File, null), find(&table, path));
    try testing.expectEqual(@as(?*const File, null), find(&.{}, table[0].path));
}

test "files: prefixed is the two prefixes" {
    try testing.expect(prefixed("/kissly-x"));
    try testing.expect(prefixed("/assets/x"));
    try testing.expect(prefixed("/assets/"));
    try testing.expect(!prefixed("/assets"));
    try testing.expect(!prefixed("/kissly_"));
    try testing.expect(!prefixed("/asserts/"));
    try testing.expect(!prefixed("/"));
    try testing.expect(!prefixed("/k"));
}

test "files: the address of a project's file" {
    var buffer: [path_size_max]u8 = undefined;
    try testing.expectEqualStrings(
        "/assets/app.000000000000000000000000000000ff.css",
        asset_path(&buffer, "app.css", 0xff),
    );
    try testing.expectEqualStrings(
        "/assets/fonts/inter.min.0123456789abcdef0011223344556677.woff2",
        asset_path(&buffer, "fonts/inter.min.woff2", 0x0123456789abcdef0011223344556677),
    );
    try testing.expectEqualStrings(
        "/kissly-0123456789abcdef0011223344556677.js",
        &engine_path(0x0123456789abcdef0011223344556677),
    );
}

test "files: the headers of a response" {
    var buffer: [header_size_max]u8 = undefined;
    const file: File = .{
        .path = "/kissly-00000000000000000000000000000000.js",
        .content_type = engine_content_type,
        .digest = 0,
        .bytes = "0123456789",
    };
    try testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/javascript; charset=utf-8\r\n" ++
            "Content-Length: 10\r\n" ++
            "Cache-Control: public, max-age=31536000, immutable\r\n" ++
            "X-Content-Type-Options: nosniff\r\n" ++
            "Content-Security-Policy: sandbox\r\n" ++
            "\r\n",
        buffer[0..header_write(&buffer, &file, true)],
    );
    const closed = buffer[0..header_write(&buffer, &file, false)];
    try testing.expect(std.mem.endsWith(u8, closed, "sandbox\r\nConnection: close\r\n\r\n"));
    try testing.expect(std.mem.indexOf(u8, closed, "Set-Cookie") == null);
}

test "files: verify names the file whose bytes are not its address's" {
    const good: File = .{
        .path = "/assets/a.css",
        .content_type = "text/css",
        .digest = digest_of("body{}"),
        .bytes = "body{}",
    };
    var changed = good;
    changed.bytes = "body{ }";
    try testing.expectEqual(@as(?*const File, null), verify(&.{ good, good }));
    const table = [_]File{ good, changed };
    try testing.expectEqual(@as(?*const File, &table[1]), verify(&table));
    // The digest is SHA-256's first half, most significant byte first.
    try testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb924",
        &digest_hex(digest_of("")),
    );
}
