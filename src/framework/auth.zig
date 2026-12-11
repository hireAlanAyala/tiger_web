const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const maybe = stdx.maybe;

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const key_length = HmacSha256.key_length;

// --- Cookie-based identity ---
//
// One cookie, `tiger_id`, holds who a browser is: its visitor id (one
// per browser, minted for anyone who arrives without a valid cookie)
// and its user id (zero when nobody is signed in), signed together.
// Signed in is `user != 0`; there is no kind byte to agree with it.
// Nothing about a session is kept on the server: signing out rewrites
// the cookie with the user id zero, and a copy of the old cookie still
// verifies (docs/internal/decision-sessions.md).

/// Cookie name used for identity.
pub const cookie_name = "tiger_id";

/// Cookie value: "<32 hex visitor>.<32 hex user>.<64 hex HMAC>", 130
/// bytes, lowercase hex only, so that one identity has one spelling
/// and any byte changed is a cookie that does not verify. The HMAC is
/// over the two ids' raw bytes (32), in the order written.
pub const cookie_value_max = 32 + 1 + 32 + 1 + 64;

const cookie_separator = '.';

const cookie_suffix = "; Path=/; HttpOnly; SameSite=Lax; Max-Age=31536000\r\n";

/// Full Set-Cookie header line including CRLF: 203 bytes. Signing out
/// writes the same header (the user id zero), not an expired cookie:
/// the browser stays the same visitor.
pub const set_cookie_header_max = "Set-Cookie: ".len + cookie_name.len + "=".len +
    cookie_value_max + cookie_suffix.len;

comptime {
    assert(cookie_value_max == 130);
    assert(cookie_suffix.len == 52);
    assert(set_cookie_header_max == 203);
}

/// What a cookie says: the browser's visitor id, never zero, and the
/// user id signed in on it, zero for nobody.
pub const CookieIdentity = struct {
    visitor: u128,
    user: u128,
};

/// Sign a cookie value. Returns a slice into buf.
pub fn sign_cookie(
    buf: *[cookie_value_max]u8,
    identity: CookieIdentity,
    key: *const [key_length]u8,
) []const u8 {
    assert(identity.visitor != 0);
    maybe(identity.user == 0);

    const ids = ids_bytes(identity);
    write_hex(buf[0..32], ids[0..16]);
    buf[32] = cookie_separator;
    write_hex(buf[33..65], ids[16..32]);
    buf[65] = cookie_separator;
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, &ids, key);
    write_hex(buf[66..130], &mac);

    return buf[0..cookie_value_max];
}

/// Verify a cookie value. Returns its identity if it is one this key
/// signed, null otherwise: another length (an old cookie's), another
/// separator, a character that is not lowercase hex, a visitor id of
/// zero, or a signature that does not match.
pub fn verify_cookie(value: []const u8, key: *const [key_length]u8) ?CookieIdentity {
    if (value.len != cookie_value_max) return null;
    if (value[32] != cookie_separator) return null;
    if (value[65] != cookie_separator) return null;

    var ids: [32]u8 = undefined;
    ids[0..16].* = parse_hex(16, value[0..32]) orelse return null;
    ids[16..32].* = parse_hex(16, value[33..65]) orelse return null;
    const claimed_mac = parse_hex(HmacSha256.mac_length, value[66..130]) orelse return null;

    var expected_mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&expected_mac, &ids, key);
    if (!std.crypto.utils.timingSafeEql([HmacSha256.mac_length]u8, expected_mac, claimed_mac)) {
        return null;
    }

    const identity: CookieIdentity = .{
        .visitor = std.mem.readInt(u128, ids[0..16], .big),
        .user = std.mem.readInt(u128, ids[16..32], .big),
    };
    // Never signed: `sign_cookie` asserts it.
    if (identity.visitor == 0) return null;
    return identity;
}

/// The bytes the HMAC is over: visitor then user, each big-endian, so
/// that the hex reads as the number.
fn ids_bytes(identity: CookieIdentity) [32]u8 {
    var ids: [32]u8 = undefined;
    std.mem.writeInt(u128, ids[0..16], identity.visitor, .big);
    std.mem.writeInt(u128, ids[16..32], identity.user, .big);
    return ids;
}

/// Format the whole Set-Cookie header line for `identity`. Returns a
/// slice into buf.
pub fn format_set_cookie_header(
    buf: *[set_cookie_header_max]u8,
    identity: CookieIdentity,
    key: *const [key_length]u8,
) []const u8 {
    var pos: usize = 0;

    const prefix = "Set-Cookie: " ++ cookie_name ++ "=";
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..prefix.len], prefix);
    pos += prefix.len;

    var cookie_buf: [cookie_value_max]u8 = undefined;
    const cookie_val = sign_cookie(&cookie_buf, identity, key);
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..cookie_val.len], cookie_val);
    pos += cookie_val.len;

    stdx.copy_disjoint(.exact, u8, buf[pos..][0..cookie_suffix.len], cookie_suffix);
    pos += cookie_suffix.len;

    assert(pos == set_cookie_header_max);
    return buf[0..pos];
}

// --- Hex helpers ---

/// Write bytes as lowercase hex into an output buffer.
fn write_hex(out: []u8, bytes: []const u8) void {
    assert(out.len == bytes.len * 2);
    const hex = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
}

/// Parse a hex string into a fixed-size byte array. Returns null on invalid hex.
fn parse_hex(comptime N: usize, input: *const [N * 2]u8) ?[N]u8 {
    var result: [N]u8 = undefined;
    for (0..N) |i| {
        const hi = hex_digit(input[i * 2]) orelse return null;
        const lo = hex_digit(input[i * 2 + 1]) orelse return null;
        result[i] = (hi << 4) | lo;
    }
    return result;
}

fn hex_digit(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    // Not uppercase: `sign_cookie` writes lowercase, and a second
    // spelling of one cookie would be a changed byte that verifies.
    return null;
}

// =====================================================================
// Tests
// =====================================================================

const test_key: *const [key_length]u8 = "tiger-web-test-key-0123456789ab!";

test "cookie: round trip, signed out and signed in" {
    var buf: [cookie_value_max]u8 = undefined;
    const signed_out = sign_cookie(&buf, .{ .visitor = 42, .user = 0 }, test_key);
    try std.testing.expectEqual(cookie_value_max, signed_out.len);
    try std.testing.expectEqual(
        CookieIdentity{ .visitor = 42, .user = 0 },
        verify_cookie(signed_out, test_key).?,
    );
    const big: u128 = std.math.maxInt(u128);
    const signed_in = sign_cookie(&buf, .{ .visitor = big, .user = 7 }, test_key);
    try std.testing.expectEqual(
        CookieIdentity{ .visitor = big, .user = 7 },
        verify_cookie(signed_in, test_key).?,
    );
    try std.testing.expectEqual(@as(u8, '.'), buf[32]);
    try std.testing.expectEqual(@as(u8, '.'), buf[65]);
    try std.testing.expectEqualStrings("0" ** 31 ++ "7", buf[33..65]);
}

test "cookie: each byte changed, in any of its bits, is refused" {
    var prng = stdx.PRNG.from_seed_testing();
    var buf: [cookie_value_max]u8 = undefined;
    const identity: CookieIdentity = .{ .visitor = prng.int(u128) | 1, .user = prng.int(u128) };
    _ = sign_cookie(&buf, identity, test_key);
    try std.testing.expect(verify_cookie(&buf, test_key) != null);
    for (0..cookie_value_max) |index| {
        for (0..8) |bit| {
            var changed = buf;
            changed[index] ^= @as(u8, 1) << @intCast(bit);
            try std.testing.expect(verify_cookie(&changed, test_key) == null);
        }
    }
}

test "cookie: another key, another length, uppercase and a visitor of zero are refused" {
    var buf: [cookie_value_max]u8 = undefined;
    _ = sign_cookie(&buf, .{ .visitor = 0xabcdef, .user = 0xfe }, test_key);
    const other_key: *const [key_length]u8 = "tiger-web-test-key-0123456789ab?";
    try std.testing.expect(verify_cookie(&buf, other_key) == null);
    try std.testing.expect(verify_cookie(buf[0..129], test_key) == null);
    try std.testing.expect(verify_cookie("", test_key) == null);

    var upper = buf;
    for (&upper) |*c| {
        if (c.* >= 'a' and c.* <= 'f') c.* -= 32;
    }
    try std.testing.expect(verify_cookie(&upper, test_key) == null);

    // A visitor of zero, signed with the key: never one `sign_cookie`
    // makes, and refused.
    var zero: [cookie_value_max]u8 = undefined;
    @memset(zero[0..32], '0');
    zero[32] = '.';
    @memset(zero[33..65], '0');
    zero[65] = '.';
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, &([_]u8{0} ** 32), test_key);
    write_hex(zero[66..130], &mac);
    try std.testing.expect(verify_cookie(&zero, test_key) == null);
}

test "cookie: the old format (97 bytes, one id) is refused" {
    // "<32 hex id>-<64 hex HMAC>", as cookies were before sessions.
    const old = "0" ** 31 ++ "1" ++ "-" ++ "a" ** 64;
    try std.testing.expectEqual(@as(usize, 97), old.len);
    try std.testing.expect(verify_cookie(old, test_key) == null);
}

test "format_set_cookie_header: the whole header, its value verifies" {
    var buf: [set_cookie_header_max]u8 = undefined;
    const hdr = format_set_cookie_header(&buf, .{ .visitor = 42, .user = 9 }, test_key);
    try std.testing.expectEqual(set_cookie_header_max, hdr.len);
    const prefix = "Set-Cookie: tiger_id=";
    try std.testing.expect(std.mem.startsWith(u8, hdr, prefix));
    try std.testing.expect(std.mem.endsWith(u8, hdr, cookie_suffix));
    const cookie_val = hdr[prefix.len .. hdr.len - cookie_suffix.len];
    try std.testing.expectEqual(
        CookieIdentity{ .visitor = 42, .user = 9 },
        verify_cookie(cookie_val, test_key).?,
    );
}
