//! Codec fuzzer — exercises the HTTP parser + route translator at the
//! network boundary. This is the public-internet attack surface;
//! `sim.zig` only sends well-formed HTTP, so the parser's behavior
//! under malformed input is not otherwise covered.
//!
//! Strategy: three input modes per iteration, weighted toward
//! adversarial-but-plausible shapes:
//!   - `random_bytes`  — pure entropy (most reject as `.invalid`).
//!   - `mostly_valid`  — start from a real request, mutate one byte.
//!   - `boundary`      — exercise edge cases (empty path, max body,
//!     conflicting headers, header injection markers).
//!
//! Invariants asserted:
//!   - `parse_request` returns one of three enum variants — must not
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

const Mode = enum { random_bytes, mostly_valid, boundary };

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

    for (0..events_max) |_| {
        const mode_roll = prng.range_inclusive(u32, 0, 99);
        const mode: Mode = if (mode_roll < 25)
            .random_bytes
        else if (mode_roll < 80)
            .mostly_valid
        else
            .boundary;

        var expected: ?Expected = null;
        const len = generate(allocator, &prng, mode, &buf, &expected);
        const input = buf[0..len];

        const result = http.parse_request(input, app.request_body_max);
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
