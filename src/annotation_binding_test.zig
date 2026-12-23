//! The binding's tests (`annotation_binding.zig`): what a declaration
//! under an annotation is bound as, or why it is refused; what the walk
//! (`annotation_scanner.zig`, `file_scan`) refuses between an annotation
//! and its function; and the phases each kind of operation must have
//! (`phase_need`, `phases_check`). In a file of their own because the
//! scanner's tests are near the 256 KiB a file may have.

const std = @import("std");
const assert = std.debug.assert;
const scanner = @import("annotation_scanner.zig");
const annotation_binding = @import("annotation_binding.zig");
const build_diagnostic = @import("build_diagnostic.zig");

const Diagnostics = build_diagnostic.List;
const Expected = build_diagnostic.Expected;
const File = build_diagnostic.File;
const Span = build_diagnostic.Span;
const Phase = scanner.Phase;
const Annotation = scanner.Annotation;
const LanguageAdapter = scanner.LanguageAdapter;
const zig_adapter = scanner.zig_adapter;
const ts_adapter = scanner.ts_adapter;
const Binding = annotation_binding.Binding;
const Function = annotation_binding.Function;
const Refusal = annotation_binding.Refusal;
const OperationKind = annotation_binding.OperationKind;
const PhaseNeed = annotation_binding.PhaseNeed;
const declaration_parse = annotation_binding.declaration_parse;
const prefetch_reading = annotation_binding.prefetch_reading;
const phase_need = annotation_binding.phase_need;
const phases_check = annotation_binding.phases_check;
const operation_kind = annotation_binding.operation_kind;
const WorkerTarget = scanner.WorkerTarget;

// --- declaration_parse ---

/// The declaration at the start of `content`, which is the first line
/// of code under an annotation.
fn test_parse(content: []const u8, adapter: LanguageAdapter) annotation_binding.Parsed {
    return declaration_parse(content, 0, 1, adapter);
}

const TestParsed = struct {
    content: []const u8,
    name: []const u8,
    header: []const u8,
    body: []const u8,
    /// The whole declaration, when it is not the content without its
    /// last line break.
    declaration: ?[]const u8 = null,
};

fn test_parsed_expect(adapter: LanguageAdapter, cases: []const TestParsed) !void {
    for (cases) |case| {
        const function = switch (test_parse(case.content, adapter)) {
            .function => |function| function,
            .refused => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqualStrings(case.name, function.name);
        try std.testing.expectEqual(@as(u32, 1), function.line);
        try std.testing.expectEqualStrings(case.header, function.header.text(case.content));
        try std.testing.expectEqualStrings(case.body, function.body.text(case.content));
        const declaration = case.declaration orelse
            std.mem.trimRight(u8, case.content, "\n");
        try std.testing.expectEqualStrings(
            declaration,
            function.declaration.text(case.content),
        );
    }
}

test "declaration_parse: a TypeScript function, its header and its body" {
    try test_parsed_expect(ts_adapter, &.{
        .{
            .content = "export function save(ctx: HandleContext): string {\n" ++
                "  return \"ok\";\n}\n",
            .name = "save",
            .header = "export function save(ctx: HandleContext): string ",
            .body = "\n  return \"ok\";\n}",
        },
        .{
            .content = "export async function deliver(input: unknown) {\n" ++
                "  return input;\n}\n",
            .name = "deliver",
            .header = "export async function deliver(input: unknown) ",
            .body = "\n  return input;\n}",
        },
        .{
            .content = "export const accept = (req) => {\n  return null;\n};\n",
            .name = "accept",
            .header = "export const accept = (req) => ",
            .body = "\n  return null;\n}",
        },
        .{
            .content = "export const deliver = async (input): Promise<string> => {\n" ++
                "  return \"\";\n};\n",
            .name = "deliver",
            .header = "export const deliver = async (input): Promise<string> => ",
            .body = "\n  return \"\";\n}",
        },
        .{
            .content = "export const page = ctx => render(ctx);\n",
            .name = "page",
            .header = "export const page = ctx => ",
            .body = "render(ctx)",
        },
        .{
            .content = "export const save = function (ctx) {\n  return \"ok\";\n};\n",
            .name = "save",
            .header = "export const save = function (ctx) ",
            .body = "\n  return \"ok\";\n}",
        },
        // An object type among the parameters, and as the return type.
        .{
            .content = "export function handle(ctx: Ctx<{ id: string }>, db: WriteDb): " ++
                "{ status: string } {\n  return { status: \"ok\" };\n}\n",
            .name = "handle",
            .header = "export function handle(ctx: Ctx<{ id: string }>, db: WriteDb): " ++
                "{ status: string } ",
            .body = "\n  return { status: \"ok\" };\n}",
        },
        // Braces in a comment, a string, a template and a block comment
        // are text.
        .{
            .content = "export function render(ctx) {\n  // a } in a comment\n" ++
                "  const a = \"}\";\n  const b = `{${ctx.x}`;\n  /* } */\n" ++
                "  return a + b;\n}\n",
            .name = "render",
            .header = "export function render(ctx) ",
            .body = "\n  // a } in a comment\n  const a = \"}\";\n  const b = `{${ctx.x}`;\n" ++
                "  /* } */\n  return a + b;\n}",
        },
    });
}

test "declaration_parse: an arrow that is the object it returns, as the guide writes it" {
    // docs/guide/prefetch.md: the body is the parenthesised literal.
    const content =
        \\export const prefetch = (msg: PrefetchMessage, db: PrefetchDb) => ({
        \\  order: db.query("SELECT 1", msg.id),
        \\});
        \\
    ;
    try test_parsed_expect(ts_adapter, &.{.{
        .content = content,
        .name = "prefetch",
        .header = "export const prefetch = (msg: PrefetchMessage, db: PrefetchDb) => ",
        .body = "({\n  order: db.query(\"SELECT 1\", msg.id),\n})",
    }});

    // Its checks read the literal's inside, after a header that ends
    // `=> (`.
    const function = test_parse(content, ts_adapter).function;
    try std.testing.expectEqual(annotation_binding.BodyKind.expression, function.body_kind);
    const reading = prefetch_reading(function, content);
    try std.testing.expect(reading.literal);
    try std.testing.expect(std.mem.endsWith(u8, reading.header, "=> ("));
    try std.testing.expectEqualStrings(
        "\n  order: db.query(\"SELECT 1\", msg.id),\n}",
        reading.body,
    );
}

test "declaration_parse: a Zig function" {
    try test_parsed_expect(zig_adapter, &.{
        .{
            .content = "pub fn route(ctx: t.Context) ?t.Message {\n    return null;\n}\n",
            .name = "route",
            .header = "pub fn route(ctx: t.Context) ?t.Message ",
            .body = "\n    return null;\n}",
        },
        .{
            .content = "pub fn handle(ctx: Context, db: anytype) t.HandleResult {\n" ++
                "    return .{ .status = .ok };\n}\n",
            .name = "handle",
            .header = "pub fn handle(ctx: Context, db: anytype) t.HandleResult ",
            .body = "\n    return .{ .status = .ok };\n}",
        },
    });
}

test "declaration_parse: an expression body ends at its `;`, not at the function after it" {
    try test_parsed_expect(ts_adapter, &.{
        .{
            .content = "export const page = (ctx) => render(ctx, { a: 1 });\n" ++
                "export function decoy() {\n  return 1;\n}\n",
            .name = "page",
            .header = "export const page = (ctx) => ",
            .body = "render(ctx, { a: 1 })",
            .declaration = "export const page = (ctx) => render(ctx, { a: 1 });",
        },
        .{
            .content = "export const page = (ctx) => {\n  return \"\";\n};\n" ++
                "export function decoy() {\n  return 1;\n}\n",
            .name = "page",
            .header = "export const page = (ctx) => ",
            .body = "\n  return \"\";\n}",
            .declaration = "export const page = (ctx) => {\n  return \"\";\n};",
        },
    });
}

test "declaration_parse: a constant's type, braces and arguments and all, is skipped" {
    // A brace in the type before the `(` was read as the body, before
    // there was one binding.
    try test_parsed_expect(ts_adapter, &.{
        .{
            .content = "export const h: Handler<{a: 1}> = (ctx) => {\n  return ctx;\n};\n",
            .name = "h",
            .header = "export const h: Handler<{a: 1}> = (ctx) => ",
            .body = "\n  return ctx;\n}",
        },
        .{
            .content = "export const h: Handler<{ a: 1 }>= async (ctx) => ctx.a;\n",
            .name = "h",
            .header = "export const h: Handler<{ a: 1 }>= async (ctx) => ",
            .body = "ctx.a",
        },
        .{
            .content = "export const h = (ctx): Promise<(x: X) => void> => {\n  return go;\n};\n",
            .name = "h",
            .header = "export const h = (ctx): Promise<(x: X) => void> => ",
            .body = "\n  return go;\n}",
        },
    });
}

const TestRefused = struct { content: []const u8, refusal: Refusal };

test "declaration_parse: what it refuses, one case at least for each refusal" {
    const ts_cases = [_]TestRefused{
        // An overload signature, ended by `;` or by the next declaration.
        .{
            .content = "export function handle(a: string): string;\n" ++
                "export function handle(a) {\n  return a;\n}\n",
            .refusal = .body_absent,
        },
        .{
            .content = "export function handle(a: string): string\n" ++
                "export function handle(a) {\n  return a;\n}\n",
            .refusal = .body_absent,
        },
        .{ .content = "export function handle(a: string): string", .refusal = .body_absent },
        .{ .content = "export const handle = other;\n", .refusal = .value_not_function },
        .{ .content = "export const handle = wrap(() => {});\n", .refusal = .value_not_function },
        .{ .content = "export const handle = 5;\n", .refusal = .value_not_function },
        .{
            .content = "export const render = (ctx) => page(ctx)\n\n" ++
                "export function other() {}\n",
            .refusal = .arrow_unterminated,
        },
        .{ .content = "export const render = (ctx) =>\n", .refusal = .arrow_unterminated },
        .{
            .content = "export const handle = (a) => (b) => {\n  return a + b;\n};\n",
            .refusal = .arrow_nested,
        },
        .{ .content = "export function handle<T>(ctx: T) {\n}\n", .refusal = .type_parameters },
        .{ .content = "export const handle = <T>(ctx: T) => {\n};\n", .refusal = .type_parameters },
        .{ .content = "export default function (ctx) {\n}\n", .refusal = .not_function },
        .{ .content = "export let handle = () => {\n};\n", .refusal = .not_function },
        .{ .content = "/* Saves it. */\n", .refusal = .not_function },
        .{ .content = "function handle() {\n}\n", .refusal = .not_exported },
    };
    const zig_cases = [_]TestRefused{
        .{ .content = "pub const handle = other.handle;\n", .refusal = .value_not_function },
        .{
            .content = "pub fn handle(ctx: Context) error{Bad}!void {\n}\n",
            .refusal = .return_type_braces,
        },
        .{
            .content = "pub fn handle(ctx: Context) struct { a: u8 } {\n}\n",
            .refusal = .return_type_braces,
        },
        .{ .content = "fn handle(ctx: Context) void {}\n", .refusal = .not_exported },
    };
    for (ts_cases) |case| {
        const parsed = test_parse(case.content, ts_adapter);
        try std.testing.expect(parsed == .refused);
        try std.testing.expectEqual(case.refusal, parsed.refused);
    }
    for (zig_cases) |case| {
        const parsed = test_parse(case.content, zig_adapter);
        try std.testing.expect(parsed == .refused);
        try std.testing.expectEqual(case.refusal, parsed.refused);
    }
}

// --- The walk: an annotation, its directives, and its function ---

const TestWalk = struct {
    annotations: std.ArrayList(Annotation),
    errors: u32,
    diagnostics: Diagnostics,
    files: [1]File,

    fn deinit(walk: *TestWalk) void {
        for (walk.annotations.items) |ann| {
            std.testing.allocator.free(ann.operation);
            std.testing.allocator.free(ann.file);
            if (ann.failed) |failed| std.testing.allocator.free(failed);
            if (ann.route_match) |route_match| route_match.deinit(std.testing.allocator);
        }
        walk.annotations.deinit();
    }

    /// The walk said nothing: no error, no warning.
    fn expect_none(walk: *const TestWalk) !void {
        try std.testing.expectEqual(@as(u32, 0), walk.errors);
        try build_diagnostic.expect_errors(&walk.files, &walk.diagnostics, &.{});
        try build_diagnostic.expect_warnings(&walk.files, &walk.diagnostics, &.{});
    }
};

/// One file through the walk, as `scan` reads it, as the scan's file 0:
/// what it refuses goes to the result's `diagnostics`.
fn test_walk(content: []const u8, path: []const u8) !TestWalk {
    var result: TestWalk = .{
        .annotations = std.ArrayList(Annotation).init(std.testing.allocator),
        .errors = 0,
        .diagnostics = .{},
        .files = .{.{ .path = path, .content = content }},
    };
    errdefer result.deinit();
    result.errors = try scanner.file_scan(
        std.testing.allocator,
        &result.diagnostics,
        0,
        content,
        path,
        &result.annotations,
    );
    return result;
}

/// What the walk says of one file, which it refuses once (`expected`,
/// with the name it gives, "" for none), and how many annotations it
/// registered all the same.
fn test_walk_refused(
    content: []const u8,
    path: []const u8,
    expected: build_diagnostic.Expected,
    name: []const u8,
    registered: usize,
) !void {
    var result = try test_walk(content, path);
    defer result.deinit();

    try build_diagnostic.expect_errors(&result.files, &result.diagnostics, &.{expected});
    try build_diagnostic.expect_warnings(&result.files, &result.diagnostics, &.{});
    try std.testing.expectEqual(@as(u32, 1), result.errors);
    try std.testing.expectEqualStrings(name, result.diagnostics.errors_slice()[0].name.slice());
    // A refused annotation is registered all the same, so that its
    // operation is not also said to lack the phase.
    try std.testing.expectEqual(registered, result.annotations.items.len);
    const refused_declaration = switch (expected.kind) {
        .annotation_without_function,
        .declaration_not_a_function,
        .function_not_exported,
        .function_type_parameters,
        .function_without_body,
        .constant_not_a_function,
        .arrow_without_semicolon,
        .arrow_returns_function,
        .return_type_in_braces,
        => true,
        else => false,
    };
    // A comment refused under the annotation: what its directives say
    // is not known (`Annotation.directive_refused`).
    const refused_comment = !refused_declaration and expected.kind != .annotation_inside_function;
    const first = result.annotations.items[0];
    try std.testing.expectEqual(refused_declaration, first.binding == .refused);
    try std.testing.expectEqual(refused_comment, first.directive_refused);
}

const TestBound = struct { phase: Phase, line: u32, function_line: u32, name: []const u8 };

fn test_bound_expect(annotations: []const Annotation, expected: []const TestBound) !void {
    try std.testing.expectEqual(expected.len, annotations.len);
    for (annotations, expected) |ann, bound| {
        try std.testing.expectEqual(bound.phase, ann.phase);
        try std.testing.expectEqual(bound.line, ann.line);
        if (bound.name.len == 0) {
            try std.testing.expect(ann.binding == .skipped);
            continue;
        }
        const function = switch (ann.binding) {
            .function => |function| function,
            .none, .skipped, .refused => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(bound.function_line, function.line);
        try std.testing.expectEqualStrings(bound.name, function.name);
    }
}

test "walk: the function under the annotation, past its directives and blank lines" {
    var ts = try test_walk(
        \\// [route] .save_note
        \\// match GET /notes
        \\// query q
        \\
        \\export function accept(req: RouteRequest): RouteResult | null {
        \\  return { id: "", body: {} };
        \\}
        \\
        \\// [prefetch] .save_note
        \\
        \\export const reads = (msg: PrefetchMessage, db: PrefetchDb) => ({});
        \\
        \\// [handle] .save_note
        \\export function save(ctx: HandleContext, db: WriteDb): string {
        \\  return "ok";
        \\}
        \\
        \\// [render] .save_note
        \\export function page(ctx: RenderContext): string {
        \\  return "";
        \\}
        \\
        \\// [worker] .deliver_note
        \\// timeout 2m
        \\// failed .note_undelivered
        \\
        \\export async function deliver(input: unknown) {
        \\  return input;
        \\}
    , "t.ts");
    defer ts.deinit();

    try ts.expect_none();
    try test_bound_expect(ts.annotations.items, &.{
        .{ .phase = .translate, .line = 1, .function_line = 5, .name = "accept" },
        .{ .phase = .prefetch, .line = 9, .function_line = 11, .name = "reads" },
        .{ .phase = .execute, .line = 13, .function_line = 14, .name = "save" },
        .{ .phase = .render, .line = 18, .function_line = 19, .name = "page" },
        .{ .phase = .worker, .line = 23, .function_line = 27, .name = "deliver" },
    });
    try std.testing.expect(ts.annotations.items[0].route_match != null);
    try std.testing.expectEqual(@as(?u32, 120_000), ts.annotations.items[4].timeout_ms);
    try std.testing.expectEqualStrings("note_undelivered", ts.annotations.items[4].failed.?);
    for (ts.annotations.items[0..4]) |ann| try std.testing.expect(ann.failed == null);

    // In Zig, and a skipped handle, which binds none.
    var zig = try test_walk(
        \\const t = @import("../prelude.zig");
        \\
        \\// [route] .get_note
        \\// match GET /notes/:id
        \\pub fn route(ctx: t.Context) ?t.Message {
        \\    return null;
        \\}
        \\
        \\// [prefetch] .get_note
        \\
        \\pub fn prefetch(msg: t.Message) t.Prefetch {
        \\    return .{};
        \\}
        \\
        \\// [handle] .get_note
        \\
        \\// [render] .get_note
        \\pub fn render(ctx: t.Context) []const u8 {
        \\    return "";
        \\}
    , "test.zig");
    defer zig.deinit();

    try zig.expect_none();
    try test_bound_expect(zig.annotations.items, &.{
        .{ .phase = .translate, .line = 3, .function_line = 5, .name = "route" },
        .{ .phase = .prefetch, .line = 9, .function_line = 11, .name = "prefetch" },
        .{ .phase = .execute, .line = 15, .function_line = 0, .name = "" },
        .{ .phase = .render, .line = 17, .function_line = 18, .name = "render" },
    });
}

test "walk: two operations in one TypeScript file, each phase its own function" {
    var result = try test_walk(
        \\// [route] .pair_first
        \\// match POST /pair/first
        \\export function first_accept(req: RouteRequest): RouteResult | null { return null; }
        \\// [prefetch] .pair_first
        \\export function first_reads() { return {}; }
        \\// [handle] .pair_first
        \\export function first_save(): string { return "ok"; }
        \\// [render] .pair_first
        \\export function first_page(): string { return "first"; }
        \\
        \\// [route] .pair_second
        \\// match POST /pair/second
        \\export function second_accept(req: RouteRequest): RouteResult | null { return null; }
        \\// [prefetch] .pair_second
        \\export function second_reads() { return {}; }
        \\// [handle] .pair_second
        \\export function second_save(): string { return "ok"; }
        \\// [render] .pair_second
        \\export function second_page(): string { return "second"; }
    , "t.ts");
    defer result.deinit();

    try result.expect_none();
    const expected = [_]struct { operation: []const u8, name: []const u8 }{
        .{ .operation = "pair_first", .name = "first_accept" },
        .{ .operation = "pair_first", .name = "first_reads" },
        .{ .operation = "pair_first", .name = "first_save" },
        .{ .operation = "pair_first", .name = "first_page" },
        .{ .operation = "pair_second", .name = "second_accept" },
        .{ .operation = "pair_second", .name = "second_reads" },
        .{ .operation = "pair_second", .name = "second_save" },
        .{ .operation = "pair_second", .name = "second_page" },
    };
    try std.testing.expectEqual(@as(usize, expected.len), result.annotations.items.len);
    for (result.annotations.items, expected) |ann, bound| {
        try std.testing.expectEqualStrings(bound.operation, ann.operation);
        try std.testing.expectEqualStrings(bound.name, ann.binding.function.name);
    }
}

test "walk: each refusal of a declaration, at the name it declares, under its annotation" {
    // At the function's name; at the line's code when it declares none.
    const cases = [_]struct {
        content: []const u8,
        kind: build_diagnostic.Kind,
        column: u32,
        name: []const u8,
    }{
        .{
            .content = "// [handle] .save\nexport default function (ctx) {\n}\n",
            .kind = .declaration_not_a_function,
            .column = 1,
            .name = "",
        },
        .{
            .content = "// [handle] .save\nfunction save() {\n}\n",
            .kind = .function_not_exported,
            .column = 10,
            .name = "save",
        },
        .{
            .content = "// [handle] .save\nexport function save<T>(ctx: T) {\n}\n",
            .kind = .function_type_parameters,
            .column = 17,
            .name = "save",
        },
        .{
            .content = "// [handle] .save\nexport function save(a: string): string;\n" ++
                "export function save(a) {\n  return a;\n}\n",
            .kind = .function_without_body,
            .column = 17,
            .name = "save",
        },
        .{
            .content = "// [handle] .save\nexport const save = wrap(() => {});\n",
            .kind = .constant_not_a_function,
            .column = 14,
            .name = "save",
        },
        .{
            .content = "// [handle] .save\nexport const save = (ctx) => ok(ctx)\n\n" ++
                "export function other() {}\n",
            .kind = .arrow_without_semicolon,
            .column = 14,
            .name = "save",
        },
        .{
            .content = "// [handle] .save\nexport const save = (a) => (b) => a;\n",
            .kind = .arrow_returns_function,
            .column = 14,
            .name = "save",
        },
    };
    for (cases) |case| {
        try test_walk_refused(case.content, "t.ts", .{
            .kind = case.kind,
            .path = "t.ts",
            .line = 2,
            .column = case.column,
            .operation = "save",
        }, case.name, 1);
    }

    try test_walk_refused(
        "// [route] .get_note\n// match GET /notes/:id\npub const route = other.route;\n",
        "test.zig",
        .{
            .kind = .constant_not_a_function,
            .path = "test.zig",
            .line = 3,
            .column = 11,
            .operation = "get_note",
        },
        "route",
        1,
    );
    try test_walk_refused(
        "// [route] .get_note\npub fn route(ctx: Context) error{Bad}!void {\n}\n",
        "test.zig",
        .{
            .kind = .return_type_in_braces,
            .path = "test.zig",
            .line = 2,
            .column = 8,
            .operation = "get_note",
        },
        "route",
        1,
    );
    try test_walk_refused(
        "// [route] .get_note\nfn route(ctx: Context) void {}\n",
        "test.zig",
        .{
            .kind = .function_not_exported,
            .path = "test.zig",
            .line = 2,
            .column = 4,
            .operation = "get_note",
        },
        "route",
        1,
    );
    try test_walk_refused(
        "// [route] .get_note\nexport function route() {}\n",
        "test.zig",
        .{
            .kind = .declaration_not_a_function,
            .path = "test.zig",
            .line = 2,
            .column = 1,
            .operation = "get_note",
        },
        "",
        1,
    );
}

// --- What may stand between an annotation and its function ---

test "walk: a comment between an annotation and its function is refused, at its line" {
    // At the comment, under the annotation it stands under.
    const cases = [_]struct {
        content: []const u8,
        path: []const u8,
        line: u32,
        operation: []const u8,
    }{
        .{
            .content = "// [handle] .save\n// saves the note\nexport function handle() {\n" ++
                "  return \"ok\";\n}\n",
            .path = "t.ts",
            .line = 2,
            .operation = "save",
        },
        .{
            .content = "// [route] .get\n// match GET /a\n/// Reads it.\npub fn route() void {}\n",
            .path = "test.zig",
            .line = 3,
            .operation = "get",
        },
        // A mistyped directive.
        .{
            .content = "// [worker] .send\n// tiemout 2m\nexport async function send() {}\n",
            .path = "t.ts",
            .line = 2,
            .operation = "send",
        },
        // Another phase's directive.
        .{
            .content = "// [route] .get\n// match GET /a\n// every 5m\n" ++
                "export function route() {}\n",
            .path = "t.ts",
            .line = 3,
            .operation = "get",
        },
        .{
            .content = "// [cron] .purge\n// every 1m\n// what follows\n",
            .path = "t.ts",
            .line = 3,
            .operation = "purge",
        },
    };
    for (cases) |case| {
        try test_walk_refused(case.content, case.path, .{
            .kind = .comment_under_annotation,
            .path = case.path,
            .line = case.line,
            .column = 1,
            .operation = case.operation,
        }, "", 1);
    }

    // A comment under a handle with nothing to write: the render after
    // it is bound all the same.
    try test_walk_refused(
        "// [handle] .list\n// nothing to write\n\n// [render] .list\n" ++
            "export function render() {}\n",
        "t.ts",
        .{
            .kind = .comment_under_annotation,
            .path = "t.ts",
            .line = 2,
            .column = 1,
            .operation = "list",
        },
        "",
        2,
    );
}

test "walk: a comment above the annotation, and directives under it, bind the function" {
    var result = try test_walk(
        \\// Saves the note.
        \\// [handle] .save
        \\export function handle() {
        \\  return "ok";
        \\}
        \\
        \\// The note, read.
        \\// [prefetch] .save
        \\// @param json_array items.id
        \\export function prefetch() {
        \\  return {};
        \\}
        \\
        \\// [cron] .purge
        \\// every 1m
        \\
        \\// [prefetch] .purge
        \\export function purge_reads() {
        \\  return {};
        \\}
    , "t.ts");
    defer result.deinit();

    try result.expect_none();
    try test_bound_expect(result.annotations.items[0..2], &.{
        .{ .phase = .execute, .line = 2, .function_line = 3, .name = "handle" },
        .{ .phase = .prefetch, .line = 8, .function_line = 10, .name = "prefetch" },
    });
    try std.testing.expectEqual(@as(u8, 1), result.annotations.items[1].param_hint_count);
    // The [cron] binds none; the [prefetch] after it is its own.
    try std.testing.expectEqual(@as(usize, 4), result.annotations.items.len);
    try std.testing.expect(result.annotations.items[2].binding == .none);
    try test_bound_expect(result.annotations.items[3..], &.{
        .{ .phase = .prefetch, .line = 17, .function_line = 18, .name = "purge_reads" },
    });
}

test "walk: a directive not written as the build reads it is refused, at its line" {
    try test_walk_refused(
        "// [prefetch] .a\n// @param bad\nexport function prefetch() {}\n",
        "t.ts",
        .{ .kind = .param_malformed, .path = "t.ts", .line = 2, .column = 1, .operation = "a" },
        "",
        1,
    );
    // A query names the match's query: after it.
    try test_walk_refused(
        "// [route] .a\n// query q\n// match GET /a\nexport function route() {}\n",
        "t.ts",
        .{ .kind = .query_before_match, .path = "t.ts", .line = 2, .column = 1, .operation = "a" },
        "",
        1,
    );
}

test "walk: an annotation with no function is refused, but a [handle] or a [cron]" {
    // At the annotation's `[phase] .a`.
    const said: Expected = .{
        .kind = .annotation_without_function,
        .path = "t.ts",
        .line = 1,
        .column = 4,
        .operation = "a",
    };
    var buffer: [256]u8 = undefined;
    for ([_][]const u8{ "route", "prefetch", "render", "worker" }) |phase| {
        // A worker with the directives it must have: the one error is
        // its function's.
        const directives = if (std.mem.eql(u8, phase, "worker"))
            "// timeout 1s\n// failed .f\n"
        else
            "";
        // Followed by the next annotation, and by the end of the file.
        const next = try std.fmt.bufPrint(
            &buffer,
            "// [{s}] .a\n{s}// [handle] .a\nexport function handle() {{}}\n",
            .{ phase, directives },
        );
        try test_walk_refused(next, "t.ts", said, "", 2);
        const end = try std.fmt.bufPrint(&buffer, "// [{s}] .a\n{s}", .{ phase, directives });
        try test_walk_refused(end, "t.ts", said, "", 1);
    }

    for ([_][]const u8{
        "// [handle] .a\n// [render] .a\nexport function render() {}\n",
        "// [handle] .a\n",
        "// [handle] .a\n\n",
    }) |content| {
        var result = try test_walk(content, "t.ts");
        defer result.deinit();

        try result.expect_none();
        try std.testing.expectEqual(Phase.execute, result.annotations.items[0].phase);
        try std.testing.expect(result.annotations.items[0].binding == .skipped);
    }

    // A [cron] is followed by its phases, by code that is the file's
    // own, or by the end of the file.
    for ([_][]const u8{
        "// [cron] .purge\n// every 1m\n// [prefetch] .purge\nexport function p() {}\n",
        "// [cron] .purge\n// every 1m\nconst limit = 10;\n",
        "// [cron] .purge\n// every 1m\n",
    }) |content| {
        var result = try test_walk(content, "t.ts");
        defer result.deinit();

        try result.expect_none();
        try std.testing.expectEqual(Phase.cron, result.annotations.items[0].phase);
        try std.testing.expect(result.annotations.items[0].binding == .none);
    }
}

test "walk: an annotation inside a bound function is refused" {
    const content =
        \\// [handle] .save
        \\export function handle() {
        \\  // [render] .save
        \\  return "ok";
        \\}
    ;
    // At the inner annotation, naming the function it is inside.
    try test_walk_refused(
        content,
        "t.ts",
        .{
            .kind = .annotation_inside_function,
            .path = "t.ts",
            .line = 3,
            .column = 6,
            .operation = "save",
        },
        "handle",
        1,
    );

    // And at the annotation that binds that function.
    var result = try test_walk(content, "t.ts");
    defer result.deinit();

    const related = result.diagnostics.errors_slice()[0].related.?;
    try std.testing.expectEqual(@as(u16, 0), related.file);
    try std.testing.expectEqualStrings("[handle] .save", related.span.text(content));
}

// --- The phases an operation needs ---

test "phase_need: what each phase of each kind of operation must be" {
    comptime {
        // Only a request's [handle] may be skipped.
        var skippable: u32 = 0;
        for (std.enums.values(OperationKind)) |kind| {
            for (std.enums.values(Phase)) |phase| {
                if (phase_need(kind, phase) == .function_or_skipped) skippable += 1;
            }
        }
        assert(skippable == 1);
    }
    const Cell = struct { kind: OperationKind, phase: Phase, need: PhaseNeed };
    const cells = [_]Cell{
        .{ .kind = .request, .phase = .translate, .need = .function },
        .{ .kind = .request, .phase = .prefetch, .need = .function },
        .{ .kind = .request, .phase = .execute, .need = .function_or_skipped },
        .{ .kind = .request, .phase = .render, .need = .function },
        .{ .kind = .request, .phase = .worker, .need = .forbidden },
        .{ .kind = .request, .phase = .cron, .need = .forbidden },
        .{ .kind = .worker, .phase = .translate, .need = .forbidden },
        .{ .kind = .worker, .phase = .prefetch, .need = .forbidden },
        .{ .kind = .worker, .phase = .execute, .need = .forbidden },
        .{ .kind = .worker, .phase = .render, .need = .forbidden },
        .{ .kind = .worker, .phase = .worker, .need = .function },
        .{ .kind = .worker, .phase = .cron, .need = .forbidden },
        .{ .kind = .cron, .phase = .translate, .need = .forbidden },
        .{ .kind = .cron, .phase = .prefetch, .need = .function },
        .{ .kind = .cron, .phase = .execute, .need = .function },
        .{ .kind = .cron, .phase = .render, .need = .forbidden },
        .{ .kind = .cron, .phase = .worker, .need = .forbidden },
        .{ .kind = .cron, .phase = .cron, .need = .annotation_only },
        .{ .kind = .submitted, .phase = .translate, .need = .forbidden },
        .{ .kind = .submitted, .phase = .prefetch, .need = .function },
        .{ .kind = .submitted, .phase = .execute, .need = .function },
        .{ .kind = .submitted, .phase = .render, .need = .forbidden },
        .{ .kind = .submitted, .phase = .worker, .need = .forbidden },
        .{ .kind = .submitted, .phase = .cron, .need = .forbidden },
    };
    // Every cell of the table, each once.
    comptime assert(cells.len == std.enums.values(OperationKind).len *
        std.enums.values(Phase).len);
    for (cells, 0..) |cell, index| {
        for (cells[0..index]) |earlier| {
            try std.testing.expect(earlier.kind != cell.kind or earlier.phase != cell.phase);
        }
        try std.testing.expectEqual(cell.need, phase_need(cell.kind, cell.phase));
    }
}

const test_function: Function = .{
    .name = "f",
    .line = 2,
    .declaration = .{ .start = 0, .end = 0 },
    .header = .{ .start = 0, .end = 0 },
    .body = .{ .start = 0, .end = 0 },
    .body_kind = .block,
};

/// `phases_check` and `operation_kind` read no worker target's site.
const no_site: Span = .{ .start = 0, .end = 0 };

/// The annotation on line `line` of `files[file_index]`, which is
/// `// [phase] .operation`: its span is that text.
fn test_phase(
    files: []const File,
    file_index: u16,
    phase: Phase,
    operation: []const u8,
    line: u32,
) Annotation {
    assert(line > 0);
    const content = files[file_index].content;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var line_number: u32 = 0;
    const text = while (lines.next()) |text| {
        line_number += 1;
        if (line_number == line) break text;
    } else unreachable;
    const annotation = text[std.mem.indexOfScalar(u8, text, '[').?..];
    var buffer: [128]u8 = undefined;
    const written = std.fmt.bufPrint(&buffer, "[{s}] .{s}", .{
        scanner.user_phase_name(phase),
        operation,
    }) catch unreachable;
    assert(std.mem.eql(u8, annotation, written));

    const binding: Binding = switch (phase) {
        .cron => .none,
        else => .{ .function = test_function },
    };
    return .{
        .phase = phase,
        .operation = operation,
        .file = files[file_index].path,
        .line = line,
        .file_index = file_index,
        .span = Span.of(content, annotation),
        .binding = binding,
    };
}

fn test_skipped(files: []const File, file_index: u16, operation: []const u8, line: u32) Annotation {
    var handle = test_phase(files, file_index, .execute, operation, line);
    handle.binding = .skipped;
    return handle;
}

/// A diagnostic `phases_check` adds, and the name it gives ("" none).
const TestSaid = struct { expected: Expected, name: []const u8 };

/// Where one operation's annotations are: a diagnostic about one is at
/// its `[phase] .operation`, which follows `// `.
const TestPlace = struct {
    path: []const u8,
    operation: []const u8,

    fn at(place: TestPlace, kind: build_diagnostic.Kind, line: u32, name: []const u8) TestSaid {
        return .{
            .expected = .{
                .kind = kind,
                .path = place.path,
                .line = line,
                .column = 4,
                .operation = place.operation,
            },
            .name = name,
        };
    }
};

const TestPhases = struct {
    annotations: []const Annotation,
    /// The operations the workers name (`worker_targets`).
    targets: []const WorkerTarget = &.{},
    said: []const TestSaid,
};

fn test_phases_expect(files: []const File, cases: []const TestPhases) !void {
    for (cases) |case| {
        var diagnostics: Diagnostics = .{};
        phases_check(&diagnostics, case.annotations, case.targets);

        var expected_buffer: [8]Expected = undefined;
        for (case.said, 0..) |said, index| expected_buffer[index] = said.expected;
        const expected = expected_buffer[0..case.said.len];
        try build_diagnostic.expect_errors(files, &diagnostics, expected);
        try build_diagnostic.expect_warnings(files, &diagnostics, &.{});
        for (case.said, diagnostics.errors_slice()) |said, found| {
            try std.testing.expectEqualStrings(said.name, found.name.slice());
        }
    }
}

test "phases_check: a request, its handle skipped or not" {
    const files = [_]File{.{
        .path = "src/list.ts",
        .content =
        \\// [route] .list
        \\
        \\
        \\
        \\// [prefetch] .list
        \\
        \\
        \\
        \\// [handle] .list
        \\
        \\
        \\
        \\
        \\// [render] .list
        \\
        ,
    }};
    const route = test_phase(&files, 0, .translate, "list", 1);
    const prefetch = test_phase(&files, 0, .prefetch, "list", 5);
    const handle = test_phase(&files, 0, .execute, "list", 9);
    const skipped = test_skipped(&files, 0, "list", 9);
    const render = test_phase(&files, 0, .render, "list", 14);
    // A phase missing is said at the operation's first annotation.
    const list: TestPlace = .{ .path = "src/list.ts", .operation = "list" };
    try test_phases_expect(&files, &.{
        .{ .annotations = &.{ route, prefetch, handle, render }, .said = &.{} },
        .{ .annotations = &.{ route, prefetch, skipped, render }, .said = &.{} },
        .{
            .annotations = &.{ route, skipped, render },
            .said = &.{list.at(.request_phase_missing, 1, "prefetch")},
        },
        .{
            .annotations = &.{ route, prefetch, render },
            .said = &.{list.at(.request_phase_missing, 1, "handle")},
        },
    });
}

test "phases_check: a worker is its [worker], and has no other phase" {
    const files = [_]File{
        .{
            .path = "src/email.ts",
            .content =
            \\// [route] .send_email
            \\// [worker] .send_email
            \\
            \\
            \\// [prefetch] .send_email
            \\
            \\
            \\
            \\// [handle] .send_email
            \\
            \\
            \\
            \\
            \\// [render] .send_email
            \\
            ,
        },
        .{ .path = "handlers/send.zig", .content = "// [worker] .send\n" },
    };
    const worker = test_phase(&files, 0, .worker, "send_email", 2);
    const email: TestPlace = .{ .path = "src/email.ts", .operation = "send_email" };
    try test_phases_expect(&files, &.{
        .{ .annotations = &.{worker}, .said = &.{} },
        .{
            .annotations = &.{ worker, test_phase(&files, 0, .execute, "send_email", 9) },
            .said = &.{email.at(.worker_has_phase, 9, "handle")},
        },
        .{
            .annotations = &.{ worker, test_skipped(&files, 0, "send_email", 9) },
            .said = &.{email.at(.worker_has_phase, 9, "handle")},
        },
        .{
            .annotations = &.{ worker, test_phase(&files, 0, .render, "send_email", 14) },
            .said = &.{email.at(.worker_has_phase, 14, "render")},
        },
        .{
            .annotations = &.{ worker, test_phase(&files, 0, .translate, "send_email", 1) },
            .said = &.{email.at(.worker_has_phase, 1, "route")},
        },
        .{
            .annotations = &.{ worker, test_phase(&files, 0, .prefetch, "send_email", 5) },
            .said = &.{email.at(.worker_has_phase, 5, "prefetch")},
        },
        // Named by another worker, it is a worker all the same: what a
        // worker may name is `worker_targets_check`'s.
        .{
            .annotations = &.{worker},
            .targets = &.{.{
                .worker = "other",
                .operation = "send_email",
                .failure = false,
                .site = no_site,
            }},
            .said = &.{},
        },
        // A worker in a Zig file.
        .{
            .annotations = &.{test_phase(&files, 1, .worker, "send", 1)},
            .said = &.{(TestPlace{ .path = "handlers/send.zig", .operation = "send" })
                .at(.worker_in_zig, 1, "")},
        },
    });
}

test "phases_check: an operation a worker submits has a prefetch and a handle" {
    const files = [_]File{.{
        .path = "src/sent.ts",
        .content =
        \\// [route] .email_sent
        \\
        \\
        \\// [prefetch] .email_sent
        \\
        \\
        \\
        \\
        \\// [handle] .email_sent
        \\
        \\
        \\
        \\
        \\// [render] .email_sent
        \\
        ,
    }};
    const prefetch = test_phase(&files, 0, .prefetch, "email_sent", 4);
    const handle = test_phase(&files, 0, .execute, "email_sent", 9);
    const render = test_phase(&files, 0, .render, "email_sent", 14);
    const called: []const WorkerTarget = &.{
        .{ .worker = "send_email", .operation = "email_sent", .failure = false, .site = no_site },
    };
    const failure: []const WorkerTarget = &.{
        .{ .worker = "send_email", .operation = "email_sent", .failure = true, .site = no_site },
    };
    const sent: TestPlace = .{ .path = "src/sent.ts", .operation = "email_sent" };
    try test_phases_expect(&files, &.{
        .{ .annotations = &.{ prefetch, handle }, .targets = called, .said = &.{} },
        .{ .annotations = &.{ prefetch, handle }, .targets = failure, .said = &.{} },
        .{
            .annotations = &.{ prefetch, handle, render },
            .targets = called,
            .said = &.{sent.at(.submitted_has_render, 14, "")},
        },
        // A phase missing is said at the operation's first annotation.
        .{
            .annotations = &.{handle},
            .targets = failure,
            .said = &.{sent.at(.submitted_phase_missing, 9, "prefetch")},
        },
        .{
            .annotations = &.{prefetch},
            .targets = called,
            .said = &.{sent.at(.submitted_phase_missing, 4, "handle")},
        },
        .{
            .annotations = &.{ prefetch, test_skipped(&files, 0, "email_sent", 9) },
            .targets = called,
            .said = &.{sent.at(.submitted_handle_without_function, 9, "")},
        },
        // With a [route] it is a request, routed and rendered for its own
        // requests: what it is missing is a request's.
        .{
            .annotations = &.{ test_phase(&files, 0, .translate, "email_sent", 1), prefetch },
            .targets = called,
            .said = &.{
                sent.at(.request_phase_missing, 1, "handle"),
                sent.at(.request_phase_missing, 1, "render"),
            },
        },
        // Named by no worker, it is a request with no route.
        .{
            .annotations = &.{ prefetch, handle },
            .said = &.{
                sent.at(.request_phase_missing, 4, "route"),
                sent.at(.request_phase_missing, 4, "render"),
            },
        },
    });
}

test "operation_kind: by its annotations, and by the workers that name it" {
    const named: []const WorkerTarget = &.{
        .{ .worker = "send", .operation = "sent", .failure = false, .site = no_site },
        .{ .worker = "send", .operation = "unsent", .failure = true, .site = no_site },
        .{ .worker = "send", .operation = "list", .failure = false, .site = no_site },
    };
    const files = [_]File{
        .{ .path = "src/send.ts", .content = "// [worker] .send\n" },
        .{ .path = "src/sent.ts", .content = "// [prefetch] .sent\n\n\n\n// [handle] .sent\n" },
        .{ .path = "src/unsent.ts", .content = "// [prefetch] .unsent\n" },
        .{ .path = "src/list.ts", .content = "// [route] .list\n" },
        .{ .path = "src/purge.ts", .content = "// [cron] .purge\n\n// [worker] .purge\n" },
        .{ .path = "src/orphan.ts", .content = "// [prefetch] .orphan\n" },
    };
    const annotations = [_]Annotation{
        test_phase(&files, 0, .worker, "send", 1),
        test_phase(&files, 1, .prefetch, "sent", 1),
        test_phase(&files, 1, .execute, "sent", 5),
        test_phase(&files, 2, .prefetch, "unsent", 1),
        test_phase(&files, 3, .translate, "list", 1),
        test_phase(&files, 4, .cron, "purge", 1),
        test_phase(&files, 4, .worker, "purge", 3),
        test_phase(&files, 5, .prefetch, "orphan", 1),
    };
    const Case = struct { operation: []const u8, kind: OperationKind };
    for ([_]Case{
        .{ .operation = "send", .kind = .worker },
        .{ .operation = "sent", .kind = .submitted },
        .{ .operation = "unsent", .kind = .submitted },
        // Routed: a request, named or not.
        .{ .operation = "list", .kind = .request },
        // A [cron] makes a cron whatever else it has.
        .{ .operation = "purge", .kind = .cron },
        .{ .operation = "orphan", .kind = .request },
    }) |case| {
        try std.testing.expectEqual(case.kind, operation_kind(&annotations, named, case.operation));
    }
    // With no worker naming it, what a worker would submit is a request.
    try std.testing.expectEqual(OperationKind.request, operation_kind(&annotations, &.{}, "sent"));
}

test "phases_check: a cron has a prefetch and a handle, and nothing else" {
    const files = [_]File{.{
        .path = "src/purge.ts",
        .content =
        \\// [cron] .purge
        \\
        \\// [route] .purge
        \\// [prefetch] .purge
        \\
        \\
        \\
        \\
        \\// [handle] .purge
        \\
        \\
        \\// [worker] .purge
        \\
        \\// [render] .purge
        \\
        ,
    }};
    const cron = test_phase(&files, 0, .cron, "purge", 1);
    const prefetch = test_phase(&files, 0, .prefetch, "purge", 4);
    const handle = test_phase(&files, 0, .execute, "purge", 9);
    // A phase missing is said at the cron's [cron].
    const purge: TestPlace = .{ .path = "src/purge.ts", .operation = "purge" };
    try test_phases_expect(&files, &.{
        .{ .annotations = &.{ cron, prefetch, handle }, .said = &.{} },
        .{
            .annotations = &.{ cron, prefetch },
            .said = &.{purge.at(.cron_phase_missing, 1, "handle")},
        },
        .{
            .annotations = &.{ cron, handle },
            .said = &.{purge.at(.cron_phase_missing, 1, "prefetch")},
        },
        .{
            .annotations = &.{
                cron,
                prefetch,
                handle,
                test_phase(&files, 0, .render, "purge", 14),
            },
            .said = &.{purge.at(.cron_has_phase, 14, "render")},
        },
        .{
            .annotations = &.{
                cron,
                test_phase(&files, 0, .translate, "purge", 3),
                prefetch,
                handle,
            },
            .said = &.{purge.at(.cron_has_phase, 3, "route")},
        },
        // A [worker] on a cron is reported once, as the cron's.
        .{
            .annotations = &.{
                cron,
                prefetch,
                handle,
                test_phase(&files, 0, .worker, "purge", 12),
            },
            .said = &.{purge.at(.cron_has_phase, 12, "worker")},
        },
        .{
            .annotations = &.{ cron, prefetch, test_skipped(&files, 0, "purge", 9) },
            .said = &.{purge.at(.cron_handle_without_function, 9, "")},
        },
    });
}
