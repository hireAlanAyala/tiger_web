const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");

// =====================================================================
// JSON field readers: find a known field in a request's JSON body.
// Hand-rolled key search, no allocation. The one reader of a JSON
// string is `json_string_bounds`: every reader of a body's string (a
// field's value here, an array's values in `prefetch_params.zig`) ends
// a string where it ends.
// =====================================================================

/// Where the value of the key `field` begins in `body`: after `"field"`,
/// whitespace, one colon, whitespace. A `"field"` not followed by a colon
/// (a string value equal to the name, a longer name of which `field` is
/// the start being no match at all) is passed over, and the search goes
/// on. Not a parser: a key nested in another object, or repeated, is
/// found where it is first written; a key written with an escape is not
/// found. Any bytes may be given.
pub fn json_value_find(body: []const u8, field: []const u8) ?usize {
    assert(field.len > 0);
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, body, pos, '"')) |quote| {
        pos = quote + 1;
        const name_end = pos + field.len;
        // The name, then its closing quote: `"idx"` is not `"id"`.
        if (name_end >= body.len) return null;
        if (!std.mem.eql(u8, body[pos..name_end], field)) continue;
        if (body[name_end] != '"') continue;
        var value = json_whitespace_skip(body, name_end + 1);
        if (value >= body.len or body[value] != ':') continue;
        value = json_whitespace_skip(body, value + 1);
        assert(value <= body.len);
        return value;
    }
    return null;
}

fn json_whitespace_skip(body: []const u8, start: usize) usize {
    var pos = start;
    while (pos < body.len) : (pos += 1) {
        switch (body[pos]) {
            ' ', '\t', '\n', '\r' => {},
            else => break,
        }
    }
    return pos;
}

/// The string at `start` in `body`, after whitespace: the index of its
/// first byte and of its closing quote, so that `body[first..end]` is
/// its bytes as written (escapes not decoded) and `body[first - 1 ..
/// end + 1]` the string with its quotes. A backslash takes the byte
/// after it with it, so an escaped quote does not end it. Null when no
/// string begins there or it does not end within the body. Any bytes may
/// be given: every index is checked against the body's length before it
/// is read.
pub fn json_string_bounds(body: []const u8, start: usize) ?struct { first: usize, end: usize } {
    assert(start <= body.len);
    var pos = json_whitespace_skip(body, start);
    if (pos >= body.len or body[pos] != '"') return null;
    pos += 1;
    const first = pos;
    while (pos < body.len) : (pos += 1) {
        if (body[pos] == '"') break;
        // The escaped byte, whatever it is; the loop's step passes it.
        if (body[pos] == '\\') pos += 1;
    } else return null;
    // An escape at the very end steps past it: no closing quote.
    if (pos >= body.len) return null;
    assert(body[pos] == '"');
    assert(first <= pos);
    return .{ .first = first, .end = pos };
}

/// The bytes of the string at `start`, as written: `json_string_bounds`.
pub fn json_string_read(body: []const u8, start: usize) ?[]const u8 {
    const bounds = json_string_bounds(body, start) orelse return null;
    return body[bounds.first..bounds.end];
}

/// The value of the string field `field`, decoded into `out` (escapes
/// resolved, as `JSON.parse` resolves them, by the standard library's
/// scanner). Null when the field is absent, its value is not a string
/// or is cut short, is not valid JSON (an unknown escape, a control
/// byte, bytes that are not UTF-8), or does not fit in `out`.
pub fn json_string_field(body: []const u8, field: []const u8, out: []u8) ?[]const u8 {
    const start = json_value_find(body, field) orelse return null;
    const bounds = json_string_bounds(body, start) orelse return null;
    return json_string_decode(body[bounds.first - 1 .. bounds.end + 1], out);
}

/// A string with its quotes, as `json_string_bounds` found it, decoded.
fn json_string_decode(quoted: []const u8, out: []u8) ?[]const u8 {
    assert(quoted.len >= 2);
    assert(quoted[0] == '"');
    assert(quoted[quoted.len - 1] == '"');
    // The scanner allocates only for nesting, and a string has none.
    var memory_none: [0]u8 = .{};
    var allocator_none = std.heap.FixedBufferAllocator.init(&memory_none);
    var scanner = std.json.Scanner.initCompleteInput(allocator_none.allocator(), quoted);
    defer scanner.deinit();

    var size: usize = 0;
    // A string comes in pieces, each a run of bytes or one escape's,
    // then its end: at most one piece for each byte of it.
    for (0..quoted.len + 1) |_| {
        const token = scanner.next() catch return null;
        const piece: []const u8, const last = switch (token) {
            .partial_string => |bytes| .{ bytes, false },
            .partial_string_escaped_1 => |*bytes| .{ bytes, false },
            .partial_string_escaped_2 => |*bytes| .{ bytes, false },
            .partial_string_escaped_3 => |*bytes| .{ bytes, false },
            .partial_string_escaped_4 => |*bytes| .{ bytes, false },
            .string => |bytes| .{ bytes, true },
            // `quoted` is one string, which comes first.
            else => unreachable,
        };
        if (size + piece.len > out.len) return null;
        stdx.copy_disjoint(.exact, u8, out[size..][0..piece.len], piece);
        size += piece.len;
        if (last) break;
    } else unreachable;
    assert(scanner.next() catch unreachable == .end_of_document);
    return out[0..size];
}

/// Find a numeric field: "field_name":12345
pub fn json_u32_field(json: []const u8, field: []const u8) ?u32 {
    const start = json_value_find(json, field) orelse return null;
    var end = start;
    while (end < json.len and json[end] >= '0' and json[end] <= '9') end += 1;
    if (end == start) return null;
    return std.fmt.parseInt(u32, json[start..end], 10) catch return null;
}

/// Find a boolean field: "field_name":true or "field_name":false
pub fn json_bool_field(json: []const u8, field: []const u8) ?bool {
    const start = json_value_find(json, field) orelse return null;
    const value = json[start..];
    if (std.mem.startsWith(u8, value, "true")) return true;
    if (std.mem.startsWith(u8, value, "false")) return false;
    return null;
}

// =====================================================================
// Query string parsing
// =====================================================================

/// Extract the value of a query parameter by key. Returns null if not found.
pub fn query_param(query: []const u8, key: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (pos < query.len) {
        if (query[pos] == '&') {
            pos += 1;
            continue;
        }
        const rest = query[pos..];
        if (rest.len > key.len and std.mem.startsWith(u8, rest, key) and rest[key.len] == '=') {
            const value_start = pos + key.len + 1;
            const value_end = std.mem.indexOf(
                u8,
                query[value_start..],
                "&",
            ) orelse query.len - value_start;
            return query[value_start..][0..value_end];
        }
        pos = if (std.mem.indexOfPos(u8, query, pos, "&")) |amp| amp + 1 else query.len;
    }
    return null;
}

/// Parse a decimal string as u32. Returns 0 on invalid input.
pub fn parse_query_u32(s: []const u8) u32 {
    if (s.len == 0 or s.len > 10) return 0;
    var result: u32 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return 0;
        result = std.math.mul(u32, result, 10) catch return 0;
        result = std.math.add(u32, result, c - '0') catch return 0;
    }
    return result;
}

// =====================================================================
// Route pattern matching
// =====================================================================

/// Maximum route params (e.g. /orders/:id/items/:item_id = 2 params).
pub const max_route_params = 4;

/// Extracted route parameters — string slices into the original path.
pub const RouteParams = struct {
    keys: [max_route_params][]const u8 = .{&.{}} ** max_route_params,
    values: [max_route_params][]const u8 = .{&.{}} ** max_route_params,
    len: u8 = 0,

    /// Get a param value by name. Returns null if not found.
    pub fn get(self: *const RouteParams, name: []const u8) ?[]const u8 {
        for (self.keys[0..self.len], self.values[0..self.len]) |k, v| {
            if (std.mem.eql(u8, k, name)) return v;
        }
        return null;
    }
};

// =====================================================================
// Route ids
// =====================================================================

/// The digits of an id: 128 bits, four to a digit.
const id_digits = 32;

/// An id a request names: 32 lowercase hex digits once its dashes are
/// removed (a UUID as written, or the same digits without them).
/// Lowercase only, as `stdx.parse_uuid`. Null for anything else: an id
/// that names nothing is never read as another (no padding, no digits
/// dropped, no digit read as zero). The SDK reads an id `route` returns
/// by the same rule (`idParse`, `packages/ts/src/route_request.ts`).
pub fn id_parse(text: []const u8) ?u128 {
    var id: u128 = 0;
    var digits: u32 = 0;
    for (text) |char| {
        if (char == '-') continue;
        const digit: u8 = switch (char) {
            '0'...'9' => char - '0',
            'a'...'f' => char - 'a' + 10,
            else => return null,
        };
        if (digits == id_digits) return null;
        id = (id << 4) | digit;
        digits += 1;
    }
    assert(digits <= id_digits);
    if (digits < id_digits) return null;
    return id;
}

/// The id a matched route's path names: its `:id`, read by `id_parse`.
/// Zero when the pattern has none, as for a list page: an absent id is
/// the zero id. Null when its `:id` is not an id: the route does not
/// match that path.
pub fn route_params_id(params: *const RouteParams) ?u128 {
    assert(params.len <= max_route_params);
    const text = params.get("id") orelse return 0;
    // `match_route` gives no empty segment.
    assert(text.len > 0);
    return id_parse(text);
}

/// Count :param segments in a route pattern at comptime.
pub fn count_params(comptime pattern: []const u8) comptime_int {
    var count: comptime_int = 0;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == ':') count += 1;
    }
    return count;
}

/// Match a URL path against a route pattern. Returns extracted params
/// or null if the path doesn't match. Pattern segments are literal
/// strings or `:name` params. The path must have the same number of
/// segments as the pattern.
///
/// Example: match_route("/products/abc123", "/products/:id")
///   → RouteParams with id = "abc123"
///
/// The path must start with /. Leading slash is stripped before matching.
pub fn match_route(path: []const u8, comptime pattern: []const u8) ?RouteParams {
    comptime {
        assert(pattern.len > 0 and pattern[0] == '/'); // pattern must start with /
        assert(count_params(pattern) <= max_route_params); // pattern fits RouteParams
    }
    if (path.len == 0 or path[0] != '/') return null;

    // Root pattern matches root path.
    if (comptime std.mem.eql(u8, pattern, "/")) {
        return if (path.len == 1) RouteParams{} else null;
    }

    // Strip leading slash from both — then split on /.
    const path_rest = path[1..];
    const has_leading_slash = pattern.len > 0 and pattern[0] == '/';
    comptime var pat_rest: []const u8 = if (has_leading_slash) pattern[1..] else pattern;

    var params = RouteParams{};

    // Walk pattern segments at comptime, match against path at runtime.
    comptime var seg_index: u32 = 0;
    var path_pos: usize = 0;

    inline while (true) {
        // Find next pattern segment.
        const pat_slash = comptime std.mem.indexOf(u8, pat_rest, "/");
        const pat_seg = comptime if (pat_slash) |s| pat_rest[0..s] else pat_rest;
        comptime {
            pat_rest = if (pat_slash) |s| pat_rest[s + 1 ..] else "";
        }

        // Find next path segment.
        if (path_pos > path_rest.len) return null;
        const path_remaining = path_rest[path_pos..];
        const path_slash = std.mem.indexOfScalar(u8, path_remaining, '/');
        const path_seg = if (path_slash) |s| path_remaining[0..s] else path_remaining;

        // Empty path segment = path is shorter than pattern.
        if (path_seg.len == 0 and pat_seg.len > 0) return null;

        if (comptime pat_seg.len > 0 and pat_seg[0] == ':') {
            // Param segment — extract value.
            if (path_seg.len == 0) return null;
            params.keys[params.len] = comptime pat_seg[1..];
            params.values[params.len] = path_seg;
            params.len += 1;
        } else {
            // Literal segment — must match exactly.
            if (!std.mem.eql(u8, path_seg, comptime pat_seg)) return null;
        }

        path_pos += path_seg.len + 1; // +1 for the slash
        seg_index += 1;

        // End of pattern?
        if (comptime pat_rest.len == 0) {
            // Path must also be at the end — no extra segments.
            if (path_slash != null) return null;
            return params;
        }
    }
}

// =====================================================================
// Tests
// =====================================================================

test "json_string_field extracts value" {
    const json =
        \\{"name":"hello","other":"world"}
    ;
    var out: [16]u8 = undefined;
    try std.testing.expectEqualSlices(u8, "hello", json_string_field(json, "name", &out).?);
    try std.testing.expectEqualSlices(u8, "world", json_string_field(json, "other", &out).?);
}

test "json_string_field: an escaped quote does not end a value, and escapes are decoded" {
    var out: [32]u8 = undefined;
    // The shop stored `Bob\` for this name: its reader ended the value
    // at the escaped quote.
    try std.testing.expectEqualStrings("Bob\"s shop", json_string_field(
        \\{"name":"Bob\"s shop","price_cents":1}
    , "name", &out).?);
    try std.testing.expectEqualStrings("a\\b\nc\u{e9}\u{1f600}", json_string_field(
        \\{"name":"a\\b\nc\u00e9\ud83d\ude00"}
    , "name", &out).?);
    try std.testing.expectEqual(@as(?u32, 1), json_u32_field(
        \\{"name":"Bob\"s shop","price_cents":1}
    , "price_cents"));
    // Cut short, an unknown escape, a raw control byte, too long for
    // `out`: no value. A body that ended in a backslash inside the
    // string once stepped the reader one past its end.
    const none: ?[]const u8 = null;
    try std.testing.expectEqual(none, json_string_field("{\"name\":\"\\", "name", &out));
    try std.testing.expectEqual(none, json_string_field("{\"name\":\"a\\\"", "name", &out));
    try std.testing.expectEqual(none, json_string_field("{\"name\":\"abc", "name", &out));
    try std.testing.expectEqual(none, json_string_field("{\"name\":\"ab\\", "name", &out));
    try std.testing.expectEqual(none, json_string_field("{\"name\":\"ab\\q\"}", "name", &out));
    try std.testing.expectEqual(none, json_string_field("{\"name\":\"a\x01\"}", "name", &out));
    try std.testing.expectEqual(none, json_string_field(
        "{\"name\":\"" ++ "a" ** 33 ++ "\"}",
        "name",
        &out,
    ));
    try std.testing.expectEqualStrings("a" ** 32, json_string_field(
        "{\"name\":\"" ++ "a" ** 32 ++ "\"}",
        "name",
        &out,
    ).?);
}

test "json_value_find: a longer name, and a value equal to the name, are not the key" {
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("y", json_string_field(
        \\{"idx":"x","id":"y"}
    , "id", &out).?);
    try std.testing.expectEqualStrings("y", json_string_field(
        \\{"other":"id","id":"y"}
    , "id", &out).?);
    try std.testing.expectEqualStrings("y", json_string_field("{\"id\" :\t\n\"y\"}", "id", &out).?);
    try std.testing.expectEqual(@as(?[]const u8, null), json_string_field(
        \\{"id"}
    , "id", &out));
}

test "json_u32_field extracts number" {
    const json =
        \\{"price_cents":1999,"inventory":42}
    ;
    try std.testing.expectEqual(json_u32_field(json, "price_cents").?, 1999);
    try std.testing.expectEqual(json_u32_field(json, "inventory").?, 42);
}

test "json_bool_field extracts boolean" {
    try std.testing.expectEqual(json_bool_field(
        \\{"active":true}
    , "active").?, true);
    try std.testing.expectEqual(json_bool_field(
        \\{"active":false}
    , "active").?, false);
}

test "query_param extracts values" {
    try std.testing.expectEqualSlices(u8, query_param("foo=bar&baz=qux", "foo").?, "bar");
    try std.testing.expectEqualSlices(u8, query_param("foo=bar&baz=qux", "baz").?, "qux");
    try std.testing.expect(query_param("foo=bar", "missing") == null);
}

// --- match_route tests ---

test "match_route: root" {
    const r = match_route("/", "/").?;
    try std.testing.expectEqual(@as(u8, 0), r.len);
}

test "match_route: root rejects non-root" {
    try std.testing.expect(match_route("/products", "/") == null);
}

test "match_route: literal path" {
    const r = match_route("/products", "/products").?;
    try std.testing.expectEqual(@as(u8, 0), r.len);
}

test "match_route: literal rejects wrong segment" {
    try std.testing.expect(match_route("/orders", "/products") == null);
}

test "match_route: single param" {
    const r = match_route("/products/abc123", "/products/:id").?;
    try std.testing.expectEqual(@as(u8, 1), r.len);
    try std.testing.expectEqualSlices(u8, r.get("id").?, "abc123");
}

test "match_route: two params" {
    const r = match_route(
        "/products/abc/transfer_inventory/def",
        "/products/:id/transfer_inventory/:sub_id",
    ).?;
    try std.testing.expectEqual(@as(u8, 2), r.len);
    try std.testing.expectEqualSlices(u8, r.get("id").?, "abc");
    try std.testing.expectEqualSlices(u8, r.get("sub_id").?, "def");
}

test "match_route: sub-resource" {
    const r = match_route("/orders/abc123/complete", "/orders/:id/complete").?;
    try std.testing.expectEqualSlices(u8, r.get("id").?, "abc123");
}

test "match_route: rejects extra segments" {
    try std.testing.expect(match_route("/products/abc/extra", "/products/:id") == null);
}

test "match_route: rejects too few segments" {
    try std.testing.expect(match_route("/products", "/products/:id") == null);
}

test "match_route: rejects empty path" {
    try std.testing.expect(match_route("", "/products") == null);
}

test "match_route: multi-segment literal" {
    const r = match_route("/login/verify", "/login/verify").?;
    try std.testing.expectEqual(@as(u8, 0), r.len);
}

test "match_route: login code" {
    const r = match_route("/login/code", "/login/code").?;
    try std.testing.expectEqual(@as(u8, 0), r.len);
}

test "match_route: inventory sub-resource" {
    const r = match_route("/products/abc123/inventory", "/products/:id/inventory").?;
    try std.testing.expectEqualSlices(u8, r.get("id").?, "abc123");
}

test "id_parse: 32 lowercase hex digits, dashes ignored" {
    const id: u128 = 0xaabbccdd11223344aabbccdd11223344;
    try std.testing.expectEqual(id, id_parse("aabbccdd11223344aabbccdd11223344").?);
    try std.testing.expectEqual(id, id_parse("aabbccdd-1122-3344-aabb-ccdd11223344").?);
    try std.testing.expectEqual(id, id_parse("-aabbccdd11223344aabbccdd11223344--").?);
    try std.testing.expectEqual(@as(u128, 0), id_parse("0" ** 32).?);
    try std.testing.expectEqual(std.math.maxInt(u128), id_parse("f" ** 32).?);
}

test "id_parse: anything else is no id, never another one" {
    const refused = [_][]const u8{
        "",
        "-",
        "ff",
        "a" ** 31,
        "a" ** 33,
        "a" ** 64,
        "AABBCCDD11223344AABBCCDD11223344",
        "aabbccdd11223344aabbccdd1122334g",
        "aabbccdd11223344aabbccdd1122334 ",
        "aabbccdd11223344aabbccdd11223344/",
        "x')%3Balert(1)%3B('",
    };
    for (refused) |text| try std.testing.expectEqual(@as(?u128, null), id_parse(text));
}

test "route_params_id: no :id is the zero id; a :id that is no id matches nothing" {
    const list = match_route("/products", "/products").?;
    try std.testing.expectEqual(@as(?u128, 0), route_params_id(&list));
    const one = match_route("/products/" ++ "0" ** 31 ++ "7", "/products/:id").?;
    try std.testing.expectEqual(@as(?u128, 7), route_params_id(&one));
    const bad = match_route("/products/abc123", "/products/:id").?;
    try std.testing.expectEqual(@as(?u128, null), route_params_id(&bad));
    // Another parameter is not the id.
    const sub = match_route(
        "/collections/" ++ "0" ** 31 ++ "1" ++ "/products/x",
        "/collections/:id/products/:sub_id",
    ).?;
    try std.testing.expectEqual(@as(?u128, 1), route_params_id(&sub));
}
