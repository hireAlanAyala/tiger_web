//! A project's own files (`docs/plans/client-travel.md`, section 4): the
//! files of its `assets/` directory, each served at an address that
//! holds the digest of its bytes (`framework/files.zig`), and the build's
//! rewrite of the plain paths that name them. Pure: the files are given
//! as bytes (`annotation_files.zig` reads them), and what is refused is
//! returned for the caller to say in the build's words.
//!
//! The rules.
//!
//! - A file's address is `/assets/<path>.<digest>.<extension>`: its path
//!   under `assets/`, the digest of the bytes served before its
//!   extension. Its content type is its extension's, from a fixed table
//!   (`files.content_types`); any other extension is refused. Its name
//!   holds letters, digits, `.`, `_`, `-` and `/`: what an address
//!   carries as written. A name any part of which begins with a dot is
//!   not a project's file (`.DS_Store`, `.gitkeep`) and is passed over.
//! - Markup names a file by its plain path, `/assets/app.css`. In a
//!   markup literal, in an attribute's value, a path that begins the
//!   value or follows white space or a comma (`srcset`) and starts with
//!   `/assets/` is rewritten to the address. It runs to white space, a
//!   comma, a `#` or the value's end; a `#fragment` is kept; a `?` is
//!   refused (the digest is what a query was for). A path a `${}` hole
//!   is part of is put together when the page is made: the build leaves
//!   it, and the server says so when it is asked for. So is every path
//!   of an attribute that holds a `{{ }}` or is a handler.
//! - In a stylesheet under `assets/`, the address of every `url(...)`
//!   and `@import "..."` that names a file of `assets/` is rewritten:
//!   a path that starts with `/assets/`, or a relative one, resolved
//!   from the stylesheet's place, which may not leave `assets/`. A URL
//!   with a scheme (`https:`, `data:`), `//host`, any other absolute
//!   path, a lone `#fragment` and a URL written with a backslash escape
//!   are left as they are. So a stylesheet's bytes hold the addresses of
//!   what it names, and its own digest follows theirs: digests are made
//!   leaves first, and stylesheets that name each other in a circle are
//!   refused, as no digest of one could hold the other's.
//! - A file that is named and is not there is refused where it is named.
//! - `files.file_size_max` a file, `files.files_size_max` in all, at
//!   most `files.files_max` with the engine's.
//!
//! No bundler, no compression, no minifier: a file is served as it is,
//! but for a stylesheet's addresses.

const std = @import("std");
const assert = std.debug.assert;

const files = @import("framework/files.zig");
const diagnostic = @import("build_diagnostic.zig");
const html = @import("client_html.zig");
const literals_reader = @import("client_literals.zig");

const Kind = diagnostic.Kind;

/// A file of `assets/`, as read.
pub const Asset = struct {
    /// Its path under `assets/`, `/` between its parts.
    name: []const u8,
    /// Empty for a file that is too large, which is not read.
    bytes: []const u8,
    /// The file's size.
    size: u64,
    /// Not a file: a link, a socket. Refused.
    other: bool = false,
};

/// A file as the server serves it.
pub const Built = struct {
    name: []const u8,
    /// Empty when the file was refused.
    address: []const u8,
    content_type: []const u8,
    digest: u128,
    /// The bytes served: a stylesheet's with its addresses rewritten.
    bytes: []const u8,
    refused: bool,
};

/// What the build refuses, where: in file `asset` of the table, bytes
/// `start` to `end` of the file as read.
pub const Refusal = struct {
    asset: u32,
    kind: Kind,
    start: u32 = 0,
    end: u32 = 0,
    name: []const u8 = "",
};

pub const Table = struct {
    /// Sorted by name.
    built: []const Built,

    pub fn find(table: *const Table, name: []const u8) ?u32 {
        var low: usize = 0;
        var high: usize = table.built.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            switch (std.mem.order(u8, table.built[middle].name, name)) {
                .eq => return @intCast(middle),
                .lt => low = middle + 1,
                .gt => high = middle,
            }
        }
        return null;
    }
};

pub const empty: Table = .{ .built = &.{} };

/// Whether a name under `assets/` is passed over: a part of it begins
/// with a dot.
pub fn hidden(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len > 0 and part[0] == '.') return true;
    }
    return false;
}

pub fn name_before(_: void, a: Asset, b: Asset) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// A name's extension: what follows the last dot of its last part.
fn extension_of(name: []const u8) ?[]const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash| name[slash + 1 ..] else name;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
    if (dot == 0 or dot + 1 == base.len) return null;
    return base[dot + 1 ..];
}

fn name_plain(name: []const u8) bool {
    if (name.len == 0) return false;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        for (part) |char| {
            if (char == '/' or !files.path_char(char)) return false;
        }
    }
    return true;
}

fn decimal(arena: std.mem.Allocator, value: u64) ![]const u8 {
    return std.fmt.allocPrint(arena, "{d}", .{value});
}

/// A reference of a stylesheet to a file: bytes `start` to `end` of the
/// stylesheet are the path, replaced by the address of `target`.
const Reference = struct { start: u32, end: u32, target: u32 };

const State = enum { waiting, visiting, done };

const Builder = struct {
    arena: std.mem.Allocator,
    assets: []const Asset,
    built: []Built,
    references: [][]const Reference,
    states: []State,
    refusals: *std.ArrayList(Refusal),
    stack: std.ArrayListUnmanaged(u32) = .{},

    fn refuse(builder: *Builder, refusal: Refusal) !void {
        assert(refusal.start <= refusal.end);
        try builder.refusals.append(refusal);
        builder.built[refusal.asset].refused = true;
    }

    fn find(builder: *const Builder, name: []const u8) ?u32 {
        const table: Table = .{ .built = builder.built };
        return table.find(name);
    }

    /// The digest and address of `index`, after those of every file it
    /// names. A file that is on the way to itself is a circle.
    fn finish(builder: *Builder, index: u32) !void {
        switch (builder.states[index]) {
            .done => return,
            .visiting => return builder.cycle_refuse(index),
            .waiting => {},
        }
        builder.states[index] = .visiting;
        try builder.stack.append(builder.arena, index);
        for (builder.references[index]) |reference| try builder.finish(reference.target);
        assert(builder.stack.pop().? == index);
        builder.states[index] = .done;

        const entry = &builder.built[index];
        var out: std.ArrayListUnmanaged(u8) = .{};
        var at: u32 = 0;
        for (builder.references[index]) |reference| {
            assert(reference.start >= at);
            const target = &builder.built[reference.target];
            try out.appendSlice(builder.arena, entry.bytes[at..reference.start]);
            // A target that was refused stops the build: its name stays.
            const address = if (target.refused or target.address.len == 0)
                entry.bytes[reference.start..reference.end]
            else
                target.address;
            try out.appendSlice(builder.arena, address);
            at = reference.end;
        }
        if (builder.references[index].len > 0) {
            try out.appendSlice(builder.arena, entry.bytes[at..]);
            entry.bytes = out.items;
        }
        if (entry.refused) return;
        if (entry.bytes.len > files.file_size_max) {
            // Only a stylesheet grows: 33 bytes an address.
            return builder.refuse(.{
                .asset = index,
                .kind = .asset_too_large,
                .name = try decimal(builder.arena, entry.bytes.len),
            });
        }
        entry.digest = files.digest_of(entry.bytes);
        var buffer: [files.path_size_max]u8 = undefined;
        const address = files.asset_path(&buffer, entry.name, entry.digest);
        entry.address = try builder.arena.dupe(u8, address);
    }

    /// `index` names, through the files on the stack above it, itself.
    fn cycle_refuse(builder: *Builder, index: u32) !void {
        const stack = builder.stack.items;
        var from = stack.len;
        while (from > 0) {
            from -= 1;
            if (stack[from] == index) break;
        }
        assert(stack[from] == index);
        var said: std.ArrayListUnmanaged(u8) = .{};
        for (stack[from..]) |member| {
            try said.appendSlice(builder.arena, builder.built[member].name);
            try said.appendSlice(builder.arena, " -> ");
        }
        try said.appendSlice(builder.arena, builder.built[index].name);
        // Said once, at the reference that closes the circle: the one
        // of the file on top of the stack that names `index`.
        const top = stack[stack.len - 1];
        const reference = for (builder.references[top]) |reference| {
            if (reference.target == index) break reference;
        } else unreachable;
        try builder.refuse(.{
            .asset = top,
            .kind = .asset_cycle,
            .start = reference.start,
            .end = reference.end,
            .name = said.items,
        });
        for (stack[from..]) |member| builder.built[member].refused = true;
    }
};

/// The table of a project's files. `assets` are every file of `assets/`
/// that is not passed over (`hidden`), in any order; a refusal's
/// `asset` is an index into the table's `built`, which is sorted.
pub fn build(
    arena: std.mem.Allocator,
    assets: []const Asset,
    refusals: *std.ArrayList(Refusal),
) !Table {
    const sorted = try arena.dupe(Asset, assets);
    std.mem.sort(Asset, sorted, {}, name_before);
    var builder: Builder = .{
        .arena = arena,
        .assets = sorted,
        .built = try arena.alloc(Built, sorted.len),
        .references = try arena.alloc([]const Reference, sorted.len),
        .states = try arena.alloc(State, sorted.len),
        .refusals = refusals,
    };
    @memset(builder.states, .waiting);
    @memset(builder.references, &.{});
    var total: usize = 0;
    var total_refused = false;
    for (sorted, builder.built, 0..) |asset, *entry, position| {
        const index: u32 = @intCast(position);
        assert(!hidden(asset.name));
        if (position > 0) assert(!std.mem.eql(u8, sorted[position - 1].name, asset.name));
        entry.* = .{
            .name = asset.name,
            .address = "",
            .content_type = "",
            .digest = 0,
            .bytes = asset.bytes,
            .refused = false,
        };
        if (asset.other) {
            try builder.refuse(.{ .asset = index, .kind = .asset_not_file });
            continue;
        }
        // The engine's file has the table's other place.
        if (position + 1 == files.files_max) {
            try builder.refuse(.{ .asset = index, .kind = .assets_too_many });
        }
        if (!name_plain(asset.name)) {
            try builder.refuse(.{ .asset = index, .kind = .asset_name_refused });
            continue;
        }
        const extension = extension_of(asset.name);
        const content_type = if (extension) |found| files.content_type_of(found) else null;
        if (content_type == null) {
            try builder.refuse(.{
                .asset = index,
                .kind = .asset_extension_unknown,
                .name = if (extension) |found|
                    try std.fmt.allocPrint(arena, ".{s}", .{found})
                else
                    "none",
            });
            continue;
        }
        entry.content_type = content_type.?;
        if (files.asset_path_size(asset.name) > files.path_size_max) {
            try builder.refuse(.{
                .asset = index,
                .kind = .asset_name_too_long,
                .name = try decimal(arena, files.asset_path_size(asset.name)),
            });
            continue;
        }
        if (asset.size > files.file_size_max) {
            try builder.refuse(.{
                .asset = index,
                .kind = .asset_too_large,
                .name = try decimal(arena, asset.size),
            });
            continue;
        }
        assert(asset.bytes.len == asset.size);
        total += asset.bytes.len;
        if (total > files.files_size_max and !total_refused) {
            total_refused = true;
            var all: u64 = 0;
            for (sorted) |each| all += each.size;
            try builder.refuse(.{
                .asset = index,
                .kind = .assets_too_large,
                .name = try decimal(arena, all),
            });
        }
    }
    for (sorted, 0..) |asset, position| {
        if (builder.built[position].refused) continue;
        if (!std.mem.eql(u8, extension_of(asset.name).?, "css")) continue;
        builder.references[position] = try stylesheet_read(&builder, @intCast(position));
    }
    for (0..sorted.len) |position| {
        assert(builder.stack.items.len == 0);
        try builder.finish(@intCast(position));
    }
    return .{ .built = builder.built };
}

// =====================================================================
// A stylesheet
// =====================================================================

fn css_space(char: u8) bool {
    return char == ' ' or char == '\t' or char == '\n' or char == '\r' or char == 0x0C;
}

fn css_name_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '-' or char >= 0x80;
}

/// Past the string that begins at `at` (its quote): its closing quote,
/// or the line's end for one that does not close.
fn css_string_end(text: []const u8, at: usize) usize {
    const quote = text[at];
    assert(quote == '"' or quote == '\'');
    var index = at + 1;
    while (index < text.len) : (index += 1) {
        const char = text[index];
        if (char == '\\') {
            index += 1;
        } else if (char == quote) {
            return index + 1;
        } else if (char == '\n') {
            return index;
        }
    }
    return text.len;
}

/// A URL of a stylesheet, bytes `start` to `end`, and where the reader
/// goes on.
const Url = struct { start: usize, end: usize, next: usize };

/// The URL of the `url(` whose `(` is before `at`, or of the string at
/// `at`: null when it is not one the build reads (a string that does not
/// close, a `url(` with no `)`).
fn css_url(text: []const u8, at: usize, function: bool) ?Url {
    var index = at;
    if (function) {
        while (index < text.len and css_space(text[index])) index += 1;
    }
    if (index >= text.len) return null;
    if (text[index] == '"' or text[index] == '\'') {
        const end = css_string_end(text, index);
        if (end <= index + 1 or text[end - 1] != text[index]) return null;
        return .{ .start = index + 1, .end = end - 1, .next = end };
    }
    if (!function) return null;
    const start = index;
    while (index < text.len and text[index] != ')' and !css_space(text[index])) {
        if (text[index] == '"' or text[index] == '\'' or text[index] == '(') return null;
        index += 1;
    }
    if (index >= text.len) return null;
    return .{ .start = start, .end = index, .next = index };
}

fn word_at(text: []const u8, at: usize, comptime word: []const u8) bool {
    if (at + word.len > text.len) return false;
    return std.ascii.eqlIgnoreCase(text[at..][0..word.len], word);
}

/// The references of stylesheet `index` to files of the table.
fn stylesheet_read(builder: *Builder, index: u32) ![]const Reference {
    const text = builder.built[index].bytes;
    var references: std.ArrayListUnmanaged(Reference) = .{};
    var at: usize = 0;
    while (at < text.len) {
        const char = text[at];
        var found: ?Url = null;
        if (char == '/' and at + 1 < text.len and text[at + 1] == '*') {
            const close = std.mem.indexOfPos(u8, text, at + 2, "*/");
            at = if (close) |end| end + 2 else text.len;
            continue;
        } else if (char == '"' or char == '\'') {
            at = css_string_end(text, at);
            continue;
        } else if (word_at(text, at, "url(") and (at == 0 or !css_name_char(text[at - 1]))) {
            found = css_url(text, at + "url(".len, true);
            if (found == null) {
                at += "url(".len;
                continue;
            }
        } else if (word_at(text, at, "@import") and
            at + "@import".len < text.len and css_space(text[at + "@import".len]))
        {
            var next = at + "@import".len;
            while (next < text.len and css_space(text[next])) next += 1;
            // `@import url(...)` is read as a `url(` when the reader
            // reaches it.
            found = css_url(text, next, false);
            if (found == null) {
                at = next;
                continue;
            }
        } else {
            at += 1;
            continue;
        }
        const url = found.?;
        at = @max(url.next, at + 1);
        if (try reference_of(builder, index, url.start, url.end)) |reference| {
            try references.append(builder.arena, reference);
        }
    }
    return references.items;
}

fn scheme_end(url: []const u8) ?usize {
    if (url.len == 0 or !std.ascii.isAlphabetic(url[0])) return null;
    for (url, 0..) |char, index| {
        if (char == ':') return index;
        const plain = std.ascii.isAlphanumeric(char) or char == '+' or char == '-' or char == '.';
        if (!plain) return null;
    }
    return null;
}

/// The reference the URL at `start` to `end` of stylesheet `index`
/// makes: null when it is left as it is, or refused.
fn reference_of(builder: *Builder, index: u32, start: usize, end: usize) !?Reference {
    const text = builder.built[index].bytes;
    const url = text[start..end];
    if (url.len == 0 or url[0] == '#' or url[0] == '?') return null;
    if (std.mem.indexOfScalar(u8, url, '\\') != null) return null;
    if (scheme_end(url) != null) return null;
    const absolute = url[0] == '/';
    if (absolute and !std.mem.startsWith(u8, url, files.assets_prefix)) return null;

    const path_end = std.mem.indexOfAny(u8, url, "#?") orelse url.len;
    const span_end: u32 = @intCast(start + path_end);
    const refusal: Refusal = .{
        .asset = index,
        .kind = .asset_not_found,
        .start = @intCast(start),
        .end = @intCast(end),
        .name = url,
    };
    if (std.mem.indexOfScalar(u8, url, '?') != null) {
        var said = refusal;
        said.kind = .asset_path_query;
        try builder.refuse(said);
        return null;
    }
    const path = url[0..path_end];
    const name = if (absolute)
        path[files.assets_prefix.len..]
    else
        try resolve(builder.arena, builder.built[index].name, path) orelse {
            var said = refusal;
            said.kind = .asset_url_outside;
            try builder.refuse(said);
            return null;
        };
    const target = builder.find(name) orelse {
        try builder.refuse(refusal);
        return null;
    };
    return .{ .start = @intCast(start), .end = span_end, .target = target };
}

/// `path`, relative, from the place of the file `from`: a name under
/// `assets/`, or null when it leaves it.
fn resolve(arena: std.mem.Allocator, from: []const u8, path: []const u8) !?[]const u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .{};
    var base = std.mem.splitScalar(u8, from, '/');
    while (base.next()) |part| try parts.append(arena, part);
    // The file's own name.
    _ = parts.pop();
    var steps = std.mem.splitScalar(u8, path, '/');
    while (steps.next()) |step| {
        if (std.mem.eql(u8, step, ".")) continue;
        if (std.mem.eql(u8, step, "..")) {
            if (parts.items.len == 0) return null;
            _ = parts.pop();
            continue;
        }
        try parts.append(arena, step);
    }
    return try std.mem.join(arena, "/", parts.items);
}

// =====================================================================
// Markup
// =====================================================================

/// A plain path in an attribute's value: bytes `start` to `end` of the
/// literal's text are replaced by `address`.
pub const Rewrite = struct { start: u32, end: u32, address: []const u8 };

/// What is refused in a literal: `start` to `end` of its text.
pub const MarkupRefusal = struct { kind: Kind, start: u32, end: u32, name: []const u8 };

fn markup_space(char: u8) bool {
    return char == ' ' or char == '\n' or char == '\t' or char == 0x0C or char == '\r';
}

/// `on<letters>`: a handler's attribute, whose value is code.
fn handler_name(name: []const u8) bool {
    if (name.len < 3 or !std.mem.startsWith(u8, name, "on")) return false;
    for (name[2..]) |char| if (char < 'a' or char > 'z') return false;
    return true;
}

/// The plain paths of a markup literal: of every attribute's value that
/// is whole in the literal and is neither a handler's code nor bound
/// (`{{ }}`), which the client's build rewrites whole.
pub fn literal_read(
    arena: std.mem.Allocator,
    table: *const Table,
    text: []const u8,
    tokens: *const html.Tokens,
    holes: []const literals_reader.Hole,
    rewrites: *std.ArrayListUnmanaged(Rewrite),
    refusals: *std.ArrayListUnmanaged(MarkupRefusal),
) !void {
    for (tokens.attributes) |attribute| {
        if (attribute.synthetic) continue;
        if (attribute.value_start == html.none or attribute.value_end == html.none) continue;
        if (handler_name(attribute.name)) continue;
        const value = text[attribute.value_start..attribute.value_end];
        if (std.mem.indexOf(u8, value, "{{") != null) continue;
        try value_read(
            arena,
            table,
            text,
            attribute.value_start,
            attribute.value_end,
            holes,
            rewrites,
            refusals,
        );
    }
}

/// The plain paths of an attribute's value, `text[value_start..value_end]`
/// of a literal: each is rewritten, refused, or (a hole is part of it)
/// left.
fn value_read(
    arena: std.mem.Allocator,
    table: *const Table,
    text: []const u8,
    value_start: u32,
    value_end: u32,
    holes: []const literals_reader.Hole,
    rewrites: *std.ArrayListUnmanaged(Rewrite),
    refusals: *std.ArrayListUnmanaged(MarkupRefusal),
) !void {
    assert(value_start <= value_end);
    assert(value_end <= text.len);
    var at: u32 = value_start;
    while (at < value_end) {
        const begins = at == value_start or markup_space(text[at - 1]) or text[at - 1] == ',';
        if (!begins or !std.mem.startsWith(u8, text[at..value_end], files.assets_prefix)) {
            at += 1;
            continue;
        }
        var end = at;
        var path_end: ?u32 = null;
        while (end < value_end and !markup_space(text[end]) and text[end] != ',') : (end += 1) {
            if (text[end] == '#' and path_end == null) path_end = end;
        }
        const run_end = end;
        const stop = path_end orelse run_end;
        defer at = run_end;

        const held = for (holes) |hole| {
            if (hole.start <= run_end and hole.end >= at) break true;
        } else false;
        if (held) continue;
        const path = text[at..stop];
        if (std.mem.indexOfScalar(u8, text[at..run_end], '?') != null) {
            try refusals.append(arena, .{
                .kind = .asset_path_query,
                .start = at,
                .end = run_end,
                .name = text[at..run_end],
            });
            continue;
        }
        const found = table.find(path[files.assets_prefix.len..]) orelse {
            try refusals.append(arena, .{
                .kind = .asset_not_found,
                .start = at,
                .end = stop,
                .name = path,
            });
            continue;
        };
        const entry = &table.built[found];
        // A refused file stops the build where it is refused.
        if (entry.refused) continue;
        assert(entry.address.len > 0);
        try rewrites.append(arena, .{ .start = at, .end = stop, .address = entry.address });
    }
}
