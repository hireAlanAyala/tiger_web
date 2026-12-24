const std = @import("std");
const stdx = @import("stdx");
const t = @import("../prelude.zig");
const PRNG = @import("stdx").PRNG;

pub const Status = enum { ok };

pub const Prefetch = struct {};

pub const Context = t.HandlerContextType(
    Prefetch,
    t.LoginCodeRequest,
    t.Identity,
    Status,
);

pub fn gen_fuzz_message(prng: *PRNG, _: t.fuzz.IdPools) ?t.Message {
    const fuzz = t.fuzz;
    return t.Message.init(
        .request_login_code,
        0,
        fuzz.gen_login_code_request(prng),
    );
}

pub fn input_valid(msg: t.Message) bool {
    const msg_mod = t.message;
    const ev = msg.body_as(msg_mod.LoginCodeRequest);
    if (ev.email_len == 0 or ev.email_len > msg_mod.email_max) return false;
    if (!@import("std").unicode.utf8ValidateSlice(ev.email[0..ev.email_len])) return false;
    return true;
}

// [route] .request_login_code
// match POST /login/code
pub fn route(params: t.RouteParams, body: []const u8) ?t.Message {
    _ = params;
    if (body.len == 0) return null;
    const email = t.parse.json_string_field(body, "email") orelse return null;
    if (email.len == 0 or std.mem.indexOf(u8, email, "@") == null) return null;
    // The message holds `email_max` bytes: a longer one is no request.
    if (email.len > t.message.email_max) return null;

    var req = std.mem.zeroes(t.LoginCodeRequest);
    stdx.copy_disjoint(.exact, u8, req.email[0..email.len], email);
    req.email_len = @intCast(email.len);
    return t.Message.init(.request_login_code, 0, req);
}

// [prefetch] .request_login_code
pub fn prefetch(storage: anytype, msg: *const t.Message) ?Prefetch {
    _ = storage;
    _ = msg;
    return .{};
}

// [handle] .request_login_code
pub fn handle(ctx: Context, db: anytype) t.HandleResult {
    // TODO: generate login code, write to storage
    _ = ctx;
    _ = db;
    return .{};
}

// [render] .request_login_code
pub fn render(ctx: Context) []const u8 {
    _ = ctx;
    return "<form id=\"login-box\">" ++
        "<input name=\"code\" placeholder=\"Enter code\"/>" ++
        "<button>Verify</button></form>";
}

test "request_login_code route: an email over email_max is no request" {
    // 129 bytes and an `@`: once copied into the message's 128, which
    // stopped the server.
    const long = "{\"email\":\"" ++ "a" ** (t.message.email_max - 1) ++ "@x\"}";
    try std.testing.expect(route(.{}, long) == null);
    const longest = "{\"email\":\"" ++ "a" ** (t.message.email_max - 2) ++ "@x\"}";
    const msg = route(.{}, longest).?;
    try std.testing.expectEqual(
        @as(usize, t.message.email_max),
        msg.body_as(t.message.LoginCodeRequest).email_len,
    );
    try std.testing.expect(route(.{}, "{\"email\":\"" ++ "a" ** 300 ++ "@x\"}") == null);
}
