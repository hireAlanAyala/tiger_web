//! The server refuses a cross-site write (`docs/plans/audit-build-1.md`,
//! section 4; the owner's verdict on piece 7 of the syntax audit).
//!
//! `SameSite=Lax` keeps the cookie off a form another site posts to the
//! server, and that is not enough: a request without the cookie is a new
//! visitor, so a post to a sign-in signs the browser into the account of
//! whoever made the form. The browser says where a request comes from,
//! in two headers a page cannot set: `Sec-Fetch-Site` (every current
//! browser) and `Origin` (older ones, and every cross-origin request).
//! For a request that is not a GET, before it is anyone's (no visitor,
//! no slot, no handler):
//!
//! - `Sec-Fetch-Site` present decides alone: `same-origin` and `none`
//!   (typed in the address bar, a bookmark) pass, anything else is
//!   refused, `same-site` included (a sibling subdomain is another
//!   site's code).
//! - Absent, `Origin` present: `null` (a sandboxed frame, a file, a
//!   redirect across origins) is refused. Otherwise its host and port
//!   must be the request's `Host`'s: compared without case, a missing
//!   port taken as the default of the Origin's scheme, an IPv6 host in
//!   its brackets. No `Host` to compare with is refused.
//! - Neither present passes: a script, `curl`, or a browser older than
//!   both, which `SameSite=Lax` still covers for all but the sign-in.
//!
//! A request that repeats `Sec-Fetch-Site` or `Origin` is refused, a GET
//! too: which of the two counts would be a guess, and no browser sends
//! either twice. `X-Forwarded-Host` is never read: a proxy in front must
//! pass `Host` on. Not taken: comparing with a configured origin.
//!
//! `decide` is pure, so every row is a unit test and a fuzzer's oracle.
//! The server answers a refusal with the failure page, outcome `failed`
//! (asking again cannot work), and no failure record: no slot was taken
//! (`Server.Failures.cross_site_refuse`). `Refusals` bounds its warnings
//! per tick.

const std = @import("std");
const assert = std.debug.assert;

const http = @import("http.zig");
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.cross_site));

/// The longest `Host` compared: a DNS name of 253 characters (RFC 1035,
/// 255 octets on the wire, its length bytes and root aside) and a port
/// (`:65535`). A bracketed IPv6 address is at most 47. What a longer one
/// gets: a write that has to compare with it is refused
/// (`host_too_long`); a GET and a write decided by `Sec-Fetch-Site`
/// never look. Also the most of it the development page shows.
pub const host_max = 253 + ":65535".len;

/// The longest `Origin` compared: `https://` and the longest `Host`. An
/// origin of the server is `http` or `https` and its host, which the
/// browser writes as the `Host`; a longer scheme or host cannot be the
/// server's. A longer one gets a write refused (`origin_too_long`).
pub const origin_max = "https://".len + host_max;

/// The most of `Sec-Fetch-Site` the development page shows. The decision
/// needs no bound: the values that pass are `same-origin` and `none`,
/// and anything else is refused whatever its length. The longest value
/// the Fetch Metadata specification names is `same-origin`, 11.
pub const sec_fetch_site_shown_max = 16;

/// The most refusals warned of in one tick; past it a refusal is still
/// answered and counted, and the tick ends with one line of how many
/// were not warned of (as `failure_record.failure_records_per_tick_max`
/// bounds records). 8 a tick is 800 a second, more than any page of the
/// server's own sends by mistake; a storm past it is someone else's
/// forms, and one line a tick says so without a line each.
pub const refusals_warned_per_tick_max = 8;

comptime {
    assert(host_max == 259);
    assert(origin_max == 267);
    assert(sec_fetch_site_shown_max >= "same-origin".len);
    assert(refusals_warned_per_tick_max > 0);
}

/// What `decide` says: pass, or why the request is refused.
pub const Decision = enum(u8) {
    pass,
    sec_fetch_site_repeated,
    origin_repeated,
    /// Present, and neither `same-origin` nor `none`.
    sec_fetch_site_cross,
    origin_null,
    origin_too_long,
    /// Not `scheme://host[:port]`.
    origin_malformed,
    /// An Origin to compare and no `Host` (HTTP/1.0, or a client that
    /// sends none), or an empty one.
    host_missing,
    host_repeated,
    host_too_long,
    host_malformed,
    /// Origin and `Host` name different hosts or ports.
    origin_other_host,
};

/// Whether the request may go on: the rule above, from its method and
/// its three headers as the parser kept them. Pure, and total over any
/// bytes.
pub fn decide(method: http.Method, headers: *const http.CrossSiteHeaders) Decision {
    if (headers.sec_fetch_site == .repeated) return .sec_fetch_site_repeated;
    if (headers.origin == .repeated) return .origin_repeated;
    switch (method) {
        .get => return .pass,
        .put, .post, .delete => {},
    }
    switch (headers.sec_fetch_site) {
        .one => |value| {
            if (std.mem.eql(u8, value, "same-origin")) return .pass;
            if (std.mem.eql(u8, value, "none")) return .pass;
            return .sec_fetch_site_cross;
        },
        .absent => {},
        .repeated => unreachable,
    }
    switch (headers.origin) {
        .one => |origin| return decide_origin(origin, headers.host),
        .absent => return .pass,
        .repeated => unreachable,
    }
}

/// A write with an Origin and no `Sec-Fetch-Site`: its host and port
/// against the `Host`'s.
fn decide_origin(origin: []const u8, host: http.HeaderValue) Decision {
    assert(origin.len < http.max_header_size);
    if (std.mem.eql(u8, origin, "null")) return .origin_null;
    if (origin.len > origin_max) return .origin_too_long;
    const scheme_end = std.mem.indexOf(u8, origin, "://") orelse return .origin_malformed;
    if (scheme_end == 0) return .origin_malformed;
    const port_default = scheme_port_default(origin[0..scheme_end]);
    const origin_authority = authority_parse(origin[scheme_end + "://".len ..], port_default) orelse
        return .origin_malformed;

    const host_value = switch (host) {
        .absent => return .host_missing,
        .repeated => return .host_repeated,
        .one => |value| value,
    };
    if (host_value.len == 0) return .host_missing;
    if (host_value.len > host_max) return .host_too_long;
    // The Host has no scheme of its own: the request came to the
    // origin's, or the two differ in port and are refused below.
    const host_authority = authority_parse(host_value, port_default) orelse
        return .host_malformed;

    assert(origin_authority.name.len > 0);
    assert(host_authority.name.len > 0);
    if (!std.ascii.eqlIgnoreCase(origin_authority.name, host_authority.name)) {
        return .origin_other_host;
    }
    if (origin_authority.port != host_authority.port) return .origin_other_host;
    return .pass;
}

/// The port a scheme's URL has when it names none: HTTP's and HTTPS's.
/// Another scheme has none, and only an explicit port, or none on both
/// sides, compares equal.
fn scheme_port_default(scheme: []const u8) ?u16 {
    assert(scheme.len > 0);
    if (std.ascii.eqlIgnoreCase(scheme, "http")) return 80;
    if (std.ascii.eqlIgnoreCase(scheme, "https")) return 443;
    return null;
}

/// A host and its port, as `Host` and an Origin's authority write them.
const Authority = struct {
    /// A name or IPv4 address, or an IPv6 address with its brackets.
    name: []const u8,
    port: ?u16,
};

/// `name[:port]` or `[ipv6][:port]`, nothing else: no user, path, query
/// or fragment. An empty port is the default (RFC 3986, 6.2.3).
fn authority_parse(text: []const u8, port_default: ?u16) ?Authority {
    if (text.len == 0) return null;
    const name_len = if (text[0] == '[') name_len: {
        const close = std.mem.indexOfScalar(u8, text, ']') orelse return null;
        if (close == 1) return null;
        for (text[1..close]) |byte| {
            if (!std.ascii.isHex(byte) and byte != ':' and byte != '.') return null;
        }
        break :name_len close + 1;
    } else name_len: {
        const name_end = std.mem.indexOfScalar(u8, text, ':') orelse text.len;
        if (name_end == 0) return null;
        for (text[0..name_end]) |byte| {
            if (!name_byte_valid(byte)) return null;
        }
        break :name_len name_end;
    };
    assert(name_len > 0);
    assert(name_len <= text.len);
    const name = text[0..name_len];
    const rest = text[name_len..];
    if (rest.len == 0) return .{ .name = name, .port = port_default };
    if (rest[0] != ':') return null;
    const digits = rest[1..];
    if (digits.len == 0) return .{ .name = name, .port = port_default };
    if (digits.len > "65535".len) return null;
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    const port = std.fmt.parseUnsigned(u16, digits, 10) catch return null;
    if (port == 0) return null;
    return .{ .name = name, .port = port };
}

/// A byte of a host name as RFC 3986's `reg-name` allows it, less what
/// would end or redirect an authority (`/?#@\`, brackets, space, control
/// bytes, and anything past ASCII, which a browser sends as Punycode).
fn name_byte_valid(byte: u8) bool {
    if (byte <= ' ') return false;
    if (byte >= 0x7f) return false;
    return std.mem.indexOfScalar(u8, "/?#@\\[]", byte) == null;
}

/// The refusals' warnings: one each, at most
/// `refusals_warned_per_tick_max` a tick, the rest counted.
pub const Refusals = struct {
    tick_warned: u32 = 0,
    tick_quiet: u32 = 0,
    /// Refusals not warned of, since start.
    quiet: u64 = 0,

    /// A refusal: whether it may have its own warning.
    pub fn warn_wanted(refusals: *Refusals) bool {
        assert(refusals.tick_warned <= refusals_warned_per_tick_max);
        if (refusals.tick_quiet > 0) {
            assert(refusals.tick_warned == refusals_warned_per_tick_max);
        }
        if (refusals.tick_warned < refusals_warned_per_tick_max) {
            refusals.tick_warned += 1;
            return true;
        }
        refusals.tick_quiet += 1;
        refusals.quiet += 1;
        return false;
    }

    /// End a tick: the refusals not warned of in it, in one line.
    pub fn tick(refusals: *Refusals) void {
        assert(refusals.tick_warned <= refusals_warned_per_tick_max);
        assert(refusals.tick_quiet <= refusals.quiet);
        if (refusals.tick_quiet > 0) {
            assert(refusals.tick_warned == refusals_warned_per_tick_max);
            log.mark.warn("cross-site: {d} more writes refused in one tick, past the {d} " ++
                "warned of; {d} since start", .{
                refusals.tick_quiet,
                refusals_warned_per_tick_max,
                refusals.quiet,
            });
        }
        refusals.tick_warned = 0;
        refusals.tick_quiet = 0;
    }
};

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

/// The headers as the parser keeps them, from a test's spelling: null
/// absent, a value sent once.
fn headers_of(
    sec_fetch_site: ?[]const u8,
    origin: ?[]const u8,
    host: ?[]const u8,
) http.CrossSiteHeaders {
    return .{
        .sec_fetch_site = if (sec_fetch_site) |value| .{ .one = value } else .absent,
        .origin = if (origin) |value| .{ .one = value } else .absent,
        .host = if (host) |value| .{ .one = value } else .absent,
    };
}

/// `decision` for every write, and a GET passed: a GET is never refused
/// for what it carries once.
fn check(
    sec_fetch_site: ?[]const u8,
    origin: ?[]const u8,
    host: ?[]const u8,
    decision: Decision,
) !void {
    const headers = headers_of(sec_fetch_site, origin, host);
    for ([_]http.Method{ .post, .put, .delete }) |method| {
        try testing.expectEqual(decision, decide(method, &headers));
    }
    try testing.expectEqual(Decision.pass, decide(.get, &headers));
}

test "decide: Sec-Fetch-Site decides alone" {
    try check("same-origin", null, null, .pass);
    try check("none", null, null, .pass);
    try check("same-site", null, null, .sec_fetch_site_cross);
    try check("cross-site", null, null, .sec_fetch_site_cross);
    try check("", null, null, .sec_fetch_site_cross);
    try check("Same-Origin", null, null, .sec_fetch_site_cross);
    try check("same-origin2", null, null, .sec_fetch_site_cross);
    // Present, it decides: an Origin that would refuse, or pass, is
    // not read.
    try check("same-origin", "https://evil.example", "shop.example", .pass);
    try check("none", "null", null, .pass);
    try check("cross-site", "https://shop.example", "shop.example", .sec_fetch_site_cross);
}

test "decide: Origin against Host when Sec-Fetch-Site is absent" {
    try check(null, "https://shop.example", "shop.example", .pass);
    try check(null, "http://localhost:3000", "localhost:3000", .pass);
    try check(null, "https://evil.example", "shop.example", .origin_other_host);
    try check(null, "https://shop.example.evil", "shop.example", .origin_other_host);
    try check(null, "https://sub.shop.example", "shop.example", .origin_other_host);
    try check(null, "null", "shop.example", .origin_null);
    try check(null, "null", null, .origin_null);
    // Neither header: passes, whatever the Host.
    try check(null, null, null, .pass);
    try check(null, null, "shop.example", .pass);
    try check(null, null, "%%bad", .pass);
}

test "decide: ports, explicit, default and different" {
    try check(null, "https://shop.example:443", "shop.example", .pass);
    try check(null, "https://shop.example", "shop.example:443", .pass);
    try check(null, "http://shop.example:80", "shop.example", .pass);
    try check(null, "http://shop.example", "shop.example:80", .pass);
    try check(null, "https://shop.example", "shop.example:", .pass);
    try check(null, "https://shop.example:", "shop.example", .pass);
    try check(null, "https://shop.example:0443", "shop.example", .pass);
    // The default is the Origin's scheme's: 80 is not HTTPS's.
    try check(null, "https://shop.example", "shop.example:80", .origin_other_host);
    try check(null, "http://shop.example", "shop.example:443", .origin_other_host);
    try check(null, "http://localhost:3000", "localhost:3001", .origin_other_host);
    try check(null, "http://localhost:3000", "localhost", .origin_other_host);
    try check(null, "http://localhost", "localhost:3000", .origin_other_host);
    // A scheme with no default: equal only port for port.
    try check(null, "ws://shop.example", "shop.example", .pass);
    try check(null, "ws://shop.example", "shop.example:80", .origin_other_host);
    try check(null, "ws://shop.example:81", "shop.example:81", .pass);
    // Not a port.
    try check(null, "https://shop.example:65536", "shop.example", .origin_malformed);
    try check(null, "https://shop.example:0", "shop.example", .origin_malformed);
    try check(null, "https://shop.example:44a", "shop.example", .origin_malformed);
    try check(null, "https://shop.example:443:443", "shop.example", .origin_malformed);
    try check(null, "https://shop.example:000443", "shop.example", .origin_malformed);
    try check(null, "https://shop.example", "shop.example:-1", .host_malformed);
    try check(null, "https://shop.example", "shop.example:99999", .host_malformed);
}

test "decide: hosts compared without case" {
    try check(null, "https://Shop.Example", "shop.example", .pass);
    try check(null, "https://shop.example", "SHOP.EXAMPLE:443", .pass);
    try check(null, "HTTPS://shop.example", "shop.example", .pass);
    try check(null, "HTTP://shop.example", "shop.example:80", .pass);
    try check(null, "https://[::1]:8443", "[::1]:8443", .pass);
}

test "decide: IPv6 in its brackets" {
    try check(null, "http://[::1]:3000", "[::1]:3000", .pass);
    try check(null, "http://[::1]", "[::1]:80", .pass);
    try check(null, "http://[2001:DB8::1]", "[2001:db8::1]", .pass);
    try check(null, "http://[::1]:3000", "[::2]:3000", .origin_other_host);
    try check(null, "http://[::1]:3000", "[::1]:3001", .origin_other_host);
    // Written another way, not compared as the same address.
    try check(null, "http://[::1]", "[0::1]", .origin_other_host);
    try check(null, "http://[::1]", "::1", .host_malformed);
    try check(null, "http://[::1", "[::1]", .origin_malformed);
    try check(null, "http://[]", "[]", .origin_malformed);
    try check(null, "http://[::1]x", "[::1]", .origin_malformed);
    try check(null, "http://[::g]", "[::g]", .origin_malformed);
}

test "decide: Origins and Hosts that are not one" {
    try check(null, "", "shop.example", .origin_malformed);
    try check(null, "NULL", "shop.example", .origin_malformed);
    try check(null, "shop.example", "shop.example", .origin_malformed);
    try check(null, "://shop.example", "shop.example", .origin_malformed);
    try check(null, "https://", "shop.example", .origin_malformed);
    try check(null, "https://shop.example/", "shop.example", .origin_malformed);
    try check(null, "https://shop.example/x", "shop.example", .origin_malformed);
    try check(null, "https://evil@shop.example", "shop.example", .origin_malformed);
    try check(null, "https://shop.example@evil", "shop.example", .origin_malformed);
    try check(null, "https://shop example", "shop example", .origin_malformed);
    try check(null, "https://:443", "shop.example", .origin_malformed);
    try check(null, "https://shop.example", "", .host_missing);
    try check(null, "https://shop.example", "shop.example/", .host_malformed);
    try check(null, "https://shop.example", ":443", .host_malformed);
    try check(null, "https://shop.example", "a@shop.example", .host_malformed);
}

test "decide: HTTP/1.0 with an Origin and no Host is refused" {
    try check(null, "http://shop.example", null, .host_missing);
    try check(null, "https://evil.example", null, .host_missing);
    // Through the parser, as an HTTP/1.0 client sends it.
    const request = "POST /x HTTP/1.0\r\nOrigin: http://shop.example\r\n\r\n";
    const parsed = http.parse_request(request, http.body_max).complete;
    try testing.expect(parsed.http_1_0);
    try testing.expectEqual(Decision.host_missing, decide(parsed.method, &parsed.cross_site));
}

test "decide: repeated headers" {
    const repeated: http.HeaderValue = .repeated;
    const once: http.HeaderValue = .{ .one = "same-origin" };
    const origin: http.HeaderValue = .{ .one = "https://shop.example" };
    const host: http.HeaderValue = .{ .one = "shop.example" };
    // Every method, a GET too.
    for (std.enums.values(http.Method)) |method| {
        try testing.expectEqual(Decision.sec_fetch_site_repeated, decide(method, &.{
            .sec_fetch_site = repeated,
            .origin = origin,
            .host = host,
        }));
        try testing.expectEqual(Decision.origin_repeated, decide(method, &.{
            .sec_fetch_site = once,
            .origin = repeated,
            .host = host,
        }));
        try testing.expectEqual(Decision.sec_fetch_site_repeated, decide(method, &.{
            .sec_fetch_site = repeated,
            .origin = repeated,
            .host = .absent,
        }));
    }
    // A repeated Host is no Host to compare with; read only for an Origin.
    try testing.expectEqual(Decision.host_repeated, decide(.post, &.{
        .sec_fetch_site = .absent,
        .origin = origin,
        .host = repeated,
    }));
    try testing.expectEqual(Decision.pass, decide(.post, &.{
        .sec_fetch_site = once,
        .origin = .absent,
        .host = repeated,
    }));
    try testing.expectEqual(Decision.pass, decide(.get, &.{
        .sec_fetch_site = .absent,
        .origin = origin,
        .host = repeated,
    }));

    // Through the parser: two lines of one header, whatever their case.
    const request = "POST /x HTTP/1.1\r\nHost: a\r\nsec-fetch-site: none\r\n" ++
        "Sec-Fetch-Site: none\r\n\r\n";
    const parsed = http.parse_request(request, http.body_max).complete;
    try testing.expectEqual(
        Decision.sec_fetch_site_repeated,
        decide(parsed.method, &parsed.cross_site),
    );
}

test "decide: values over their bounds" {
    const name_long = "a" ** (host_max - ":65535".len);
    const host_long = name_long ++ ":65535";
    comptime assert(host_long.len == host_max);
    const origin_long = "https://" ++ host_long;
    comptime assert(origin_long.len == origin_max);
    // At the bounds, compared.
    try check(null, origin_long, host_long, .pass);
    // One past.
    try check(null, origin_long ++ "5", host_long, .origin_too_long);
    try check(null, "https://" ++ name_long, host_long ++ "5", .host_too_long);
    try check(null, "null" ++ " " ** 4096, null, .origin_too_long);
    // A long Sec-Fetch-Site is no `same-origin`.
    try check("same-origin" ** 512, null, null, .sec_fetch_site_cross);
}

test "decide: every decision is reached" {
    // Pair with the cases above: a reason no case reaches is a reason
    // `decide` cannot give, or one the tests forgot.
    var reached = std.EnumSet(Decision).initEmpty();
    const values = [_]?[]const u8{
        null,           "same-origin",          "none",
        "cross-site",   "null",                 "https://shop.example",
        "shop.example", "https://evil.example", "x://",
        "a" ** 300,     "shop.example:1",       "",
    };
    for (std.enums.values(http.Method)) |method| {
        for (values) |sec_fetch_site| {
            for (values) |origin| {
                for (values) |host| {
                    reached.insert(decide(method, &headers_of(sec_fetch_site, origin, host)));
                }
            }
        }
        reached.insert(decide(method, &.{
            .sec_fetch_site = .repeated,
            .origin = .absent,
            .host = .absent,
        }));
        reached.insert(decide(method, &.{
            .sec_fetch_site = .absent,
            .origin = .repeated,
            .host = .absent,
        }));
        reached.insert(decide(method, &.{
            .sec_fetch_site = .absent,
            .origin = .{ .one = "https://shop.example" },
            .host = .repeated,
        }));
    }
    try testing.expectEqual(std.enums.values(Decision).len, reached.count());
}

test "Refusals: at most a tick's warnings, the rest counted" {
    var refusals: Refusals = .{};
    for (0..3) |_| {
        for (0..refusals_warned_per_tick_max) |_| try testing.expect(refusals.warn_wanted());
        try testing.expect(!refusals.warn_wanted());
        try testing.expect(!refusals.warn_wanted());
        try testing.expectEqual(@as(u32, 2), refusals.tick_quiet);
        const mark = marks.check("more writes refused in one tick");
        refusals.tick();
        try mark.expect_hit();
        try testing.expectEqual(@as(u32, 0), refusals.tick_warned);
    }
    try testing.expectEqual(@as(u64, 6), refusals.quiet);
    // A quiet tick says nothing.
    try testing.expect(refusals.warn_wanted());
    const mark = marks.check("cross-site:");
    refusals.tick();
    try mark.expect_not_hit();
}
