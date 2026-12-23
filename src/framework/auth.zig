const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const maybe = stdx.maybe;

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const key_length = HmacSha256.key_length;

// --- Cookie-based identity ---
//
// One cookie, `__Host-tiger_id`, holds who a browser is: its visitor id (one
// per browser, minted for anyone who arrives without a valid cookie),
// its user id (zero when nobody is signed in) and the time it was
// issued, signed together. Signed in is `user != 0`; there is no kind
// byte to agree with it. What the server keeps is per user, not per
// browser: a cutoff written when a user is revoked. A cookie of the
// user issued at or before it names nobody, and so does one issued
// more than `constants.session_lifetime_ms` ago. Signing out rewrites
// this browser's cookie only: a copy of the old one is still valid
// until one of those ends it (docs/internal/decision-sessions.md).
// The checks against the time and the cutoffs are the state
// machine's (`resolve_identity`); this file signs and verifies.

/// Cookie name used for identity. The `__Host-` prefix makes a browser
/// keep it only when it was set `Secure`, with `Path=/` and no
/// `Domain`, by the host itself over HTTPS (or `http://localhost`, which
/// browsers treat as secure): a sibling subdomain cannot set or shadow
/// it. That holds only because the parser compares a cookie's name
/// whole (`http.cookie_pairs_scan`). A cookie under the name before
/// (`tiger_id`) is not read: its browser is a new visitor once.
pub const cookie_name = "__Host-tiger_id";

/// Cookie value: "<32 hex visitor>.<32 hex user>.<16 hex issued>.<64
/// hex HMAC>", 147 bytes, lowercase hex only, so that one identity has
/// one spelling and any byte changed is a cookie that does not verify.
/// The HMAC is over the raw bytes of the two ids and the issue time
/// (40), in the order written. A cookie of another length (the 130
/// bytes before the issue time) is refused as any malformed one is.
pub const cookie_value_max = 32 + 1 + 32 + 1 + 16 + 1 + 64;

/// The bytes the HMAC is over: visitor (16), user (16), issued (8).
const signed_size = 16 + 16 + 8;

const cookie_separator = '.';

/// `Secure`, `Path=/` and no `Domain`: what the `__Host-` prefix
/// requires, or the browser drops the cookie. `HttpOnly`: no script
/// reads it. `SameSite=Lax`: a cross-site request other than a top-level
/// GET is sent without it (the cross-site refusal, `cross_site.zig`,
/// covers what Lax does not).
const cookie_suffix = "; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=31536000\r\n";

/// Full Set-Cookie header line including CRLF: 235 bytes. Signing out
/// writes the same header (the user id zero), not an expired cookie:
/// the browser stays the same visitor.
pub const set_cookie_header_max = "Set-Cookie: ".len + cookie_name.len + "=".len +
    cookie_value_max + cookie_suffix.len;

comptime {
    assert(cookie_value_max == 147);
    assert(cookie_suffix.len == 60);
    assert(set_cookie_header_max == 235);
    // The prefix's rules, held by the header this file writes.
    assert(std.mem.startsWith(u8, cookie_name, "__Host-"));
    assert(std.mem.indexOf(u8, cookie_suffix, "; Secure;") != null);
    assert(std.mem.indexOf(u8, cookie_suffix, "; Path=/;") != null);
    assert(std.mem.indexOf(u8, cookie_suffix, "Domain") == null);
}

/// What a cookie says: the browser's visitor id, never zero, the user
/// id signed in on it, zero for nobody, and when it was issued, in
/// milliseconds since the Unix epoch, never zero or less (the
/// server's clock, `Revocations.stamp` for a sign-in).
pub const CookieIdentity = struct {
    visitor: u128,
    user: u128,
    issued_ms: i64,
};

/// Sign a cookie value. Returns a slice into buf.
pub fn sign_cookie(
    buf: *[cookie_value_max]u8,
    identity: CookieIdentity,
    key: *const [key_length]u8,
) []const u8 {
    assert(identity.visitor != 0);
    assert(identity.issued_ms > 0);
    maybe(identity.user == 0);

    const signed = signed_bytes(identity);
    write_hex(buf[0..32], signed[0..16]);
    buf[32] = cookie_separator;
    write_hex(buf[33..65], signed[16..32]);
    buf[65] = cookie_separator;
    write_hex(buf[66..82], signed[32..40]);
    buf[82] = cookie_separator;
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, &signed, key);
    write_hex(buf[83..147], &mac);

    return buf[0..cookie_value_max];
}

/// Verify a cookie value. Returns its identity if it is one this key
/// signed, null otherwise: another length (an old cookie's), another
/// separator, a character that is not lowercase hex, a visitor id of
/// zero, an issue time of zero or less, or a signature that does not
/// match. Whether the session it names is still valid is not asked
/// here (`StateMachine.resolve_identity`).
pub fn verify_cookie(value: []const u8, key: *const [key_length]u8) ?CookieIdentity {
    if (value.len != cookie_value_max) return null;
    if (value[32] != cookie_separator) return null;
    if (value[65] != cookie_separator) return null;
    if (value[82] != cookie_separator) return null;

    var signed: [signed_size]u8 = undefined;
    signed[0..16].* = parse_hex(16, value[0..32]) orelse return null;
    signed[16..32].* = parse_hex(16, value[33..65]) orelse return null;
    signed[32..40].* = parse_hex(8, value[66..82]) orelse return null;
    const claimed_mac = parse_hex(HmacSha256.mac_length, value[83..147]) orelse return null;

    var expected_mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&expected_mac, &signed, key);
    if (!std.crypto.utils.timingSafeEql([HmacSha256.mac_length]u8, expected_mac, claimed_mac)) {
        return null;
    }

    const identity: CookieIdentity = .{
        .visitor = std.mem.readInt(u128, signed[0..16], .big),
        .user = std.mem.readInt(u128, signed[16..32], .big),
        .issued_ms = std.mem.readInt(i64, signed[32..40], .big),
    };
    // Never signed: `sign_cookie` asserts both.
    if (identity.visitor == 0) return null;
    if (identity.issued_ms <= 0) return null;
    return identity;
}

/// The bytes the HMAC is over: visitor, user and issue time, each
/// big-endian, so that the hex reads as the number.
fn signed_bytes(identity: CookieIdentity) [signed_size]u8 {
    var signed: [signed_size]u8 = undefined;
    std.mem.writeInt(u128, signed[0..16], identity.visitor, .big);
    std.mem.writeInt(u128, signed[16..32], identity.user, .big);
    std.mem.writeInt(i64, signed[32..40], identity.issued_ms, .big);
    return signed;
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
    const out: CookieIdentity = .{ .visitor = 42, .user = 0, .issued_ms = 1 };
    const signed_out = sign_cookie(&buf, out, test_key);
    try std.testing.expectEqual(cookie_value_max, signed_out.len);
    try std.testing.expectEqual(out, verify_cookie(signed_out, test_key).?);
    const big: u128 = std.math.maxInt(u128);
    const in: CookieIdentity = .{
        .visitor = big,
        .user = 7,
        .issued_ms = std.math.maxInt(i64),
    };
    const signed_in = sign_cookie(&buf, in, test_key);
    try std.testing.expectEqual(in, verify_cookie(signed_in, test_key).?);
    try std.testing.expectEqual(@as(u8, '.'), buf[32]);
    try std.testing.expectEqual(@as(u8, '.'), buf[65]);
    try std.testing.expectEqual(@as(u8, '.'), buf[82]);
    try std.testing.expectEqualStrings("0" ** 31 ++ "7", buf[33..65]);
    try std.testing.expectEqualStrings("7" ++ "f" ** 15, buf[66..82]);
}

test "cookie: each byte changed, in any of its bits, is refused" {
    var prng = stdx.PRNG.from_seed_testing();
    var buf: [cookie_value_max]u8 = undefined;
    const identity: CookieIdentity = .{
        .visitor = prng.int(u128) | 1,
        .user = prng.int(u128),
        .issued_ms = @intCast(prng.range_inclusive(u64, 1, std.math.maxInt(i64))),
    };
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

test "cookie: another key, another length, uppercase, a visitor or a time of zero are refused" {
    var buf: [cookie_value_max]u8 = undefined;
    _ = sign_cookie(&buf, .{ .visitor = 0xabcdef, .user = 0xfe, .issued_ms = 0xabc }, test_key);
    const other_key: *const [key_length]u8 = "tiger-web-test-key-0123456789ab?";
    try std.testing.expect(verify_cookie(&buf, other_key) == null);
    try std.testing.expect(verify_cookie(buf[0 .. cookie_value_max - 1], test_key) == null);
    try std.testing.expect(verify_cookie("", test_key) == null);

    var upper = buf;
    for (&upper) |*c| {
        if (c.* >= 'a' and c.* <= 'f') c.* -= 32;
    }
    try std.testing.expect(verify_cookie(&upper, test_key) == null);

    // Signed with the key, and never made by `sign_cookie`: a visitor of
    // zero, an issue time of zero, a time before the epoch.
    const forged = [_]struct { visitor: u128, issued_ms: i64 }{
        .{ .visitor = 0, .issued_ms = 1 },
        .{ .visitor = 1, .issued_ms = 0 },
        .{ .visitor = 1, .issued_ms = -1 },
    };
    for (forged) |case| {
        const value = test_sign_unchecked(.{
            .visitor = case.visitor,
            .user = 0,
            .issued_ms = case.issued_ms,
        });
        try std.testing.expect(verify_cookie(&value, test_key) == null);
    }
}

test "cookie: the formats before (97 bytes, one id; 130 bytes, no issue time) are refused" {
    // "<32 hex id>-<64 hex HMAC>", as cookies were before sessions.
    const old = "0" ** 31 ++ "1" ++ "-" ++ "a" ** 64;
    try std.testing.expectEqual(@as(usize, 97), old.len);
    try std.testing.expect(verify_cookie(old, test_key) == null);
    // "<visitor>.<user>.<HMAC over the two ids>", as cookies were before
    // revocation, signed with this key.
    var ids: [32]u8 = undefined;
    std.mem.writeInt(u128, ids[0..16], 42, .big);
    std.mem.writeInt(u128, ids[16..32], 7, .big);
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, &ids, test_key);
    var before: [130]u8 = undefined;
    write_hex(before[0..32], ids[0..16]);
    before[32] = '.';
    write_hex(before[33..65], ids[16..32]);
    before[65] = '.';
    write_hex(before[66..130], &mac);
    try std.testing.expect(verify_cookie(&before, test_key) == null);
}

test "format_set_cookie_header: the whole header, its value verifies" {
    var buf: [set_cookie_header_max]u8 = undefined;
    const identity: CookieIdentity = .{ .visitor = 42, .user = 9, .issued_ms = 1_000 };
    const hdr = format_set_cookie_header(&buf, identity, test_key);
    try std.testing.expectEqual(set_cookie_header_max, hdr.len);
    const prefix = "Set-Cookie: __Host-tiger_id=";
    try std.testing.expect(std.mem.startsWith(u8, hdr, prefix));
    try std.testing.expect(std.mem.endsWith(
        u8,
        hdr,
        "; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=31536000\r\n",
    ));
    try std.testing.expect(std.mem.endsWith(u8, hdr, cookie_suffix));
    const cookie_val = hdr[prefix.len .. hdr.len - cookie_suffix.len];
    try std.testing.expectEqual(identity, verify_cookie(cookie_val, test_key).?);
}

/// A cookie signed with the test key whatever its fields: what
/// `sign_cookie` refuses to make.
fn test_sign_unchecked(identity: CookieIdentity) [cookie_value_max]u8 {
    var value: [cookie_value_max]u8 = undefined;
    const signed = signed_bytes(identity);
    write_hex(value[0..32], signed[0..16]);
    value[32] = cookie_separator;
    write_hex(value[33..65], signed[16..32]);
    value[65] = cookie_separator;
    write_hex(value[66..82], signed[32..40]);
    value[82] = cookie_separator;
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, &signed, test_key);
    write_hex(value[83..147], &mac);
    return value;
}
