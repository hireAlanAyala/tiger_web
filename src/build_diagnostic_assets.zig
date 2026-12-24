//! What the build says when it refuses a project's own files
//! (`client_assets.zig`): the words of every `asset` kind of
//! `build_diagnostic.zig`, gathered there with the others. The rules and
//! why each exists: `docs/plans/client-travel.md`, section 4, and
//! `framework/files.zig` for the limits.

const std = @import("std");
const diagnostic = @import("build_diagnostic.zig");
const files = @import("framework/files.zig");

const Text = diagnostic.Text;

fn error_text(title: []const u8, label: []const u8, why: []const u8, help: []const u8) Text {
    return .{ .title = title, .label = label, .why = why, .help = help, .related = "" };
}

/// Every extension the server has a content type for, as a sentence
/// lists them: `css, gif, ..., woff2`.
const extensions = extensions: {
    var list: []const u8 = "";
    for (files.content_types, 0..) |entry, index| {
        if (index > 0) list = list ++ ", ";
        list = list ++ entry.extension;
    }
    break :extensions list;
};

const address_why = "the build gives each file of `assets/` an address that holds the " ++
    "digest of its bytes, which a browser keeps for good, and rewrites the plain path to it";

pub const texts = .{
    // Not a project's file but the other file the server serves: the
    // engine's, checked whole before it is served
    // (`client_engine_check.zig`).
    .engine_file_refused = error_text(
        "the browser's file does not parse",
        "a browser stops here: {name}",
        "every page of the project loads one file, the engine and the project's handlers, " ++
            "bindings and scripts in it, and a browser that cannot parse it runs none of it; " ++
            "the build parses the file as it is served, whole, before it serves it",
        "the place is in no piece of the project's code that the build can name (an " ++
            "error in a piece is said at its handler file): read the line in " ++
            "`tigerweb/kissly.generated.js`; a comment above it, if there is one, names " ++
            "the handler file, line and column it came from",
    ),
    .asset_not_found = error_text(
        "a path under /assets/ that names no file",
        "`{name}` is not a file of `assets/`",
        address_why ++ "; a file that is not there has no address, and the server serves " ++
            "nothing at the plain path",
        "put the file in the project's `assets/` directory under this path, or correct " ++
            "the path: it is taken as written, capitals included (`/Assets/` names " ++
            "nothing)",
    ),
    .asset_path_query = error_text(
        "a query on a path under /assets/",
        "`{name}` has a `?`",
        address_why ++ "; a query that told one version of a file from another has " ++
            "nothing left to do, and the server serves a file at its whole address only",
        "write the path without the `?` and what follows it; a `#fragment` is kept",
    ),
    .asset_url_outside = error_text(
        "a stylesheet names a file outside assets/",
        "`{name}` leaves `assets/`",
        "the server serves the files of the project's `assets/` directory and no other; " ++
            "a relative path is read from the stylesheet's own place, and this one climbs " ++
            "out of the directory",
        "move the file under `assets/` and name it from there, by a relative path or by " ++
            "`/assets/...`",
    ),
    .asset_path_escaped = error_text(
        "a path under /assets/ that is not written as it is read",
        "a browser reads `{name}` as a path of `assets/`",
        address_why ++ ", replacing the path's bytes where they are written; so it " ++
            "takes a path written as a browser asks for it, with no escape or character " ++
            "reference, no `\\`, no `.` or `..` part past the first of a relative path, " ++
            "and no white space in or round it",
        "write the path plainly, from `/assets/` to the file's extension (in a " ++
            "stylesheet a relative path does too), in quotes where CSS would want an " ++
            "escape",
    ),
    .asset_path_built = error_text(
        "a path under /assets/ put together when the page is made",
        "`{name}` is a path only once its parts are joined",
        address_why ++ "; a path with a `${}` in it or beside it, or a string that is " ++
            "a part of one, names no file the build can find, and the server serves " ++
            "nothing at the plain path it becomes",
        "write each file's path whole, as a string of its own, and choose among the " ++
            "strings: `${dark ? \"/assets/dark.css\" : \"/assets/light.css\"}`; a string " ++
            "that is a whole path is rewritten wherever it is used",
    ),
    .asset_path_in_code = error_text(
        "a path under /assets/ in code",
        "`{name}` is in code, where the build rewrites no path",
        address_why ++ "; the code of a handler attribute, a `{{ }}`, a `<script>` or " ++
            "`page.run()` reaches the browser as it is written, and the server serves nothing " ++
            "at the plain path",
        "name the file in the markup, in an attribute the code reads " ++
            "(`data-src=\"/assets/...\"` is rewritten), or give the code the path as a " ++
            "value: a string that is the whole path and nothing else is rewritten",
    ),
    .asset_path_left = error_text(
        "a path under /assets/ where the build rewrites none",
        "`{name}` is not rewritten here",
        address_why ++ ", where the path stands whole and a browser takes a URL; here " ++
            "it is a part of something else (a string of other text, a CSS value outside " ++
            "`url()`, a word after a `=` or a `(`), and would reach the browser as written",
        "write the path where it is read as one: alone in an attribute's value or as " ++
            "one of a `srcset`'s; in CSS in `url(\"...\")`, `@import \"...\"` or " ++
            "`image-set(\"...\")`; or as a string that holds the path and nothing else. " ++
            "Text a visitor reads, between tags, may name any path",
    ),
    .asset_cycle = error_text(
        "stylesheets that name each other in a circle",
        "{name}",
        "a stylesheet's address holds the digest of its bytes, and its bytes hold the " ++
            "addresses of the files it names; in a circle each address would have to hold " ++
            "the other's",
        "move what the stylesheets share into one that both import and that imports " ++
            "neither",
    ),
    .asset_extension_unknown = error_text(
        "a file of assets/ the server has no content type for",
        "its extension is {name}",
        "the content type tells a browser what to do with a file, so the server never " ++
            "guesses it: it has a fixed table of extensions, and the build takes no file " ++
            "outside it",
        "the extensions are " ++ extensions ++ ", in lowercase; a file that is not for a " ++
            "browser does not belong in `assets/`, and a name that begins with a dot is " ++
            "passed over",
    ),
    .asset_too_large = error_text(
        "a file of assets/ is too large",
        std.fmt.comptimePrint(
            "{{name}} bytes; the most is {d} ({d} MiB)",
            .{ files.file_size_max, files.file_size_max / (1024 * 1024) },
        ),
        "a file is compiled into the server and sent whole from its memory; a larger one " ++
            "wants ranges and downloads that resume, which a server made for files gives",
        "make the file smaller, or serve it from a store made for files and name it by " ++
            "its whole URL, which the build leaves as written",
    ),
    .assets_too_large = error_text(
        "the files of assets/ are too large together",
        std.fmt.comptimePrint(
            "with this file they pass {d} bytes ({d} MiB): {{name}} in all",
            .{ files.files_size_max, files.files_size_max / (1024 * 1024) },
        ),
        "every file is compiled into the server: together they are what the files add " ++
            "to its binary, to its memory, and to every build",
        "take out what no page loads, or serve the largest files from a store made for " ++
            "files and name them by their whole URLs",
    ),
    .assets_too_many = error_text(
        "too many files in assets/",
        std.fmt.comptimePrint(
            "the project has more than {d} files",
            .{files.assets_max},
        ),
        "the server finds a file by its address in a table compiled into it; a project " ++
            "with more files than this is serving a tree, which a server made for files " ++
            "does",
        "keep in `assets/` what the project's pages load",
    ),
    .asset_name_refused = error_text(
        "a file of assets/ whose name an address cannot hold as written",
        "a name holds letters, digits, `.`, `_` and `-`",
        "the file's name is part of its address, which markup and stylesheets hold as " ++
            "written; a space or any other character is written differently in a URL, in " ++
            "an attribute and in a stylesheet, and the build would have to guess which",
        "rename the file, and name it by its new path",
    ),
    .asset_name_too_long = error_text(
        "a file of assets/ whose address is too long",
        std.fmt.comptimePrint(
            "its address would be {{name}} bytes; the most is {d}",
            .{files.path_size_max},
        ),
        "the address is the path under `assets/` and the digest; the server holds a " ++
            "request's address and its answer's headers in fixed room",
        "shorten the file's name or the directories above it",
    ),
    .asset_not_file = error_text(
        "something in assets/ that is not a file",
        "a link, or something else that is not a file",
        "the build compiles the bytes of each file of `assets/` into the server; it " ++
            "follows no link, which may lead outside the project or back into it",
        "put the file itself in `assets/`",
    ),
    .asset_unreadable = error_text(
        "a file of assets/ the build cannot read",
        "the system refused: {name}",
        "the build compiles the bytes of every file of `assets/` into the server, so " ++
            "it reads each; a file it left out would be missing from the server with " ++
            "no word",
        "let the build read the file and the directories above it (their permissions), " ++
            "or take it out of `assets/`",
    ),
    .assets_not_directory = error_text(
        "`assets` is not a directory",
        "a file or a link, where the project's directory of files goes",
        "the build compiles the files of the project's `assets/` directory into the " ++
            "server; it follows no link, which may lead outside the project",
        "make `assets` a directory of the project and put the files in it, or remove it",
    ),
    .asset_directory_too_deep = error_text(
        "a directory of assets/ too deep for a file in it to be served",
        std.fmt.comptimePrint(
            "its path is longer than {d} bytes, so no file in it can have an address of " ++
                "{d} bytes or fewer",
            .{ files.directory_size_max, files.path_size_max },
        ),
        "a file's address is `/assets/`, its path, the digest and its extension; the build " ++
            "lists no directory that could hold no file it would serve, so a tree nested " ++
            "without end cannot hold it up",
        "move the files it holds nearer `assets/`, or take the directory out of `assets/`",
    ),
    .assets_too_many_directories = error_text(
        "too many directories in assets/",
        std.fmt.comptimePrint(
            "listing this directory, the build found more than {d} directories under " ++
                "`assets/`",
            .{files.assets_directories_max},
        ),
        "the build lists every directory of `assets/` to find the files it compiles into " ++
            "the server, and stops at a bound so that a tree no page loads cannot hold it " ++
            "up; a page's files sit in a few directories",
        "keep in `assets/` what the project's pages load; a tree of anything else (a " ++
            "build's output, a package's files) goes beside it, not in it",
    ),
    .assets_too_many_entries = error_text(
        "too many entries in assets/",
        std.fmt.comptimePrint(
            "listing this directory, the build was given more than {d} entries of " ++
                "`assets/`: files, directories, links and hidden files alike",
            .{files.assets_entries_max},
        ),
        "the build is given every entry of each directory it lists, hidden ones too, " ++
            "which it skips; it stops at a bound so that a directory of things no page " ++
            "loads cannot hold it up",
        "take out of `assets/` what no page loads: a hidden directory is never listed, " ++
            "but each hidden file is an entry",
    ),
};
