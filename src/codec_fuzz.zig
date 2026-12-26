//! Codec fuzzer — exercises the HTTP parser + route translator at the
//! network boundary. This is the public-internet attack surface;
//! `sim.zig` only sends well-formed HTTP, so the parser's behavior
//! under malformed input is not otherwise covered.
//!
//! Strategy: five input modes per iteration, weighted toward
//! adversarial-but-plausible shapes:
//!   - `random_bytes`  — pure entropy (most reject as `.invalid`).
//!   - `mostly_valid`  — start from a real request, mutate one byte.
//!   - `boundary`      — exercise edge cases (empty path, max body,
//!     conflicting headers, header injection markers).
//!   - `ruled`         — a request made of parts, each written as its
//!     rule allows or, for at most one, as it refuses: the version, the
//!     `Content-Length`, a `Transfer-Encoding`, a header's name and its
//!     value; and `Connection` lines of tokens. Its verdict is known:
//!     refused when one part breaks its rule, else read whole, its body
//!     and whether its connection is kept the model's. Without it the
//!     removal of any of those rules passed every mode here.
//!   - `too_large`     — a request over one of the limits (its body's
//!     stated length, its address, its headers), well formed or with one
//!     rule broken. Its verdict is known: which limit and who asked, or
//!     refused as malformed.
//!
//! Invariants asserted:
//!   - `parse_request` returns one of its enum's variants — must not
//!     panic, infinite-loop, or return out-of-bounds slices.
//!   - For `.complete`: `total_len <= buf.len`, body length matches
//!     advertised Content-Length, slices live inside the input buffer.
//!   - `app.translate` must accept any (method, path, body) triple
//!     `parse_request` returned without crashing — null is fine,
//!     a typed Message is fine, panic is not.
//!   - The identity cookie and the cross-site headers, when kept, are
//!     slices of the input; `cross_site.decide` is total over them, and
//!     a GET is refused only for a repeated header.
//!   - A request generated unmutated with a known cookie and cross-site
//!     headers (`cookie_cases`, `cross_site_cases`) is read exactly as
//!     the case says: the cookie's value, and the decision.
//!   - A `ruled` request is refused exactly when one of its parts breaks
//!     its rule; otherwise its body and `keep_alive` are the model's.
//!
//! Follows TigerBeetle's per-protocol fuzz pattern (see
//! `src/message_bus_fuzz.zig`): cluster sim covers behavior; per-
//! boundary fuzzers cover parser robustness. The two are
//! complementary, not redundant.

const std = @import("std");
const assert = std.debug.assert;
const http = @import("framework/http.zig");
const cross_site = @import("framework/cross_site.zig");
const app = @import("app.zig");
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;

const log = std.log.scoped(.fuzz);

const Mode = enum { random_bytes, mostly_valid, boundary, ruled, too_large };

/// The fixed shapes of `.boundary`; two generated ones follow them.
const fixtures_count = 14;

/// For its route matcher alone (`native_route`): no server is made.
const Server = @import("framework/server.zig").ServerType(
    app,
    @import("sim_io.zig").SimIO,
    app.Storage,
);

const methods = [_][]const u8{ "GET", "POST", "PUT", "DELETE" };
const paths = [_][]const u8{
    "/",
    "/products",
    "/products/01HQ7K8MZG3R9TYFA0XV5JN2P4",
    "/products/01HQ7K8MZG3R9TYFA0XV5JN2P4/inventory",
    "/orders",
    "/login/code",
    "/login/verify",
    "/logout",
};

/// The fields the shop's routes read from a JSON body.
const json_fields = [_][]const u8{
    "email", "code", "id", "name", "description", "price_cents", "product_id", "items",
};

/// A JSON object of the shop's fields, each a string of a length drawn
/// round the sizes its types hold (an email's 128, a length byte's 255)
/// and past them: what a route must refuse before it copies. Random
/// bytes of body never spell a field, so without this no route was
/// given a value at all.
fn json_body_write(prng: *PRNG, out: []u8) usize {
    var pos: usize = 0;
    pos += writeAll(out[pos..], "{");
    const count = prng.range_inclusive(usize, 1, 4);
    for (0..count) |index| {
        if (index > 0) pos += writeAll(out[pos..], ",");
        pos += writeAll(out[pos..], "\"");
        // The login routes' two fields first, often: a route that
        // reads both is reached only with both well formed.
        const field = if (index < 2 and prng.boolean())
            json_fields[index]
        else
            json_fields[prng.index(&json_fields)];
        const code = std.mem.eql(u8, field, "code") and prng.boolean();
        pos += writeAll(out[pos..], field);
        pos += writeAll(out[pos..], "\":\"");
        const len: usize = if (code) 6 else switch (prng.int_inclusive(u8, 7)) {
            0 => 0,
            1, 2 => prng.range_inclusive(usize, 1, 40),
            3 => prng.range_inclusive(usize, 126, 131),
            4 => prng.range_inclusive(usize, 254, 258),
            5 => prng.range_inclusive(usize, 1, 700),
            6 => 6,
            7 => 32,
            else => unreachable,
        };
        const digits = code or (!std.mem.eql(u8, field, "email") and prng.boolean());
        for (0..len) |at| {
            if (pos >= out.len) break;
            out[pos] = if (digits)
                prng.range_inclusive(u8, '0', '9')
            else if (at == len / 2) '@' else prng.range_inclusive(u8, 'a', 'f');
            pos += 1;
        }
        pos += writeAll(out[pos..], "\"");
    }
    pos += writeAll(out[pos..], "}");
    return pos;
}

/// Cookie headers, and the identity cookie each must be read as: the
/// name compared whole, our name twice none, the name before the rename
/// none.
const cookie_cases = [_]struct { header: []const u8, value: ?[]const u8 }{
    .{ .header = "", .value = null },
    .{ .header = "Cookie: __Host-tiger_id=abc\r\n", .value = "abc" },
    .{ .header = "Cookie: a=1; __Host-tiger_id = abc ;b=2\r\n", .value = "abc" },
    .{ .header = "Cookie: x__Host-tiger_id=evil\r\n", .value = null },
    .{ .header = "Cookie: x__Host-tiger_id=evil; __Host-tiger_id=ok\r\n", .value = "ok" },
    .{ .header = "Cookie: tiger_id=old\r\n", .value = null },
    .{ .header = "Cookie: __Host-tiger_id=a; __Host-tiger_id=a\r\n", .value = null },
    .{ .header = "Cookie: __Host-tiger_id=a\r\nCookie: __Host-tiger_id=b\r\n", .value = null },
    .{ .header = "Cookie: __Host-tiger_id=\r\n", .value = null },
};

/// Cross-site headers, and the decision for a request that is not a
/// GET. A GET passes but for a repeated `Sec-Fetch-Site` or `Origin`.
const cross_site_cases = [_]struct { headers: []const u8, decision: cross_site.Decision }{
    .{ .headers = "", .decision = .pass },
    .{ .headers = "Host: shop.example\r\n", .decision = .pass },
    .{ .headers = "Sec-Fetch-Site: same-origin\r\n", .decision = .pass },
    .{ .headers = "Sec-Fetch-Site: none\r\nOrigin: null\r\n", .decision = .pass },
    .{ .headers = "Sec-Fetch-Site: cross-site\r\n", .decision = .sec_fetch_site_cross },
    .{ .headers = "Sec-Fetch-Site: same-site\r\n", .decision = .sec_fetch_site_cross },
    .{ .headers = "Host: shop.example\r\nOrigin: https://shop.example\r\n", .decision = .pass },
    .{ .headers = "Host: SHOP.example:443\r\nOrigin: https://shop.example\r\n", .decision = .pass },
    .{ .headers = "Host: [::1]:3000\r\nOrigin: http://[::1]:3000\r\n", .decision = .pass },
    .{
        .headers = "X-Forwarded-Host: shop.example\r\nHost: evil.example\r\n" ++
            "Origin: https://shop.example\r\n",
        .decision = .origin_other_host,
    },
    .{
        .headers = "Host: shop.example\r\nOrigin: https://evil.example\r\n",
        .decision = .origin_other_host,
    },
    .{
        .headers = "Host: shop.example:80\r\nOrigin: https://shop.example\r\n",
        .decision = .origin_other_host,
    },
    .{ .headers = "Origin: https://shop.example\r\n", .decision = .host_missing },
    .{ .headers = "Host: shop.example\r\nOrigin: null\r\n", .decision = .origin_null },
    .{ .headers = "Origin: a\r\norigin: a\r\n", .decision = .origin_repeated },
    .{
        .headers = "Sec-Fetch-Site: none\r\nSEC-FETCH-SITE: none\r\n",
        .decision = .sec_fetch_site_repeated,
    },
    .{ .headers = "Host: a\r\nHost: a\r\nOrigin: http://a\r\n", .decision = .host_repeated },
};

/// What an unmutated `mostly_valid` request must be read as.
const Expected = struct {
    identity_cookie: ?[]const u8,
    decision_write: cross_site.Decision,
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    const seed = args.seed;
    const events_max = args.events_max orelse 50_000;
    var prng = PRNG.from_seed(seed);

    var buf: [http.recv_buf_size(app.request_body_max) + 64]u8 = undefined;
    var iterations: u64 = 0;
    var completes: u64 = 0;
    var invalids: u64 = 0;
    var incompletes: u64 = 0;
    var translates_ok: u64 = 0;
    var routes_matched: u64 = 0;
    var expectations_checked: u64 = 0;
    // None broken, then each rule but `connection_unbalanced`, which breaks none.
    var ruled_counts = [_]u64{0} ** @typeInfo(Rule).@"enum".fields.len;
    // Each limit, and last those malformed as well.
    var over_counts = [_]u64{0} ** (std.enums.values(http.TooLarge.Limit).len + 1);

    for (0..events_max) |_| {
        const mode_roll = prng.range_inclusive(u32, 0, 99);
        const mode: Mode = if (mode_roll < 20)
            .random_bytes
        else if (mode_roll < 65)
            .mostly_valid
        else if (mode_roll < 75)
            .boundary
        else if (mode_roll < 90)
            .ruled
        else
            .too_large;

        var expected: ?Expected = null;
        var ruled: Ruled = undefined;
        var over: ?http.TooLarge = null;
        const len = switch (mode) {
            .ruled => ruled_generate(&prng, &buf, &ruled),
            .too_large => over_generate(&prng, &buf, &over),
            else => generate(allocator, &prng, mode, &buf, &expected),
        };
        const input = buf[0..len];

        const result = http.parse_request(input, app.request_body_max);
        if (mode == .ruled) {
            ruled_check(input, &ruled, result);
            ruled_counts[if (ruled.broken) |rule| @intFromEnum(rule) + 1 else 0] += 1;
        }
        if (mode == .too_large) {
            if (over) |too_large| {
                assert(std.meta.eql(result.too_large, too_large));
                over_counts[@intFromEnum(too_large.limit)] += 1;
            } else {
                assert(result == .invalid);
                over_counts[over_counts.len - 1] += 1;
            }
        }
        switch (result) {
            .complete => |c| {
                // Bounds invariants — the parser must not lie about lengths
                // or hand us slices outside the input buffer.
                assert(c.total_len <= input.len);
                assert(c.path.len > 0);
                assert(c.path[0] == '/');
                // No control and no space: what the parser lets a
                // target hold.
                for (c.path) |byte| {
                    assert(byte > 0x20);
                    assert(byte != 0x7f);
                }
                assert(c.path.len <= input.len);
                assert(c.body.len <= app.request_body_max);
                assert(c.body.len <= input.len);
                // The headers, blank line included, are at most
                // `max_header_size` bytes however the bytes arrived.
                assert(c.total_len - c.body.len <= http.max_header_size);
                completes += 1;
                if (headers_check(input, &c, expected)) expectations_checked += 1;

                // Boundary check 2 — translate must not crash on whatever
                // the parser accepts. Null is a valid outcome (unmapped
                // route); a typed Message is fine; a panic would mean the
                // route table or domain types disagree with what the
                // parser admits.
                const msg = app.translate(c.method, c.path, c.body);
                if (msg != null) translates_ok += 1;
                // Boundary check 3 — the server's own route matcher, the
                // first code a server gives an accepted request's path
                // to, which `translate` is not: it asserts what the
                // parser must have established. Without this call a
                // target with no leading `/` (a flipped byte makes one)
                // was accepted here and found nothing, while it stopped
                // a server.
                if (Server.native_route(c.method, c.path) != null) routes_matched += 1;
            },
            .invalid => invalids += 1,
            .too_large => |too_large| over_check(input, too_large),
            .incomplete => incompletes += 1,
        }

        iterations += 1;
    }

    log.info(
        "Codec fuzz done: iters={d} complete={d} invalid={d} incomplete={d} translated={d} " ++
            "expected={d}",
        .{ iterations, completes, invalids, incompletes, translates_ok, expectations_checked },
    );
    assert(iterations == events_max);
    // Generator-coverage asserts — only meaningful at sample sizes
    // where the statistical properties are stable. At
    // `--events-max=1` with bad luck a legit run can produce zero
    // .complete or zero .invalid; gating prevents the fuzzer from
    // asserting on its own sampling rather than on the code under
    // test. Threshold matches `fuzz_tests.zig` smoke-mode floor.
    if (events_max >= 100) {
        assert(completes > 0);
        assert(invalids > 0);
        assert(translates_ok > 0);
        assert(routes_matched > 0);
        assert(expectations_checked > 0);
    }
    // Of 100 events 15 are ruled, each of seven outcomes about as likely
    // as another, and 10 too large, each of four about as likely: by
    // 2,000 events, each was seen about 40 times.
    if (events_max >= 2_000) {
        for (ruled_counts) |count| assert(count > 0);
        for (over_counts) |count| assert(count > 0);
    }
}

/// What holds of any request the parser says is over a limit.
fn over_check(input: []const u8, too_large: http.TooLarge) void {
    switch (too_large.limit) {
        .body => {
            assert(too_large.body_len > app.request_body_max);
            assert(!too_large.head);
            assert(too_large.engine != null);
        },
        .address, .headers => {
            assert(too_large.body_len == 0);
            assert(input.len >= http.max_header_size);
            const window = input[0..http.max_header_size];
            assert(std.mem.indexOf(u8, window, "\r\n\r\n") == null);
            assert(too_large.engine != false);
        },
    }
    // Never said of a request whose end two readers may see apart.
    const transfer = std.ascii.indexOfIgnoreCase(input, "\nTransfer-Encoding:");
    const line = transfer orelse return;
    const line_end = std.mem.indexOfPos(u8, input, line + 1, "\r\n") orelse return;
    assert(line_end + 2 > http.max_header_size);
}

/// A request over one limit. `over` is what the parser must say of it;
/// null when a rule of the parser's is broken too, which is `.invalid`.
fn over_generate(prng: *PRNG, out: []u8, over: *?http.TooLarge) usize {
    var stream = std.io.fixedBufferStream(out);
    const writer = stream.writer();
    const limit = prng.enum_uniform(http.TooLarge.Limit);
    const malformed = prng.chance(PRNG.ratio(1, 4));
    // Its place in the lines: before the long header, after it, nowhere.
    const engine: enum { none, before, after } = switch (prng.int_inclusive(u8, 2)) {
        0 => .none,
        1 => .before,
        2 => .after,
        else => unreachable,
    };
    const engine_line = "KISSLY-Request: 000000000000000000000000000000ff 7\r\n";
    const head = limit != .body and prng.chance(PRNG.ratio(1, 4));
    const broken_lines = [_][]const u8{
        "Transfer-Encoding: chunked\r\n", "No colon\r\n",          "Bad name: x\r\n",
        "X: a\x00b\r\n",                  "X-Folded: a\r\n b\r\n", ": x\r\n",
    };
    const broken_line = broken_lines[prng.index(&broken_lines)];

    if (limit == .body) {
        writer.writeAll(if (prng.boolean()) "POST" else "PUT") catch unreachable;
        writer.writeAll(" /products HTTP/1.1\r\n") catch unreachable;
        if (engine == .before) writer.writeAll(engine_line) catch unreachable;
        const body_len = over_content_length_write(prng, writer);
        if (engine == .after) writer.writeAll(engine_line) catch unreachable;
        if (malformed) writer.writeAll(broken_line) catch unreachable;
        writer.writeAll("\r\n") catch unreachable;
        for (0..prng.int_inclusive(u32, 64)) |_| writer.writeByte('b') catch unreachable;
        over.* = if (malformed) null else .{
            .limit = .body,
            .body_len = body_len,
            .head = false,
            .engine = engine != .none,
        };
        return stream.getWritten().len;
    }

    const method_names = methods ++ [_][]const u8{"HEAD"};
    writer.writeAll(if (head) "HEAD" else method_names[prng.index(&methods)]) catch unreachable;
    writer.writeAll(" /search?q=") catch unreachable;
    // Its line at most or over half the headers' limit, and the whole
    // past it. `line_rest`: what a line holds beside the address's tail.
    const half = http.max_header_size / 2;
    const line_rest = " HTTP/1.1".len;
    const used = stream.getWritten().len + line_rest;
    const line_len = switch (limit) {
        .address => prng.range_inclusive(usize, half + 1, http.max_header_size + 100),
        .headers => prng.range_inclusive(usize, used, half),
        .body => unreachable,
    };
    for (used..line_len) |_| writer.writeByte('q') catch unreachable;
    writer.writeAll(" HTTP/1.1\r\n") catch unreachable;
    if (engine == .before) writer.writeAll(engine_line) catch unreachable;
    const engine_seen = engine == .before and
        stream.getWritten().len <= http.max_header_size;
    if (malformed) writer.writeAll(broken_line) catch unreachable;
    // Past the window, a broken line is one nobody read.
    const malformed_seen = malformed and stream.getWritten().len <= http.max_header_size;
    writer.writeAll("Cookie: ") catch unreachable;
    while (stream.getWritten().len < http.max_header_size) writer.writeByte('c') catch unreachable;
    writer.writeAll("\r\n") catch unreachable;
    if (engine == .after) writer.writeAll(engine_line) catch unreachable;
    writer.writeAll("\r\n") catch unreachable;
    if (malformed_seen) {
        over.* = null;
    } else {
        over.* = .{
            .limit = limit,
            .body_len = 0,
            .head = head,
            .engine = if (engine_seen) true else null,
        };
    }
    // Cut anywhere past the window: the parser reads no further.
    return prng.range_inclusive(usize, http.max_header_size, stream.getWritten().len);
}

/// A `Content-Length` over the project's limit, sent once or twice the
/// same; the length the parser must read.
fn over_content_length_write(prng: *PRNG, writer: anytype) u32 {
    const u32_max: u64 = std.math.maxInt(u32);
    const length: u64 = switch (prng.int_inclusive(u8, 4)) {
        0 => app.request_body_max + 1,
        1 => prng.range_inclusive(u64, app.request_body_max + 1, u32_max),
        // Round the most a u32 holds.
        2 => prng.range_inclusive(u64, u32_max - 2, u32_max + 9),
        // Past ten digits; one past a u64, below.
        3, 4 => prng.range_inclusive(u64, 10_000_000_000, std.math.maxInt(u64)),
        else => unreachable,
    };
    const nines = if (length > u32_max) prng.int_inclusive(usize, 40) else 0;
    for (0..prng.range_inclusive(u8, 1, 2)) |_| {
        writer.print("Content-Length: {d}{s}\r\n", .{
            length,
            ("9" ** 40)[0..nines],
        }) catch unreachable;
    }
    return @intCast(@min(length, u32_max));
}

/// A rule of the parser a `ruled` request may break, one at a time.
/// `connection_unbalanced` breaks none: its `Connection` lines are drawn
/// as for any, and it weighs the draw toward the lists.
const Rule = enum {
    version,
    content_length,
    transfer_encoding,
    header_name,
    header_value,
    connection_unbalanced,
};

/// What a `ruled` request must be read as.
const Ruled = struct {
    /// The one rule broken, null for none: then the request is read.
    broken: ?Rule,
    body_len: u32,
    keep_alive: bool,
};

fn ruled_check(input: []const u8, ruled: *const Ruled, result: http.ParseResult) void {
    if (ruled.broken) |_| {
        assert(result == .invalid);
        return;
    }
    const parsed = result.complete;
    assert(parsed.total_len == input.len);
    assert(parsed.body.len == ruled.body_len);
    assert(parsed.keep_alive == ruled.keep_alive);
}

/// A POST of a body, its version, `Content-Length`, a header of a
/// random name and value, and `Connection` lines, each part as its rule
/// allows, but for the one `ruled.broken` names.
fn ruled_generate(prng: *PRNG, out: []u8, ruled: *Ruled) usize {
    var stream = std.io.fixedBufferStream(out);
    const writer = stream.writer();
    // One request in seven breaks no rule: about as often as each rule.
    const rule: ?Rule = if (prng.chance(PRNG.ratio(1, 7)))
        null
    else
        prng.enum_uniform(Rule);
    const broken: ?Rule = if (rule == .connection_unbalanced) null else rule;
    const http_1_0 = prng.boolean();
    const body_len = prng.range_inclusive(u32, 0, 64);

    writer.writeAll("POST /products ") catch unreachable;
    if (broken == .version) {
        const versions = [_][]const u8{
            "HTTP/1.2", "HTTP/2.0", "http/1.1", "HTTP/1.1 ", "HTTP/1", "HTTP/1.10", "HTTP/11",
        };
        writer.writeAll(versions[prng.index(&versions)]) catch unreachable;
    } else {
        writer.writeAll(if (http_1_0) "HTTP/1.0" else "HTTP/1.1") catch unreachable;
    }
    writer.writeAll("\r\n") catch unreachable;

    ruled_header_write(prng, writer, broken);
    const connection = ruled_connection_write(prng, writer);
    ruled_content_length_write(prng, writer, body_len, broken == .content_length);
    if (broken == .transfer_encoding) {
        const names = [_][]const u8{
            "Transfer-Encoding",
            "transfer-encoding",
            "TRANSFER-ENCODING",
        };
        const codings = [_][]const u8{ "chunked", "identity", "gzip, chunked", "" };
        writer.print("{s}: {s}\r\n", .{
            names[prng.index(&names)],
            codings[prng.index(&codings)],
        }) catch unreachable;
    }
    writer.writeAll("\r\n") catch unreachable;
    for (0..body_len) |_| writer.writeByte(prng.int(u8)) catch unreachable;

    ruled.* = .{
        .broken = broken,
        .body_len = body_len,
        .keep_alive = if (connection.close)
            false
        else if (connection.keep_alive) true else !http_1_0,
    };
    return stream.getWritten().len;
}

/// A header of a token name and a value of visible bytes, spaces, tabs
/// and bytes of 0x80 or over; or, when its rule is the one broken, one
/// byte of its name not a token's, or one byte of its value a control.
fn ruled_header_write(prng: *PRNG, writer: anytype, broken: ?Rule) void {
    const token_symbols = "!#$%&'*+-.^_`|~";
    var name: [8]u8 = undefined;
    for (&name) |*byte| {
        byte.* = switch (prng.int_inclusive(u8, 2)) {
            0 => prng.range_inclusive(u8, 'a', 'z'),
            1 => prng.range_inclusive(u8, '0', '9'),
            2 => token_symbols[prng.index(token_symbols)],
            else => unreachable,
        };
    }
    // `X-` first: never a name the parser reads for a decision.
    name[0] = 'X';
    name[1] = '-';
    if (broken == .header_name) {
        const separators = "\"(),/;<=>?@[\\]{} \t";
        name[prng.range_inclusive(usize, 2, name.len - 1)] = if (prng.boolean())
            separators[prng.index(separators)]
        else
            prng.range_inclusive(u8, 0x80, 0xff);
    }
    var value: [12]u8 = undefined;
    for (&value) |*byte| {
        byte.* = switch (prng.int_inclusive(u8, 3)) {
            0 => prng.range_inclusive(u8, 0x21, 0x7e),
            1 => ' ',
            2 => '\t',
            3 => prng.range_inclusive(u8, 0x80, 0xff),
            else => unreachable,
        };
    }
    if (broken == .header_value) {
        // Not CR or LF here: those end the line, and another rule
        // refuses what follows.
        const control: u8 = switch (prng.int_inclusive(u8, 3)) {
            0 => prng.range_inclusive(u8, 0x00, 0x08),
            1 => prng.range_inclusive(u8, 0x0e, 0x1f),
            2 => 0x7f,
            3 => 0x0b,
            else => unreachable,
        };
        value[prng.index(&value)] = control;
    }
    writer.print("{s}: {s}\r\n", .{ &name, &value }) catch unreachable;
}

/// Zero to three `Connection` lines, each tokens and empty elements with
/// whitespace and commas around them, in any case. What they say.
fn ruled_connection_write(prng: *PRNG, writer: anytype) struct { close: bool, keep_alive: bool } {
    const tokens = [_]struct { text: []const u8, close: bool, keep_alive: bool }{
        .{ .text = "close", .close = true, .keep_alive = false },
        .{ .text = "Close", .close = true, .keep_alive = false },
        .{ .text = "CLOSE", .close = true, .keep_alive = false },
        .{ .text = "keep-alive", .close = false, .keep_alive = true },
        .{ .text = "Keep-Alive", .close = false, .keep_alive = true },
        .{ .text = "te", .close = false, .keep_alive = false },
        .{ .text = "upgrade", .close = false, .keep_alive = false },
        .{ .text = "closed", .close = false, .keep_alive = false },
        .{ .text = "", .close = false, .keep_alive = false },
    };
    const spaces = [_][]const u8{ "", " ", "\t", "  " };
    var close = false;
    var keep_alive = false;
    for (0..prng.int_inclusive(u8, 3)) |_| {
        writer.writeAll(if (prng.boolean()) "Connection:" else "connection:") catch unreachable;
        for (0..prng.range_inclusive(u8, 1, 3)) |index| {
            if (index > 0) writer.writeByte(',') catch unreachable;
            const token = tokens[prng.index(&tokens)];
            writer.print("{s}{s}{s}", .{
                spaces[prng.index(&spaces)],
                token.text,
                spaces[prng.index(&spaces)],
            }) catch unreachable;
            close = close or token.close;
            keep_alive = keep_alive or token.keep_alive;
        }
        writer.writeAll("\r\n") catch unreachable;
    }
    return .{ .close = close, .keep_alive = keep_alive };
}

/// The body's `Content-Length`, absent when the body is empty and the
/// draw says so, maybe sent twice the same, with spaces round it; or,
/// when broken, a value that is not its digits.
fn ruled_content_length_write(prng: *PRNG, writer: anytype, body_len: u32, broken: bool) void {
    if (broken) {
        var length_text: [16]u8 = undefined;
        const length = std.fmt.bufPrint(&length_text, "{d}", .{body_len}) catch unreachable;
        switch (prng.int_inclusive(u8, 5)) {
            0 => writer.print("Content-Length: +{s}\r\n", .{length}) catch unreachable,
            1 => writer.print("Content-Length: -{s}\r\n", .{length}) catch unreachable,
            2 => writer.print("Content-Length: {s}x\r\n", .{length}) catch unreachable,
            // A small number written with more digits than one has.
            3 => writer.print("Content-Length: 0000000000{s}\r\n", .{length}) catch unreachable,
            4 => writer.writeAll("Content-Length:\r\n") catch unreachable,
            // Sent twice, differing.
            5 => writer.print("Content-Length: {s}\r\nContent-Length: {d}\r\n", .{
                length,
                body_len + 1,
            }) catch unreachable,
            else => unreachable,
        }
        return;
    }
    if (body_len == 0 and prng.boolean()) return;
    const twice = prng.chance(PRNG.ratio(1, 4));
    for (0..@as(u8, if (twice) 2 else 1)) |_| {
        writer.print("Content-Length:{s}{d}{s}\r\n", .{
            if (prng.boolean()) " " else "",
            body_len,
            if (prng.boolean()) " \t" else "",
        }) catch unreachable;
    }
}

/// The identity cookie and cross-site headers of a parsed request:
/// slices of the input, a decision for any of them, a GET refused only
/// for a repeat; and, for an unmutated request, exactly what its case
/// says. Returns whether there was an expectation to check.
fn headers_check(input: []const u8, parsed: anytype, expected: ?Expected) bool {
    if (parsed.identity_cookie) |value| assert(slice_within(input, value));
    const headers = &parsed.cross_site;
    inline for (.{ headers.sec_fetch_site, headers.origin, headers.host }) |header| {
        switch (header) {
            .one => |value| assert(slice_within(input, value)),
            .absent, .repeated => {},
        }
    }
    const decision = cross_site.decide(parsed.method, headers);
    if (parsed.method == .get) {
        assert(decision == .pass or decision == .sec_fetch_site_repeated or
            decision == .origin_repeated);
    }
    if (headers.sec_fetch_site == .repeated) assert(decision == .sec_fetch_site_repeated);
    const case = expected orelse return false;
    if (case.identity_cookie) |value| {
        assert(std.mem.eql(u8, parsed.identity_cookie.?, value));
    } else {
        assert(parsed.identity_cookie == null);
    }
    const decision_expected: cross_site.Decision = switch (parsed.method) {
        .get => switch (case.decision_write) {
            .sec_fetch_site_repeated, .origin_repeated => case.decision_write,
            else => .pass,
        },
        .put, .post, .delete => case.decision_write,
    };
    assert(decision == decision_expected);
    return true;
}

/// Whether `inner` lies inside `outer`'s bytes (or is empty).
fn slice_within(outer: []const u8, inner: []const u8) bool {
    if (inner.len == 0) return true;
    const outer_start = @intFromPtr(outer.ptr);
    const inner_start = @intFromPtr(inner.ptr);
    return inner_start >= outer_start and inner_start + inner.len <= outer_start + outer.len;
}

/// Build one fuzz input into `out`. Returns the number of bytes written.
/// Capped at the receive buffer's size (`http.recv_buf_size`) since
/// longer inputs can only test the "header too large → invalid" path,
/// which is already covered by shapes in the boundary mode.
fn generate(
    _: std.mem.Allocator,
    prng: *PRNG,
    mode: Mode,
    out: []u8,
    expected: *?Expected,
) usize {
    assert(expected.* == null);
    switch (mode) {
        // Their own generators, with their own expectations.
        .ruled, .too_large => unreachable,
        .random_bytes => {
            const len = prng.range_inclusive(usize, 0, @min(out.len, 1024));
            for (out[0..len]) |*b| b.* = prng.int(u8);
            return len;
        },
        .mostly_valid => {
            // Build a well-formed request, then flip a byte at random.
            const method = methods[prng.range_inclusive(usize, 0, methods.len - 1)];
            const path = paths[prng.range_inclusive(usize, 0, paths.len - 1)];
            var json_buf: [4096]u8 = undefined;
            const json_len = if (prng.boolean()) json_body_write(prng, &json_buf) else 0;
            const body_len = if (json_len > 0) json_len else prng.range_inclusive(usize, 0, 64);
            var pos: usize = 0;
            pos += writeAll(out[pos..], method);
            pos += writeAll(out[pos..], " ");
            pos += writeAll(out[pos..], path);
            pos += writeAll(out[pos..], " HTTP/1.1\r\n");
            const cookie_case = cookie_cases[prng.index(&cookie_cases)];
            const cross_site_case = cross_site_cases[prng.index(&cross_site_cases)];
            pos += writeAll(out[pos..], cookie_case.header);
            pos += writeAll(out[pos..], cross_site_case.headers);
            if (body_len > 0) {
                var lenbuf: [32]u8 = undefined;
                const lenstr = std.fmt.bufPrint(
                    &lenbuf,
                    "Content-Length: {d}\r\n",
                    .{body_len},
                ) catch unreachable;
                pos += writeAll(out[pos..], lenstr);
            }
            pos += writeAll(out[pos..], "\r\n");
            if (json_len > 0) {
                pos += writeAll(out[pos..], json_buf[0..json_len]);
            } else {
                for (0..body_len) |_| {
                    if (pos >= out.len) break;
                    out[pos] = prng.int(u8);
                    pos += 1;
                }
            }
            // Apply one mutation 70% of the time — pure-valid is also useful
            // (asserts the happy path doesn't somehow regress).
            if (prng.range_inclusive(u32, 0, 99) < 70 and pos > 0) {
                const idx = prng.range_inclusive(usize, 0, pos - 1);
                out[idx] = prng.int(u8);
            } else {
                expected.* = .{
                    .identity_cookie = cookie_case.value,
                    .decision_write = cross_site_case.decision,
                };
            }
            return pos;
        },
        .boundary => {
            // A small set of shapes that exercise specific edge paths,
            // and two around the limits: headers of about
            // `max_header_size` bytes that end in the same buffer, and a
            // body of about the project's request body limit.
            const shape = prng.range_inclusive(u32, 0, fixtures_count + 1);
            if (shape == fixtures_count) return generate_headers_near_limit(prng, out);
            if (shape == fixtures_count + 1) return generate_body_near_limit(prng, out);
            const fixtures = [fixtures_count][]const u8{
                // Empty.
                "",
                // Just a CR/LF salad.
                "\r\n\r\n\r\n",
                // Headers without a body when one is required.
                "PUT /x HTTP/1.1\r\n\r\n",
                // Conflicting Content-Length.
                "POST /x HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 9\r\n\r\nhello",
                // Header injection in path (smuggling marker).
                "GET /\r\nX-Smuggled: yes HTTP/1.1\r\n\r\n",
                // Missing HTTP version.
                "GET /\r\n\r\n",
                // Empty path.
                "GET  HTTP/1.1\r\n\r\n",
                // Targets that are not a path: no leading `/`, and the
                // asterisk, absolute and authority forms.
                "GET x HTTP/1.1\r\n\r\n",
                "GET * HTTP/1.1\r\n\r\n",
                "GET http://shop.example/products HTTP/1.1\r\n\r\n",
                "POST shop.example:443 HTTP/1.1\r\nContent-Length: 0\r\n\r\n",
                // Method with embedded space.
                "GE T / HTTP/1.1\r\n\r\n",
                // HTTP/1.0 (no keep-alive default).
                "GET / HTTP/1.0\r\n\r\n",
                // Massive Content-Length advertised, no body.
                "POST /x HTTP/1.1\r\nContent-Length: 999999\r\n\r\n",
            };
            const fixture = fixtures[shape];
            const n = @min(fixture.len, out.len);
            stdx.copy_disjoint(.exact, u8, out[0..n], fixture[0..n]);
            return n;
        },
    }
}

/// "GET /aaa...a HTTP/1.1\r\n\r\n" whose headers are a few bytes either
/// side of `max_header_size`, whole in the buffer.
fn generate_headers_near_limit(prng: *PRNG, out: []u8) usize {
    const prefix = "GET /";
    const suffix = " HTTP/1.1\r\n\r\n";
    const size = http.max_header_size - 2 + prng.range_inclusive(usize, 0, 4);
    assert(size <= out.len);
    const path_rest = size - prefix.len - suffix.len;
    stdx.copy_disjoint(.exact, u8, out[0..prefix.len], prefix);
    @memset(out[prefix.len..][0..path_rest], 'a');
    stdx.copy_disjoint(.exact, u8, out[prefix.len + path_rest ..][0..suffix.len], suffix);
    return size;
}

/// A POST whose body is a few bytes either side of the project's request
/// body limit, whole in the buffer (cut to the buffer when it is over).
fn generate_body_near_limit(prng: *PRNG, out: []u8) usize {
    const body_len = app.request_body_max - 2 + prng.range_inclusive(u32, 0, 4);
    const head = std.fmt.bufPrint(
        out,
        "POST /products HTTP/1.1\r\nContent-Length: {d}\r\n\r\n",
        .{body_len},
    ) catch unreachable;
    const n = @min(body_len, out.len - head.len);
    @memset(out[head.len..][0..n], '{');
    return head.len + n;
}

fn writeAll(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    stdx.copy_disjoint(.exact, u8, dst[0..n], src[0..n]);
    return n;
}
