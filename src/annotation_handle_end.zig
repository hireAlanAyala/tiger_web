//! Whether a sidecar's `[handle]` ends by returning, on every path: the
//! rule `handle_return_missing` (`docs/plans/audit-build-1.md`,
//! section 2). A handle's status is its answer, and one that runs off
//! its end gives none.
//!
//! Read from the handle's own words (`Token`), which the walk of
//! `annotation_handle_checks.zig` lists: a function written inside the
//! handle is one `group`, and nothing in it is the handle's. Stricter
//! than the language on purpose, so that the rule can be said in a line:
//! a list of statements ends when one of its statements does; a `return`
//! and a `throw` end; an `if` needs its `else`, a `switch` its
//! `default`, a `try` its `catch`, and each branch to end; a loop never
//! counts, whatever is in it, as it may not run.
//!
//! No recursion: the statements that are open are a stack (`Frame`), of
//! at most one frame per token.

const std = @import("std");
const assert = std.debug.assert;

/// One word or mark of the handle's own code, in order.
pub const Token = struct {
    kind: Kind,
    /// Where it begins in the file's content.
    start: usize,

    pub const Kind = enum {
        word_return,
        word_throw,
        word_if,
        word_else,
        word_for,
        word_while,
        word_do,
        word_switch,
        word_case,
        word_default,
        word_try,
        word_catch,
        word_finally,
        word_break,
        /// A pair of brackets and what is in them: `(...)`, `[...]`, an
        /// object literal, the body of a function written inside.
        group,
        block_open,
        block_close,
        semicolon,
        colon,
        /// Anything else. Several in a row are one token.
        other,

        /// The kind of a word that is no property's name. These are the
        /// language's reserved words, so none is in an expression.
        pub fn of_word(text: []const u8) Kind {
            inline for (@typeInfo(Kind).@"enum".fields) |field| {
                const prefix = "word_";
                if (comptime std.mem.startsWith(u8, field.name, prefix)) {
                    if (std.mem.eql(u8, text, field.name[prefix.len..])) {
                        return @field(Kind, field.name);
                    }
                }
            }
            return .other;
        }
    };
};

/// How a statement, or a list of them, is left.
const Flow = struct {
    /// Every path through it returns or throws.
    ends: bool = false,
    /// A path leaves by a `break` of the `switch` it is in.
    breaks: bool = false,
    /// A path leaves by a `break` that names a label: where to is not
    /// followed, and nothing around it is taken to end.
    breaks_label: bool = false,

    /// Either of two branches ran.
    fn either(a: Flow, b: Flow) Flow {
        return .{
            .ends = a.ends and b.ends,
            .breaks = a.breaks or b.breaks,
            .breaks_label = a.breaks_label or b.breaks_label,
        };
    }

    /// `next` follows. What follows a statement that ends is never run.
    fn then(flow: *Flow, next: Flow) void {
        if (flow.ends) return;
        flow.breaks = flow.breaks or next.breaks;
        flow.breaks_label = flow.breaks_label or next.breaks_label;
        flow.ends = next.ends and !flow.breaks_label;
    }
};

/// A statement whose end the reader is not at yet, and what is known of
/// it.
const Frame = union(enum) {
    /// The statements of a block, or of the handle's body.
    list: Flow,
    /// The clauses of a `switch`.
    clauses: struct {
        default: bool = false,
        /// A path leaves the `switch` before its last clause's end.
        left: Flow = .{},
        /// The clause being read. One that does not end goes on in the
        /// next.
        clause: Flow = .{},
    },
    /// An `if`'s first branch, and its `else`, with how the first left.
    if_then,
    if_else: Flow,
    loop,
    /// A `do`, whose `while (...)` comes after it.
    do_loop,
    /// The blocks of a `try`, with how those before each left.
    try_body,
    try_catch: Flow,
    try_finally: Flow,
};

const Reader = struct {
    content: []const u8,
    tokens: []const Token,
    at: usize = 0,
    frames: std.ArrayList(Frame),

    fn kind(reader: *const Reader) ?Token.Kind {
        if (reader.at == reader.tokens.len) return null;
        return reader.tokens[reader.at].kind;
    }

    /// Past the next token when it is `wanted`.
    fn take(reader: *Reader, wanted: Token.Kind) bool {
        if (reader.kind() != wanted) return false;
        reader.at += 1;
        return true;
    }

    /// Past the rest of an expression: to past its `;`, or to a word
    /// that begins or continues a statement, or the block's end.
    fn expression_skip(reader: *Reader) void {
        var depth: u32 = 0;
        while (reader.kind()) |next| {
            switch (next) {
                .block_open => depth += 1,
                .block_close => {
                    if (depth == 0) return;
                    depth -= 1;
                },
                .semicolon => if (depth == 0) {
                    reader.at += 1;
                    return;
                },
                .colon, .group, .other => {},
                else => if (depth == 0) return,
            }
            reader.at += 1;
        }
    }

    /// One statement's beginning: a simple one is read whole and
    /// completed, one that holds others is opened.
    fn statement(reader: *Reader, next: Token.Kind) !void {
        assert(reader.frames.items.len > 0);
        const start = reader.at;
        reader.at += 1;
        switch (next) {
            .word_return, .word_throw => {
                reader.expression_skip();
                reader.complete(.{ .ends = true });
            },
            .word_break => {
                const labelled = reader.kind() == .other and !std.mem.containsAtLeast(
                    u8,
                    reader.content[reader.tokens[start].start..reader.tokens[reader.at].start],
                    1,
                    "\n",
                );
                reader.expression_skip();
                reader.complete(.{ .breaks = !labelled, .breaks_label = labelled });
            },
            .word_if => {
                _ = reader.take(.group);
                try reader.frames.append(.if_then);
            },
            .word_for, .word_while => {
                _ = reader.take(.other); // `for await (`
                _ = reader.take(.group);
                try reader.frames.append(.loop);
            },
            .word_do => try reader.frames.append(.do_loop),
            .word_try => try reader.frames.append(.try_body),
            .word_switch => {
                _ = reader.take(.group);
                if (reader.take(.block_open)) try reader.frames.append(.{ .clauses = .{} });
            },
            .word_case, .word_default => reader.clause(next),
            .block_open => try reader.frames.append(.{ .list = .{} }),
            .block_close => reader.close(),
            .semicolon => reader.complete(.{}),
            // The last three begin no statement in code that compiles.
            .group, .colon, .other, .word_else, .word_catch, .word_finally => {
                reader.expression_skip();
                reader.complete(.{});
            },
        }
        assert(reader.at > start);
    }

    /// Past `case <value>:` or `default:`: the next clause.
    fn clause(reader: *Reader, next: Token.Kind) void {
        while (reader.kind()) |label| {
            if (label != .group and label != .other) break;
            reader.at += 1;
        }
        _ = reader.take(.colon);
        switch (reader.frames.items[reader.frames.items.len - 1]) {
            .clauses => |*clauses| {
                if (next == .word_default) clauses.default = true;
                clauses.left = Flow.either(clauses.left, clauses.clause);
                clauses.clause = .{};
            },
            else => {},
        }
    }

    /// A block's `}`: its statements, or its `switch`, are complete.
    fn close(reader: *Reader) void {
        // A statement still open is one with nothing after it (`if (a) }`),
        // which does not compile.
        for (0..reader.frames.items.len) |_| {
            switch (reader.frames.items[reader.frames.items.len - 1]) {
                .list, .clauses => break,
                else => reader.complete(.{}),
            }
        }
        if (reader.frames.items.len == 1) return;
        const flow: Flow = switch (reader.frames.pop().?) {
            .list => |flow| flow,
            .clauses => |clauses| flow: {
                const left = Flow.either(clauses.left, clauses.clause);
                break :flow .{
                    .ends = clauses.default and clauses.clause.ends and !left.breaks and
                        !left.breaks_label,
                    .breaks_label = left.breaks_label,
                };
            },
            else => unreachable,
        };
        reader.complete(flow);
    }

    /// A statement that left as `done` is read whole: so is what it is
    /// the last part of.
    fn complete(reader: *Reader, done: Flow) void {
        var flow = done;
        for (0..reader.frames.items.len) |_| {
            const frame = &reader.frames.items[reader.frames.items.len - 1];
            switch (frame.*) {
                .list => |*list| return list.then(flow),
                .clauses => |*clauses| return clauses.clause.then(flow),
                .if_then => {
                    if (reader.take(.word_else)) {
                        frame.* = .{ .if_else = flow };
                        return;
                    }
                    flow.ends = false;
                },
                .if_else => |first| flow = first.either(flow),
                // It may not run. A `break` in it is its own.
                .loop, .do_loop => {
                    flow = .{ .breaks_label = flow.breaks_label };
                    if (frame.* == .do_loop and reader.take(.word_while)) {
                        _ = reader.take(.group);
                        _ = reader.take(.semicolon);
                    }
                },
                .try_body, .try_catch => {
                    if (frame.* == .try_catch) flow = frame.try_catch.either(flow);
                    if (frame.* == .try_body and reader.take(.word_catch)) {
                        _ = reader.take(.group);
                        frame.* = .{ .try_catch = flow };
                        return;
                    }
                    if (reader.take(.word_finally)) {
                        frame.* = .{ .try_finally = flow };
                        return;
                    }
                },
                .try_finally => |before| {
                    const ends = before.ends or flow.ends;
                    flow = before.either(flow);
                    flow.ends = ends;
                },
            }
            _ = reader.frames.pop();
        } else unreachable; // The body's list is the first frame, never popped.
    }
};

/// Whether the body whose own words are `tokens` ends by returning, on
/// every path (the file's head).
pub fn body_ends(
    allocator: std.mem.Allocator,
    content: []const u8,
    tokens: []const Token,
) !bool {
    var reader: Reader = .{
        .content = content,
        .tokens = tokens,
        .frames = std.ArrayList(Frame).init(allocator),
    };
    defer reader.frames.deinit();

    try reader.frames.append(.{ .list = .{} });
    while (reader.kind()) |next| {
        const before = reader.at;
        try reader.statement(next);
        assert(reader.at > before);
        assert(reader.frames.items.len <= tokens.len + 1);
    }
    for (0..reader.frames.items.len) |_| {
        switch (reader.frames.items[reader.frames.items.len - 1]) {
            .list, .clauses => break,
            else => reader.complete(.{}),
        }
    }
    // A block still open does not compile: nothing is said of it here.
    return switch (reader.frames.items[reader.frames.items.len - 1]) {
        .list => |list| list.ends,
        else => false,
    };
}
