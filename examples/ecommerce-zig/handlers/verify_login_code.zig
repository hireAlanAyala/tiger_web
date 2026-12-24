const std = @import("std");
const stdx = @import("stdx");
const t = @import("../prelude.zig");
const message = t.message;
const PRNG = @import("stdx").PRNG;

pub const Status = enum { ok };

pub const Prefetch = struct {};

pub const Context = t.HandlerContextType(
    Prefetch,
    t.LoginVerification,
    t.Identity,
    Status,
);

pub fn gen_fuzz_message(prng: *PRNG, _: t.fuzz.IdPools) ?t.Message {
    const fuzz = t.fuzz;
    return t.Message.init(
        .verify_login_code,
        0,
        fuzz.gen_login_verification(prng),
    );
}

pub fn input_valid(msg: t.Message) bool {
    const ev = msg.body_as(message.LoginVerification);
    if (ev.email_len == 0 or ev.email_len > message.email_max) return false;
    if (!@import("std").unicode.utf8ValidateSlice(ev.email[0..ev.email_len])) return false;
    for (ev.code[0..message.code_length]) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

// [route] .verify_login_code
// match POST /login/verify
pub fn route(params: t.RouteParams, body: []const u8) ?t.Message {
    _ = params;
    if (body.len == 0) return null;

    const email = t.parse.json_string_field(body, "email") orelse return null;
    const code = t.parse.json_string_field(body, "code") orelse return null;
    if (email.len == 0 or std.mem.indexOf(u8, email, "@") == null) return null;
    // The message holds `email_max` bytes: a longer one is no request.
    if (email.len > message.email_max) return null;
    if (code.len != message.code_length) return null;
    for (code) |c| {
        if (c < '0' or c > '9') return null;
    }

    var req = std.mem.zeroes(t.LoginVerification);
    stdx.copy_disjoint(.exact, u8, req.email[0..email.len], email);
    req.email_len = @intCast(email.len);
    stdx.copy_disjoint(.exact, u8, req.code[0..code.len], code);
    return t.Message.init(.verify_login_code, 0, req);
}

// [prefetch] .verify_login_code
pub fn prefetch(storage: anytype, msg: *const t.Message) ?Prefetch {
    _ = storage;
    _ = msg;
    return .{};
}

// [handle] .verify_login_code
pub fn handle(ctx: Context, db: anytype) t.HandleResult {
    // TODO: validate code, create session
    _ = ctx;
    _ = db;
    return .{};
}

// [render] .verify_login_code
pub fn render(ctx: Context) []const u8 {
    _ = ctx;
    return "<script>window.location.href='/'</script>";
}

test "verify_login_code route: an email over email_max is no request" {
    // As `request_login_code`: 129 bytes were copied into 128.
    const code = "\",\"code\":\"" ++ "1" ** message.code_length ++ "\"}";
    const long = "{\"email\":\"" ++ "a" ** (message.email_max - 1) ++ "@x" ++ code;
    try std.testing.expect(route(.{}, long) == null);
    const longest = "{\"email\":\"" ++ "a" ** (message.email_max - 2) ++ "@x" ++ code;
    const msg = route(.{}, longest).?;
    try std.testing.expectEqual(
        @as(usize, message.email_max),
        msg.body_as(message.LoginVerification).email_len,
    );
    try std.testing.expect(route(.{}, "{\"email\":\"" ++ "a" ** 300 ++ "@x" ++ code) == null);
}
