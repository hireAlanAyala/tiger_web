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
    report: std.ArrayList(u8),

    fn deinit(walk: *TestWalk) void {
        for (walk.annotations.items) |ann| {
            std.testing.allocator.free(ann.operation);
            std.testing.allocator.free(ann.file);
            if (ann.failed) |failed| std.testing.allocator.free(failed);
            if (ann.route_match) |route_match| route_match.deinit(std.testing.allocator);
        }
        walk.annotations.deinit();
        walk.report.deinit();
    }
};

/// One file through the walk, as `scan` reads it: what it refuses goes
/// to the result's `report`.
fn test_walk(content: []const u8, path: []const u8) !TestWalk {
    var result: TestWalk = .{
        .annotations = std.ArrayList(Annotation).init(std.testing.allocator),
        .errors = 0,
        .report = std.ArrayList(u8).init(std.testing.allocator),
    };
    errdefer result.deinit();
    const writer = result.report.writer();
    result.errors = try scanner.file_scan(
        std.testing.allocator,
        writer.any(),
        content,
        path,
        &result.annotations,
    );
    return result;
}

/// What the walk says of one file, which it refuses once, and how many
/// annotations it registered all the same.
fn test_walk_refused(
    content: []const u8,
    path: []const u8,
    expected: []const u8,
    registered: usize,
) !void {
    var result = try test_walk(content, path);
    defer result.deinit();

    try std.testing.expectEqualStrings(expected, result.report.items);
    try std.testing.expectEqual(@as(u32, 1), result.errors);
    try std.testing.expectEqual(registered, result.annotations.items.len);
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
            .none, .skipped => return error.TestUnexpectedResult,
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

    try std.testing.expectEqualStrings("", ts.report.items);
    try std.testing.expectEqual(@as(u32, 0), ts.errors);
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

    try std.testing.expectEqualStrings("", zig.report.items);
    try std.testing.expectEqual(@as(u32, 0), zig.errors);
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

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqualStrings("", result.report.items);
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

test "walk: each refusal of a declaration says what to write instead" {
    const above = "error: t.ts:1: [handle] .save is above ";
    const cases = [_]struct { content: []const u8, said: []const u8 }{
        .{
            .content = "// [handle] .save\nexport default function (ctx) {\n}\n",
            .said = above ++ "code that is not a function the build can name. Write the " ++
                "function on the first line under the annotation and its directives, as " ++
                "`export function name(`, `export async function name(` or " ++
                "`export const name =`\n",
        },
        .{
            .content = "// [handle] .save\nfunction save() {\n}\n",
            .said = above ++ "`save`, which is not exported: the build imports the " ++
                "function by its name. Write `export` before it\n",
        },
        .{
            .content = "// [handle] .save\nexport function save<T>(ctx: T) {\n}\n",
            .said = above ++ "`save`, which takes type parameters: a phase function is " ++
                "called by the framework with one type. Remove the type parameters\n",
        },
        .{
            .content = "// [handle] .save\nexport function save(a: string): string;\n" ++
                "export function save(a) {\n  return a;\n}\n",
            .said = above ++ "a declaration of `save` that has no body (an overload " ++
                "signature). Write the annotation above the function that has the body\n",
        },
        .{
            .content = "// [handle] .save\nexport const save = wrap(() => {});\n",
            .said = above ++ "`save`, whose value is not a function written there. The " ++
                "build checks the function's body: write it as a function declaration or " ++
                "as an arrow function\n",
        },
        .{
            .content = "// [handle] .save\nexport const save = (ctx) => ok(ctx)\n\n" ++
                "export function other() {}\n",
            .said = above ++ "`save`, an arrow function with no `;` at its end: the build " ++
                "cannot tell where it stops. End it with `;`\n",
        },
        .{
            .content = "// [handle] .save\nexport const save = (a) => (b) => a;\n",
            .said = above ++ "`save`, an arrow function that returns an arrow function or " ++
                "whose return type is a function type. Write it as a function declaration\n",
        },
    };
    for (cases) |case| try test_walk_refused(case.content, "t.ts", case.said, 0);

    const zig_above = "error: test.zig:1: [route] .get_note is above ";
    try test_walk_refused(
        "// [route] .get_note\n// match GET /notes/:id\npub const route = other.route;\n",
        "test.zig",
        zig_above ++ "`route`, whose value is not a function written there. The build " ++
            "checks the function's body: write it as a function declaration or as an " ++
            "arrow function\n",
        0,
    );
    try test_walk_refused(
        "// [route] .get_note\npub fn route(ctx: Context) error{Bad}!void {\n}\n",
        "test.zig",
        zig_above ++ "`route`, whose return type is written in braces. Name the type in " ++
            "a constant and return that\n",
        0,
    );
    try test_walk_refused(
        "// [route] .get_note\nfn route(ctx: Context) void {}\n",
        "test.zig",
        zig_above ++ "`route`, which is not exported: the build imports the function by " ++
            "its name. Write `pub` before it\n",
        0,
    );
    try test_walk_refused(
        "// [route] .get_note\nexport function route() {}\n",
        "test.zig",
        zig_above ++ "code that is not a function the build can name. Write the function " ++
            "on the first line under the annotation and its directives, as `pub fn name(`\n",
        0,
    );
}

// --- What may stand between an annotation and its function ---

test "walk: a comment between an annotation and its function is refused, at its line" {
    const between = "a comment between ";
    const above = ": write the comment above the annotation\n";
    const route_directives = "Under an annotation come only its directives (`// match`, " ++
        "`// query`, `// live`) and then its function";
    const cases = [_]struct { content: []const u8, path: []const u8, said: []const u8 }{
        .{
            .content = "// [handle] .save\n// saves the note\nexport function handle() {\n" ++
                "  return \"ok\";\n}\n",
            .path = "t.ts",
            .said = "error: t.ts:2: " ++ between ++ "[handle] .save (line 1) and its " ++
                "function. Under [handle] comes only its function" ++ above,
        },
        .{
            .content = "// [route] .get\n// match GET /a\n/// Reads it.\npub fn route() void {}\n",
            .path = "test.zig",
            .said = "error: test.zig:3: " ++ between ++ "[route] .get (line 1) and its " ++
                "function. " ++ route_directives ++ above,
        },
        // A mistyped directive.
        .{
            .content = "// [worker] .send\n// tiemout 2m\nexport async function send() {}\n",
            .path = "t.ts",
            .said = "error: t.ts:2: " ++ between ++ "[worker] .send (line 1) and its " ++
                "function. Under an annotation come only its directives (`// timeout`, " ++
                "`// failed`) and then its function" ++ above,
        },
        // Another phase's directive.
        .{
            .content = "// [route] .get\n// match GET /a\n// every 5m\n" ++
                "export function route() {}\n",
            .path = "t.ts",
            .said = "error: t.ts:3: " ++ between ++ "[route] .get (line 1) and its " ++
                "function. " ++ route_directives ++ above,
        },
        .{
            .content = "// [cron] .purge\n// every 1m\n// what follows\n",
            .path = "t.ts",
            .said = "error: t.ts:3: " ++ between ++ "[cron] .purge (line 1) and its " ++
                "function. Under an annotation come only its directives (`// every`) and " ++
                "then its function" ++ above,
        },
    };
    for (cases) |case| try test_walk_refused(case.content, case.path, case.said, 0);

    // A comment under a handle with nothing to write: the render after
    // it is bound all the same.
    try test_walk_refused(
        "// [handle] .list\n// nothing to write\n\n// [render] .list\n" ++
            "export function render() {}\n",
        "t.ts",
        "error: t.ts:2: " ++ between ++ "[handle] .list (line 1) and its function. Under " ++
            "[handle] comes only its function" ++ above,
        1,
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

    try std.testing.expectEqualStrings("", result.report.items);
    try std.testing.expectEqual(@as(u32, 0), result.errors);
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
        "error: t.ts:2: `// @param` under [prefetch] .a is not written as the build reads it\n",
        1,
    );
    // A query names the match's query: after it.
    try test_walk_refused(
        "// [route] .a\n// query q\n// match GET /a\nexport function route() {}\n",
        "t.ts",
        "error: t.ts:2: `// query` under [route] .a is not written as the build reads it\n",
        1,
    );
}

test "walk: an annotation with no function is refused, but a [handle] or a [cron]" {
    var buffer: [256]u8 = undefined;
    for ([_][]const u8{ "route", "prefetch", "render", "worker" }) |phase| {
        const said = try std.fmt.allocPrint(
            std.testing.allocator,
            "error: t.ts:1: [{s}] .a has no function under it. Only a request's [handle] " ++
                "may be written without one\n",
            .{phase},
        );
        defer std.testing.allocator.free(said);

        // Followed by the next annotation, and by the end of the file.
        const next = try std.fmt.bufPrint(
            &buffer,
            "// [{s}] .a\n// [handle] .a\nexport function handle() {{}}\n",
            .{phase},
        );
        try test_walk_refused(next, "t.ts", said, 1);
        const end = try std.fmt.bufPrint(&buffer, "// [{s}] .a\n", .{phase});
        try test_walk_refused(end, "t.ts", said, 0);
    }

    for ([_][]const u8{
        "// [handle] .a\n// [render] .a\nexport function render() {}\n",
        "// [handle] .a\n",
        "// [handle] .a\n\n",
    }) |content| {
        var result = try test_walk(content, "t.ts");
        defer result.deinit();

        try std.testing.expectEqual(@as(u32, 0), result.errors);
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

        try std.testing.expectEqual(@as(u32, 0), result.errors);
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
    try test_walk_refused(
        content,
        "t.ts",
        "error: t.ts:3: [render] .save is inside the function `handle` that [handle] .save " ++
            "(line 1) binds. An annotation is written above a function at the top level " ++
            "of its file\n",
        1,
    );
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

fn test_phase(phase: Phase, operation: []const u8, file: []const u8, line: u32) Annotation {
    const binding: Binding = switch (phase) {
        .cron => .none,
        else => .{ .function = test_function },
    };
    return .{
        .phase = phase,
        .operation = operation,
        .file = file,
        .line = line,
        .binding = binding,
    };
}

fn test_skipped(operation: []const u8, file: []const u8, line: u32) Annotation {
    var handle = test_phase(.execute, operation, file, line);
    handle.binding = .skipped;
    return handle;
}

const TestPhases = struct {
    annotations: []const Annotation,
    /// The operations the workers name (`worker_targets`).
    targets: []const WorkerTarget = &.{},
    said: []const u8,
};

fn test_phases_expect(cases: []const TestPhases) !void {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    for (cases) |case| {
        report.clearRetainingCapacity();
        const errors = try phases_check(report.writer(), case.annotations, case.targets);
        try std.testing.expectEqualStrings(case.said, report.items);
        // One line for each error.
        try std.testing.expectEqual(std.mem.count(u8, case.said, "\n"), errors);
    }
}

test "phases_check: a request, its handle skipped or not" {
    const route = test_phase(.translate, "list", "src/list.ts", 1);
    const prefetch = test_phase(.prefetch, "list", "src/list.ts", 5);
    const handle = test_phase(.execute, "list", "src/list.ts", 9);
    const skipped = test_skipped("list", "src/list.ts", 9);
    const render = test_phase(.render, "list", "src/list.ts", 14);
    try test_phases_expect(&.{
        .{ .annotations = &.{ route, prefetch, handle, render }, .said = "" },
        .{ .annotations = &.{ route, prefetch, skipped, render }, .said = "" },
        .{
            .annotations = &.{ route, skipped, render },
            .said = "error: missing handler for [prefetch] .list\n",
        },
        .{
            .annotations = &.{ route, prefetch, render },
            .said = "error: missing handler for [handle] .list\n",
        },
    });
}

test "phases_check: a worker is its [worker], and has no other phase" {
    const worker = test_phase(.worker, "send_email", "src/email.ts", 2);
    const cannot = ".send_email is a worker: it cannot have a ";
    const one = ". A worker is one function: the operation it names has the [handle]\n";
    try test_phases_expect(&.{
        .{ .annotations = &.{worker}, .said = "" },
        .{
            .annotations = &.{ worker, test_phase(.execute, "send_email", "src/email.ts", 9) },
            .said = "error: src/email.ts:9: " ++ cannot ++ "[handle]" ++ one,
        },
        .{
            .annotations = &.{ worker, test_skipped("send_email", "src/email.ts", 9) },
            .said = "error: src/email.ts:9: " ++ cannot ++ "[handle]" ++ one,
        },
        .{
            .annotations = &.{ worker, test_phase(.render, "send_email", "src/email.ts", 14) },
            .said = "error: src/email.ts:14: " ++ cannot ++ "[render]" ++ one,
        },
        .{
            .annotations = &.{ worker, test_phase(.translate, "send_email", "src/email.ts", 1) },
            .said = "error: src/email.ts:1: " ++ cannot ++ "[route]" ++ one,
        },
        .{
            .annotations = &.{ worker, test_phase(.prefetch, "send_email", "src/email.ts", 5) },
            .said = "error: src/email.ts:5: " ++ cannot ++ "[prefetch]" ++ one,
        },
        // Named by another worker, it is a worker all the same: what a
        // worker may name is `worker_targets_check`'s.
        .{
            .annotations = &.{worker},
            .targets = &.{.{ .worker = "other", .operation = "send_email", .failure = false }},
            .said = "",
        },
        // A worker in a Zig file.
        .{
            .annotations = &.{test_phase(.worker, "send", "handlers/send.zig", 1)},
            .said = "error: handlers/send.zig:1: [worker] .send is in a Zig file: workers " ++
                "are written in TypeScript for now\n",
        },
    });
}

test "phases_check: an operation a worker submits has a prefetch and a handle" {
    const prefetch = test_phase(.prefetch, "email_sent", "src/sent.ts", 4);
    const handle = test_phase(.execute, "email_sent", "src/sent.ts", 9);
    const render = test_phase(.render, "email_sent", "src/sent.ts", 14);
    const called: []const WorkerTarget = &.{
        .{ .worker = "send_email", .operation = "email_sent", .failure = false },
    };
    const failure: []const WorkerTarget = &.{
        .{ .worker = "send_email", .operation = "email_sent", .failure = true },
    };
    const submitted = ".email_sent is submitted by worker .send_email";
    try test_phases_expect(&.{
        .{ .annotations = &.{ prefetch, handle }, .targets = called, .said = "" },
        .{ .annotations = &.{ prefetch, handle }, .targets = failure, .said = "" },
        .{
            .annotations = &.{ prefetch, handle, render },
            .targets = called,
            .said = "error: src/sent.ts:14: " ++ submitted ++ " and has no address, so " ++
                "nothing renders it: it has a [prefetch] and a [handle]\n",
        },
        .{
            .annotations = &.{handle},
            .targets = failure,
            .said = "error: src/sent.ts:9: " ++ submitted ++ ", and has no [prefetch]: an " ++
                "operation a worker submits has a [prefetch] and a [handle]\n",
        },
        .{
            .annotations = &.{prefetch},
            .targets = called,
            .said = "error: src/sent.ts:4: " ++ submitted ++ ", and has no [handle]: an " ++
                "operation a worker submits has a [prefetch] and a [handle]\n",
        },
        .{
            .annotations = &.{ prefetch, test_skipped("email_sent", "src/sent.ts", 9) },
            .targets = called,
            .said = "error: src/sent.ts:9: [handle] .email_sent has no function under it: an " ++
                "operation a worker submits has a [handle] with a function\n",
        },
        // With a [route] it is a request, routed and rendered for its own
        // requests: what it is missing is a request's.
        .{
            .annotations = &.{ test_phase(.translate, "email_sent", "src/sent.ts", 1), prefetch },
            .targets = called,
            .said = "error: missing handler for [handle] .email_sent\n" ++
                "error: missing handler for [render] .email_sent\n",
        },
        // Named by no worker, it is a request with no route.
        .{
            .annotations = &.{ prefetch, handle },
            .said = "error: missing handler for [route] .email_sent\n" ++
                "error: missing handler for [render] .email_sent\n",
        },
    });
}

test "operation_kind: by its annotations, and by the workers that name it" {
    const named: []const WorkerTarget = &.{
        .{ .worker = "send", .operation = "sent", .failure = false },
        .{ .worker = "send", .operation = "unsent", .failure = true },
        .{ .worker = "send", .operation = "list", .failure = false },
    };
    const annotations = [_]Annotation{
        test_phase(.worker, "send", "src/send.ts", 1),
        test_phase(.prefetch, "sent", "src/sent.ts", 1),
        test_phase(.execute, "sent", "src/sent.ts", 5),
        test_phase(.prefetch, "unsent", "src/unsent.ts", 1),
        test_phase(.translate, "list", "src/list.ts", 1),
        test_phase(.cron, "purge", "src/purge.ts", 1),
        test_phase(.worker, "purge", "src/purge.ts", 3),
        test_phase(.prefetch, "orphan", "src/orphan.ts", 1),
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
    const cron = test_phase(.cron, "purge", "src/purge.ts", 1);
    const prefetch = test_phase(.prefetch, "purge", "src/purge.ts", 4);
    const handle = test_phase(.execute, "purge", "src/purge.ts", 9);
    const cannot = "is a cron: it cannot have a ";
    const has = "a cron has a [prefetch] and a [handle]\n";
    const no_request = "A cron has no request and no page: it has a [prefetch] and a [handle]\n";
    try test_phases_expect(&.{
        .{ .annotations = &.{ cron, prefetch, handle }, .said = "" },
        .{
            .annotations = &.{ cron, prefetch },
            .said = "error: src/purge.ts:1: cron .purge missing [handle] phase: " ++ has,
        },
        .{
            .annotations = &.{ cron, handle },
            .said = "error: src/purge.ts:1: cron .purge missing [prefetch] phase: " ++ has,
        },
        .{
            .annotations = &.{
                cron,
                prefetch,
                handle,
                test_phase(.render, "purge", "src/purge.ts", 14),
            },
            .said = "error: src/purge.ts:14: .purge " ++ cannot ++ "[render]. " ++ no_request,
        },
        .{
            .annotations = &.{
                cron,
                test_phase(.translate, "purge", "src/purge.ts", 3),
                prefetch,
                handle,
            },
            .said = "error: src/purge.ts:3: .purge " ++ cannot ++ "[route]. " ++ no_request,
        },
        // A [worker] on a cron is reported once, as the cron's.
        .{
            .annotations = &.{
                cron,
                prefetch,
                handle,
                test_phase(.worker, "purge", "src/purge.ts", 12),
            },
            .said = "error: src/purge.ts:12: .purge " ++ cannot ++ "[worker]. " ++ no_request,
        },
        .{
            .annotations = &.{ cron, prefetch, test_skipped("purge", "src/purge.ts", 9) },
            .said = "error: src/purge.ts:9: [handle] .purge has no function under it: a " ++
                "cron's [handle] is what the cron does, so it cannot be skipped\n",
        },
    });
}
