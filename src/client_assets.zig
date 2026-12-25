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
//! - `files.file_size_max` a file, `files.files_size_max` in all (of
//!   the bytes served), at most `files.assets_max` files.
//!
//! No bundler, no compression, no minifier: a file is served as it is,
//! but for a stylesheet's addresses.

const std = @import("std");
const assert = std.debug.assert;

const files = @import("framework/files.zig");
const diagnostic = @import("build_diagnostic.zig");
const html = @import("client_html.zig");
const literals_reader = @import("client_literals.zig");
const css_reader = @import("client_assets_css.zig");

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
    /// The system would not give its bytes: what it said. Refused.
    unreadable: ?[]const u8 = null,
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

    /// The files' bytes together, as they are served: a stylesheet's
    /// with its addresses, which are longer than the paths it wrote.
    /// The server's own check (`files.check`) counts the same bytes.
    fn total_check(builder: *Builder) !void {
        var all: u64 = 0;
        for (builder.assets, builder.built) |asset, entry| {
            all += if (entry.bytes.len > 0) entry.bytes.len else asset.size;
        }
        var total: u64 = 0;
        for (builder.built, 0..) |entry, index| {
            total += entry.bytes.len;
            if (total <= files.files_size_max) continue;
            return builder.refuse(.{
                .asset = @intCast(index),
                .kind = .assets_too_large,
                .name = try decimal(builder.arena, all),
            });
        }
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
        if (asset.unreadable) |said| {
            try builder.refuse(.{ .asset = index, .kind = .asset_unreadable, .name = said });
            continue;
        }
        if (position == files.assets_max) {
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
    try builder.total_check();
    return .{ .built = builder.built };
}

// =====================================================================
// What a URL names
// =====================================================================

/// What a URL written in a page or a stylesheet names.
pub const Target = union(enum) {
    /// Not a file of the project: another site's, another path of this
    /// one, a fragment of the document. Left as written.
    other,
    /// The project's, and not written as the build takes it.
    refused: Kind,
    /// A file's name under `assets/`. The first `path_size` bytes of
    /// the URL are its path: what the address replaces.
    named: struct { name: []const u8, path_size: u32 },
};

fn scheme_end(url: []const u8) ?usize {
    if (url.len == 0 or !std.ascii.isAlphabetic(url[0])) return null;
    for (url, 0..) |char, index| {
        if (char == ':') return index;
        const plain = std.ascii.isAlphanumeric(char) or char == '+' or char == '-' or char == '.';
        if (!plain) return null;
    }
    return null;
}

/// A path's part that a browser reads as `.` (1) or `..` (2), written
/// with dots or with `%2e` in either case; 0 for any other part.
fn dot_part(part: []const u8) u2 {
    var dots: u2 = 0;
    var at: usize = 0;
    while (at < part.len) {
        if (part[at] == '.') {
            at += 1;
        } else if (at + 3 <= part.len and std.ascii.eqlIgnoreCase(part[at..][0..3], "%2e")) {
            at += 3;
        } else {
            return 0;
        }
        if (dots == 2) return 0;
        dots += 1;
    }
    return dots;
}

/// An absolute path as a browser asks for it: its `.` and `..` parts
/// taken out. `path` itself when it has none.
fn dots_removed(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    assert(path[0] == '/');
    var parts: std.ArrayListUnmanaged([]const u8) = .{};
    var changed = false;
    var steps = std.mem.splitScalar(u8, path[1..], '/');
    while (steps.next()) |step| {
        const last = steps.peek() == null;
        switch (dot_part(step)) {
            0 => try parts.append(arena, step),
            1 => {
                changed = true;
                if (last) try parts.append(arena, "");
            },
            2 => {
                changed = true;
                _ = parts.pop();
                if (last) try parts.append(arena, "");
            },
            3 => unreachable,
        }
    }
    if (!changed) return path;
    var out: std.ArrayListUnmanaged(u8) = .{};
    for (parts.items) |part| {
        try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    if (out.items.len == 0) try out.append(arena, '/');
    return out.items;
}

/// What `url` names, as a browser resolves it: against the site's root
/// when it begins with `/`, against the place of the stylesheet `base`
/// (its name under `assets/`) when it is relative. A relative URL of a
/// page (`base` null) is resolved against an address the build does not
/// know, and is left.
///
/// A browser reads more than is written: it drops white space round a
/// URL and tabs and line ends inside it, reads `\` as `/`, takes `.`
/// and `..` parts out and `http:/x` as `/x`. A URL that names a file of
/// the project only once that is done is refused: the build replaces
/// the path's bytes where they are written, and writes no URL itself.
pub fn target_of(arena: std.mem.Allocator, base: ?[]const u8, url: []const u8) !Target {
    const not_plain: Target = .{ .refused = .asset_path_escaped };
    var plain = true;
    const trimmed = std.mem.trim(u8, url, &url_trimmed);
    if (trimmed.len != url.len) plain = false;
    var cleaned: std.ArrayListUnmanaged(u8) = .{};
    var path_over = false;
    for (trimmed) |char| {
        if (char == '\t' or char == '\n' or char == '\r') {
            plain = false;
            continue;
        }
        if (char == '?' or char == '#') path_over = true;
        if (char == '\\' and !path_over) {
            plain = false;
            try cleaned.append(arena, '/');
            continue;
        }
        try cleaned.append(arena, char);
    }
    const whole = cleaned.items;
    if (whole.len == 0 or whole[0] == '#' or whole[0] == '?') return .other;
    const fragment = std.mem.indexOfScalar(u8, whole, '#') orelse whole.len;
    const query = std.mem.indexOfScalar(u8, whole[0..fragment], '?');
    const path = whole[0 .. query orelse fragment];
    assert(path.len > 0);

    if (scheme_end(path)) |colon| {
        // `http:/assets/x` and `http:assets/x` are paths of this site
        // to a browser on a page of the same scheme.
        const web = std.ascii.eqlIgnoreCase(path[0..colon], "http") or
            std.ascii.eqlIgnoreCase(path[0..colon], "https");
        if (web and !std.mem.startsWith(u8, path[colon + 1 ..], "//")) return not_plain;
        return .other;
    }
    if (std.mem.startsWith(u8, path, "//")) return .other;
    if (path[0] == '/') {
        const asked = try dots_removed(arena, path);
        if (asked.ptr != path.ptr) plain = false;
        if (!std.ascii.startsWithIgnoreCase(asked, files.assets_prefix)) return .other;
        if (query != null) return .{ .refused = .asset_path_query };
        if (!plain) return not_plain;
        // In another case: the server has no such path, and a file
        // system that does not tell the cases apart hides it.
        if (!std.mem.startsWith(u8, asked, files.assets_prefix)) {
            return .{ .refused = .asset_not_found };
        }
        return .{ .named = .{
            .name = asked[files.assets_prefix.len..],
            .path_size = @intCast(path.len),
        } };
    }
    const from = base orelse return .other;
    if (query != null) return .{ .refused = .asset_path_query };
    if (!plain) return not_plain;
    var steps = std.mem.splitScalar(u8, path, '/');
    while (steps.next()) |step| {
        if (dot_part(step) != 0 and std.mem.indexOfScalar(u8, step, '%') != null) return not_plain;
    }
    const name = try resolve(arena, from, path) orelse
        return .{ .refused = .asset_url_outside };
    return .{ .named = .{ .name = name, .path_size = @intCast(path.len) } };
}

/// What a browser drops from the ends of a URL: the C0 controls and
/// the space.
const url_trimmed = url_trimmed: {
    var bytes: [0x21]u8 = undefined;
    for (&bytes, 0..) |*byte, index| byte.* = index;
    break :url_trimmed bytes;
};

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

/// Where the run of a path that begins at `start` ends: at white
/// space, a quote, a bracket, or the text's end.
fn run_end(text: []const u8, start: usize) usize {
    var at = start;
    while (at < text.len) : (at += 1) {
        if (text[at] <= ' ' or std.mem.indexOfScalar(u8, "\"'`()<>", text[at]) != null) break;
    }
    return at;
}

// =====================================================================
// CSS: a stylesheet, a `<style>` element, a `style` attribute
// =====================================================================

/// A place of a CSS text the build acts on: a file's path to replace,
/// or what is refused there.
const CssPlace = struct {
    /// The URL, whole, as it is said: bytes of the text when it is
    /// written there as it is read, else the token that holds it.
    start: u32,
    end: u32,
    /// For a path: its end (before a `#fragment`), and the file's name.
    path_end: u32 = 0,
    name: []const u8 = "",
    refused: ?Kind,
    said: []const u8,
};

fn css_place_before(_: void, a: CssPlace, b: CssPlace) bool {
    return a.start < b.start;
}

fn within(spans: []const css_reader.Left, at: usize) bool {
    for (spans) |span| {
        if (at >= span.start and at < span.end) return true;
    }
    return false;
}

/// The places of `text`, CSS, in order: every reference
/// (`client_assets_css.zig`) that names a file of the project, and
/// every other place that names `/assets/` outside a comment, which
/// nothing rewrites.
fn css_places(
    arena: std.mem.Allocator,
    base: ?[]const u8,
    text: []const u8,
) ![]const CssPlace {
    const found = try css_reader.read(arena, text);
    var places: std.ArrayListUnmanaged(CssPlace) = .{};
    var tokens: std.ArrayListUnmanaged(css_reader.Left) = .{};
    for (found.left) |place| {
        try tokens.append(arena, place);
        try places.append(arena, .{
            .start = place.start,
            .end = place.end,
            .refused = .asset_path_left,
            .said = text[place.start..place.end],
        });
    }
    for (found.references) |reference| {
        try tokens.append(arena, .{ .start = reference.start, .end = reference.end });
        const target = try target_of(arena, base, reference.value);
        if (target == .other) continue;
        var place: CssPlace = .{
            .start = reference.start,
            .end = reference.end,
            .refused = null,
            .said = reference.value,
        };
        if (reference.value_start) |start| {
            place.start = start;
            place.end = start + @as(u32, @intCast(reference.value.len));
        }
        switch (target) {
            .other => unreachable,
            .refused => |kind| place.refused = kind,
            .named => |named| {
                if (reference.value_start == null) {
                    // Written with an escape: read, and not in place.
                    place.refused = .asset_path_escaped;
                } else {
                    place.path_end = place.start + named.path_size;
                    place.name = named.name;
                }
            },
        }
        try places.append(arena, place);
    }
    var from: usize = 0;
    while (css_reader.names_assets_from(text, from)) |at| : (from = at + 1) {
        if (within(tokens.items, at) or within(found.comments, at)) continue;
        const end = run_end(text, at);
        try places.append(arena, .{
            .start = @intCast(at),
            .end = @intCast(end),
            .refused = .asset_path_left,
            .said = text[at..end],
        });
    }
    std.mem.sort(CssPlace, places.items, {}, css_place_before);
    return places.items;
}

/// The references of stylesheet `index` to files of the table.
fn stylesheet_read(builder: *Builder, index: u32) ![]const Reference {
    const text = builder.built[index].bytes;
    var references: std.ArrayListUnmanaged(Reference) = .{};
    const places = try css_places(builder.arena, builder.built[index].name, text);
    for (places) |place| {
        var refusal: Refusal = .{
            .asset = index,
            .kind = place.refused orelse .asset_not_found,
            .start = place.start,
            .end = place.end,
            .name = place.said,
        };
        if (place.refused == null) {
            if (builder.find(place.name)) |target| {
                // Each replaces bytes of its own: the places are apart.
                if (references.items.len > 0) assert(references.getLast().end <= place.start);
                try references.append(builder.arena, .{
                    .start = place.start,
                    .end = place.path_end,
                    .target = target,
                });
                continue;
            }
            refusal.kind = .asset_not_found;
        }
        try builder.refuse(refusal);
    }
    return references.items;
}

// =====================================================================
// A handler file's literals
// =====================================================================

/// A plain path of a literal: bytes `start` to `end` of the literal's
/// text are replaced by `address`.
pub const Rewrite = struct { start: u32, end: u32, address: []const u8 };

/// What is refused in a literal: `start` to `end` of its text.
pub const MarkupRefusal = struct { kind: Kind, start: u32, end: u32 };

/// A literal of a handler file, as the build read it.
pub const LiteralRead = struct {
    /// Its value, a placeholder for each hole.
    text: []const u8,
    holes: []const literals_reader.Hole,
    /// Its markup, when it is markup.
    tokens: ?*const html.Tokens,
    /// The code of `page.run(code, values)`.
    js_code: bool,
};

fn markup_space(char: u8) bool {
    return char == ' ' or char == '\n' or char == '\t' or char == 0x0C or char == '\r';
}

/// `on<letters>`: a handler's attribute, whose value is code.
fn handler_name(name: []const u8) bool {
    if (name.len < 3 or !std.mem.startsWith(u8, name, "on")) return false;
    for (name[2..]) |char| if (char < 'a' or char > 'z') return false;
    return true;
}

/// A text as a browser reads it out of an attribute's value, and where
/// each of its bytes was written: `origin[i]` is the index in the value
/// of the byte, or of the `&` of the character reference, that
/// `text[i]` came from.
const Flat = struct {
    text: []const u8,
    origin: []const u32,

    /// Whether `text[start..end]` is written in the value as it is
    /// read: the same bytes, one after another.
    fn written(flat: *const Flat, value: []const u8, start: usize, end: usize) bool {
        assert(start < end);
        const first = flat.origin[start];
        for (start..end) |index| {
            const at = flat.origin[index];
            if (at != first + (index - start)) return false;
            if (value[at] != flat.text[index]) return false;
        }
        return true;
    }
};

/// The character a reference at the start of `text` (its `&`) stands
/// for, when it can be a byte of a path, and the reference's size:
/// `&#47;`, `&#x2f;` (with or without the `;`), and the names of the
/// characters a path or CSS is written with. A character past ASCII is
/// given as `?`: it is no byte of the paths the build looks for.
fn reference_read(text: []const u8) ?struct { char: u8, size: usize } {
    assert(text[0] == '&');
    if (text.len >= 3 and text[1] == '#') {
        const hex = text[2] == 'x' or text[2] == 'X';
        var at: usize = if (hex) 3 else 2;
        const digits_start = at;
        var point: u32 = 0;
        while (at < text.len) : (at += 1) {
            const digit = std.fmt.charToDigit(text[at], if (hex) 16 else 10) catch break;
            point = @min(point * (if (hex) @as(u32, 16) else 10) + digit, 0x110000);
        }
        if (at == digits_start) return null;
        if (at < text.len and text[at] == ';') at += 1;
        return .{ .char = if (point < 0x80 and point > 0) @intCast(point) else '?', .size = at };
    }
    const named = [_]struct { name: []const u8, char: u8 }{
        .{ .name = "&sol;", .char = '/' },
        .{ .name = "&amp;", .char = '&' },
        .{ .name = "&quot;", .char = '"' },
        .{ .name = "&apos;", .char = '\'' },
        .{ .name = "&lt;", .char = '<' },
        .{ .name = "&gt;", .char = '>' },
        .{ .name = "&lpar;", .char = '(' },
        .{ .name = "&rpar;", .char = ')' },
        .{ .name = "&colon;", .char = ':' },
        .{ .name = "&bsol;", .char = '\\' },
        .{ .name = "&period;", .char = '.' },
        .{ .name = "&Tab;", .char = '\t' },
        .{ .name = "&NewLine;", .char = '\n' },
    };
    for (named) |entry| {
        if (std.mem.startsWith(u8, text, entry.name)) {
            return .{ .char = entry.char, .size = entry.name.len };
        }
    }
    return null;
}

/// `value` with its character references read. `url`: also as a URL
/// parser reads it, which drops tabs and line ends.
fn flatten(arena: std.mem.Allocator, value: []const u8, url: bool) !Flat {
    var text: std.ArrayListUnmanaged(u8) = .{};
    var origin: std.ArrayListUnmanaged(u32) = .{};
    var at: usize = 0;
    while (at < value.len) {
        var char = value[at];
        var size: usize = 1;
        if (char == '&') {
            if (reference_read(value[at..])) |reference| {
                char = reference.char;
                size = reference.size;
            }
        }
        const dropped = url and (char == '\t' or char == '\n' or char == '\r');
        if (!dropped) {
            try text.append(arena, char);
            try origin.append(arena, @intCast(at));
        }
        at += size;
    }
    return .{ .text = text.items, .origin = origin.items };
}

const Finder = struct {
    arena: std.mem.Allocator,
    table: *const Table,
    text: []const u8,
    holes: []const literals_reader.Hole,
    rewrites: *std.ArrayListUnmanaged(Rewrite),
    refusals: *std.ArrayListUnmanaged(MarkupRefusal),

    /// One refusal a place: a second that touches the first says the
    /// same path again.
    fn refuse(finder: *Finder, kind: Kind, start: usize, end: usize) !void {
        assert(start < end);
        assert(end <= finder.text.len);
        for (finder.refusals.items) |said| {
            if (start < said.end and said.start < end) return;
        }
        try finder.refusals.append(finder.arena, .{
            .kind = kind,
            .start = @intCast(start),
            .end = @intCast(end),
        });
    }

    /// Whether a hole is part of `text[start..end]` or adjoins it.
    fn held(finder: *const Finder, start: usize, end: usize) bool {
        for (finder.holes) |hole| {
            if (hole.start <= end and hole.end >= start) return true;
        }
        return false;
    }

    /// The file `name`, named by `text[start..path_end]`: rewritten, or
    /// refused as far as `end`.
    fn named(finder: *Finder, name: []const u8, start: usize, path_end: usize, end: usize) !void {
        assert(start < path_end);
        assert(path_end <= end);
        if (finder.held(start, end)) return finder.refuse(.asset_path_built, start, end);
        const found = finder.table.find(name) orelse {
            return finder.refuse(.asset_not_found, start, path_end);
        };
        const entry = &finder.table.built[found];
        // A refused file stops the build where it is refused.
        if (entry.refused) return;
        assert(entry.address.len > 0);
        try finder.rewrites.append(finder.arena, .{
            .start = @intCast(start),
            .end = @intCast(path_end),
            .address = entry.address,
        });
    }

    /// A literal that is not markup: a string a handler puts anywhere.
    fn plain_read(finder: *Finder, js_code: bool) !void {
        const text = finder.text;
        if (!js_code and finder.holes.len == 0 and text.len > 0) {
            switch (try target_of(finder.arena, null, text)) {
                .other => {},
                .refused => |kind| return finder.refuse(kind, 0, text.len),
                .named => |target| {
                    // `"/assets/" + name`, `"/assets/img/"`: a part.
                    const part = target.name.len == 0 or
                        target.name[target.name.len - 1] == '/';
                    if (part) return finder.refuse(.asset_path_built, 0, text.len);
                    return finder.named(target.name, 0, target.path_size, text.len);
                },
            }
        }
        var from: usize = 0;
        while (css_reader.names_assets_from(text, from)) |at| : (from = at + 1) {
            const end = run_end(text, at);
            const kind: Kind = if (js_code)
                .asset_path_in_code
            else if (finder.held(at, end))
                .asset_path_built
            else
                .asset_path_left;
            try finder.refuse(kind, at, end);
        }
    }

    fn markup_read(finder: *Finder, tokens: *const html.Tokens) !void {
        const text = finder.text;
        assert(tokens.coarse.len == text.len);
        var styles: std.ArrayListUnmanaged(css_reader.Left) = .{};
        var scripts: std.ArrayListUnmanaged(css_reader.Left) = .{};
        for (tokens.tags) |tag| {
            const content = tag.content orelse continue;
            if (tag.closing) continue;
            const span: css_reader.Left = .{
                .start = content.start,
                .end = if (content.end == html.none) @intCast(text.len) else content.end,
            };
            if (std.mem.eql(u8, tag.name, "style")) {
                try styles.append(finder.arena, span);
                try finder.css_read(span.start, span.end, false);
            } else if (std.mem.eql(u8, tag.name, "script")) {
                try scripts.append(finder.arena, span);
            }
        }
        for (tokens.attributes) |attribute| {
            if (attribute.value_start == html.none) continue;
            const start = attribute.value_start;
            const end = if (attribute.value_end == html.none) text.len else attribute.value_end;
            if (start == end) continue;
            const value = text[start..end];
            const code = handler_name(attribute.name) or std.mem.indexOf(u8, value, "{{") != null;
            if (code) {
                try finder.code_read(start, end);
            } else if (std.mem.eql(u8, attribute.name, "style")) {
                try finder.css_read(start, end, true);
            } else {
                const set = std.mem.eql(u8, attribute.name, "srcset") or
                    std.mem.eql(u8, attribute.name, "imagesrcset");
                try finder.value_read(start, end, set);
            }
        }
        // Raw text that is no stylesheet: a script's code, or text the
        // build does not read.
        var from: usize = 0;
        while (css_reader.names_assets_from(text, from)) |at| : (from = at + 1) {
            if (tokens.coarse[at] != .raw or within(styles.items, at)) continue;
            const kind: Kind = if (within(scripts.items, at))
                .asset_path_in_code
            else
                .asset_path_left;
            try finder.refuse(kind, at, run_end(text, at));
        }
    }

    /// Code: a handler attribute's or a binding's. It names no file.
    fn code_read(finder: *Finder, start: usize, end: usize) !void {
        const flat = try flatten(finder.arena, finder.text[start..end], false);
        const at = css_reader.names_assets(flat.text) orelse return;
        const first = start + flat.origin[at];
        try finder.refuse(.asset_path_in_code, first, @min(end, run_end(finder.text, first)));
    }

    /// CSS in markup: a `<style>` element's text, or a `style`
    /// attribute's value, whose character references are read first.
    fn css_read(finder: *Finder, start: usize, end: usize, references: bool) !void {
        const value = finder.text[start..end];
        if (value.len == 0) return;
        const flat: Flat = if (references)
            try flatten(finder.arena, value, false)
        else flat: {
            const origin = try finder.arena.alloc(u32, value.len);
            for (origin, 0..) |*at, index| at.* = @intCast(index);
            break :flat .{ .text = value, .origin = origin };
        };
        for (try css_places(finder.arena, null, flat.text)) |place| {
            if (place.start == place.end) continue;
            const raw_start = start + flat.origin[place.start];
            const raw_end = start + flat.origin[place.end - 1] + 1;
            if (place.refused) |kind| {
                try finder.refuse(kind, raw_start, raw_end);
                continue;
            }
            if (!flat.written(value, place.start, place.path_end)) {
                try finder.refuse(.asset_path_escaped, raw_start, raw_end);
                continue;
            }
            const path_end = raw_start + (place.path_end - place.start);
            try finder.named(place.name, raw_start, path_end, raw_end);
        }
    }

    /// An attribute's value that is neither code nor CSS: one URL, or a
    /// set of them (`srcset`), or words.
    fn value_read(finder: *Finder, start: usize, end: usize, set: bool) !void {
        const text = finder.text;
        // What a browser reads there that is not written there.
        const flat = try flatten(finder.arena, text[start..end], true);
        var from: usize = 0;
        while (css_reader.names_assets_from(flat.text, from)) |at| : (from = at + 1) {
            const size = files.assets_prefix.len;
            if (flat.written(text[start..end], at, at + size)) continue;
            const first = start + flat.origin[at];
            const last = start + flat.origin[at + size - 1];
            try finder.refuse(.asset_path_escaped, first, run_end(text, last));
        }
        var at = start;
        while (at < end) {
            while (at < end and (markup_space(text[at]) or (set and text[at] == ','))) at += 1;
            const word_start = at;
            while (at < end and !markup_space(text[at])) at += 1;
            var word_end = at;
            if (set) {
                // A candidate's URL ends at white space; commas at its
                // end end the candidate, and so does the first comma of
                // what describes it (`2x`, `640w`), outside parentheses.
                while (word_end > word_start and text[word_end - 1] == ',') word_end -= 1;
                if (word_end == at) {
                    var depth: u32 = 0;
                    while (at < end) : (at += 1) {
                        if (text[at] == '(') depth += 1;
                        if (text[at] == ')' and depth > 0) depth -= 1;
                        if (text[at] == ',' and depth == 0) break;
                    }
                }
            }
            if (word_start < word_end) try finder.word_read(word_start, word_end);
        }
    }

    fn word_read(finder: *Finder, start: usize, end: usize) !void {
        const word = finder.text[start..end];
        if (!finder.held(start, end)) {
            switch (try target_of(finder.arena, null, word)) {
                .other => {},
                .refused => |kind| return finder.refuse(kind, start, end),
                .named => |target| {
                    return finder.named(target.name, start, start + target.path_size, end);
                },
            }
        }
        // A path that does not begin the word: after a `=`, a `(`, a
        // comma, a hole.
        const at = css_reader.names_assets(word) orelse return;
        const kind: Kind = if (finder.held(start, end)) .asset_path_built else .asset_path_left;
        try finder.refuse(kind, start + at, end);
    }
};

/// The paths of a literal that name the project's files: each is
/// rewritten or refused. None is left: what names `/assets/` where a
/// browser, a stylesheet or a script may take it for an address is one
/// or the other. An element's text and a comment may name anything.
pub fn literal_read(
    arena: std.mem.Allocator,
    table: *const Table,
    read: LiteralRead,
    rewrites: *std.ArrayListUnmanaged(Rewrite),
    refusals: *std.ArrayListUnmanaged(MarkupRefusal),
) !void {
    var finder: Finder = .{
        .arena = arena,
        .table = table,
        .text = read.text,
        .holes = read.holes,
        .rewrites = rewrites,
        .refusals = refusals,
    };
    // A hole and then `/assets/`: the hole's text may be empty, and the
    // path is then the project's.
    for (read.holes) |hole| {
        const after = read.text[hole.end..];
        if (!std.ascii.startsWithIgnoreCase(after, files.assets_prefix)) continue;
        const visible = if (read.tokens) |tokens|
            tokens.coarse[hole.end] == .text or tokens.coarse[hole.end] == .comment or
                tokens.coarse[hole.end] == .rcdata
        else
            false;
        if (visible) continue;
        try finder.refuse(.asset_path_built, hole.start, run_end(read.text, hole.end));
    }
    if (read.tokens) |tokens| {
        assert(!read.js_code);
        try finder.markup_read(tokens);
    } else {
        try finder.plain_read(read.js_code);
    }
}
