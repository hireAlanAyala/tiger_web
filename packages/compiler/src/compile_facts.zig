//! What the build knows of a project, as facts: each is one thing a
//! language's reader saw in one source file, with its place. A fact never
//! says whether the thing is allowed: a rule does, and the generated files
//! are written from facts. One file's facts come from that file's bytes
//! alone, so they can be kept under its path and its text's hash.
//!
//! Four forms hold the same facts, and no other function makes or reads
//! any of them:
//!
//! - in memory, `File.facts`;
//! - as the rows of the table `facts`, `facts_of_rows`;
//! - as JSON, `json_write` and `json_read`: a list of facts, each a list
//!   in the order of the columns of the table `facts`, its place in the
//!   file first;
//! - as a hash, `File.hash`, to compare two readings of one text.
//!
//! What `how`, `flags`, `number`, `name` and `text` mean is another thing
//! for each kind, so they are read and written through the kind's two
//! functions (`query_of`, `query_fact`) and nowhere else. `zig build tidy`
//! refuses `how` and `flags` read in any other file.
//!
//! Only `std` is imported, and no string here holds markup: the file is a
//! helper of the compiler's own actions, which are given no more, and the
//! scanner takes the same file as a module (`compile_add` in
//! build.zig).

const std = @import("std");
const assert = std.debug.assert;

/// Raised when the layout or the meaning of a field changes: facts of
/// another format are never read (`made_by`).
pub const format: u16 = 1;

/// The source of the readers, as `readers_digest_of` in
/// `src/compile_facts_test.zig` hashes it. That test fails with the value
/// to write here when one of the files changed: facts that an older reader
/// made are then read again and not taken for this one's.
pub const readers_digest: u64 = 0xd0ed52230613b19f;

/// Which Kissly read a file: kept with its facts, and facts of another are
/// never used. 63 bits, because SQLite's whole numbers are signed.
pub fn made_by() u64 {
    var bytes: [10]u8 = undefined;
    std.mem.writeInt(u16, bytes[0..2], format, .little);
    std.mem.writeInt(u64, bytes[2..10], readers_digest, .little);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&bytes, &digest, .{});
    const made = std.mem.readInt(u64, digest[0..8], .big) >> 1;
    assert(made <= std.math.maxInt(i64));
    return made;
}

/// The numbers of this enum, and of each kind's `how` below, are in the
/// rows of a database and in the hashes of facts: one is never changed,
/// and never given to another meaning. The test "numbers" holds them.
pub const Kind = enum(u8) {
    // What the code holds.
    annotation = 1,
    directive = 2,
    function = 3,
    call = 4,
    query = 5,
    parameter = 6,
    status = 7,
    key = 8,
    import = 9,
    use = 10,
    declared = 11,
    route_value = 12,
    asked = 13,
    // Of no file: which number an action has (`operations.json`). Nothing of
    // it is in a file's facts.
    numbered = 14,
    // Worked out from the facts above. Of the same file:
    mutation = 34,
    // Of the project, for they follow an action's route, which may be in
    // another file (`facts_own`).
    plan = 32,
    server_parameter = 33,
    // Of schema.sql and migrations/.
    table = 64,
    column = 65,
    constraint = 66,
    index = 67,
    migration = 68,
};

pub const Lifecycle = enum(u8) {
    none = 0,
    route = 1,
    prefetch = 2,
    handle = 3,
    render = 4,
    worker = 5,
    cron = 6,
};

pub const Language = enum(u8) { typescript = 1, zig = 2, rust = 3, sql = 4 };

/// `Fact.under` of a fact that is under no other.
pub const none: u32 = std.math.maxInt(u32);

pub const Fact = struct {
    kind: Kind,
    lifecycle: Lifecycle,
    /// One small choice of the kind (`HowType`), or 0 for a kind with none.
    how: u8,
    /// Yes-or-no answers of the kind (`FlagsType`).
    flags: u8,
    /// The place in the file's list of the fact this one is under, which
    /// is before it, or `none`.
    under: u32,
    /// Where it is in the file's bytes, and its line, from 1. A fact whose
    /// own place its reader does not know has that of the one it is under.
    start: u32,
    end: u32,
    line: u32,
    number: i64,
    /// The action's name, or empty: of a helper, an import, a table.
    action: []const u8,
    name: []const u8,
    text: []const u8,
};

pub const File = struct {
    path: []const u8,
    language: Language,
    bytes: u32,
    /// SHA-256 of the text, its first 16 bytes.
    text_hash: u128,
    /// The Kissly that read it (`made_by`).
    made_by: u64,
    /// In the order read: what `Fact.under` counts in.
    facts: []const Fact,

    /// The hash of the facts, whoever made them: SHA-256, its first 16
    /// bytes, over every field of every fact in order, each number in its
    /// own width (little-endian) and each text after its length (u32).
    pub fn hash(file: *const File) u128 {
        return facts_hash(file.facts);
    }
};

/// The hash of a reading's facts (`File.hash`).
pub fn facts_hash(facts: []const Fact) u128 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    part_hash(&hasher, &.{ .first = 0, .facts = facts });
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.mem.readInt(u128, digest[0..16], .big);
}

/// Some of a file's facts, one after the other: whole trees of them, each a
/// fact under none and all that is under it (`parts_cut`).
pub const Part = struct {
    /// The place of its first fact among the file's.
    first: u32,
    /// `Fact.under` counts from `first` here, and never points before it.
    facts: []const Fact,
};

/// Go on with the hash of a file's facts (`File.hash`) over those of its next
/// part. Each is hashed as it is in the file: where it is cut, no hash says.
pub fn part_hash(hasher: *std.crypto.hash.sha2.Sha256, part: *const Part) void {
    for (part.facts) |*fact| {
        inline for (@typeInfo(Fact).@"struct".fields) |field| {
            const value = @field(fact, field.name);
            if (comptime std.mem.eql(u8, field.name, "under")) {
                hash_number(hasher, u32, under_of_file(part.first, value));
            } else switch (@typeInfo(field.type)) {
                .@"enum" => hash_number(hasher, u8, @intFromEnum(value)),
                .int => hash_number(hasher, field.type, value),
                .pointer => {
                    hash_number(hasher, u32, @intCast(value.len));
                    hasher.update(value);
                },
                else => comptime unreachable,
            }
        }
    }
}

fn under_of_file(first: u32, under: u32) u32 {
    if (under == none) return none;
    assert(under < none - first);
    return first + under;
}

/// What holds of the files of every project, held to where one is made and
/// where one is read.
pub fn files_check(files: []const File) void {
    for (files, 0..) |*file, index| {
        // In the order of their paths, so that equal projects are equal, and
        // no path is there twice: one of two readings would be lost.
        if (index > 0) assert(std.mem.lessThan(u8, files[index - 1].path, file.path));
        // One Kissly read them all, which is this one: facts of another are
        // never used.
        assert(file.made_by == made_by());
        // A fact is of a place in its file.
        for (file.facts) |*fact| assert(fact.end <= file.bytes);
        // A reader leaves a tree for good, so a file can be cut before any
        // (`parts_cut`). A plan is under what the file asks, trees before it.
        const own = for (file.facts, 0..) |*fact, seq| {
            if (fact.kind == .plan) break seq;
        } else file.facts.len;
        assert(trees_whole(file.facts[0..own]));
    }
}

/// Whether each fact is in the tree that was begun last: one under none, and
/// all that is under it, with no other tree between.
pub fn trees_whole(list: []const Fact) bool {
    var tree: ?usize = null;
    for (list, 0..) |*fact, seq| {
        if (fact.under == none) {
            tree = seq;
        } else if (fact.under < (tree orelse return false)) return false;
    }
    return true;
}

fn hash_number(hasher: *std.crypto.hash.sha2.Sha256, comptime T: type, value: T) void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    hasher.update(&bytes);
}

/// An action's number, from operations.json.
pub const Numbered = struct { name: []const u8, value: u16 };

pub fn numbered_of(fact: *const Fact) Numbered {
    assert(fact.kind == .numbered);
    return .{ .name = fact.name, .value = @intCast(fact.number) };
}

pub fn numbered_fact(place: Place, numbered: Numbered) Fact {
    return fact_make(.numbered, place, {}, {}, .{
        .name = numbered.name,
        .number = numbered.value,
    });
}

/// The place of a fact that is of no text: an action's number.
pub const place_none: Place = .{
    .lifecycle = .none,
    .start = 0,
    .end = 0,
    .line = 1,
    .action = "",
};

/// What of the project is in no source file and decides an output.
pub const Options = struct {
    /// `body_max` of `.framework`, in bytes. Null: the framework's own.
    body_max: ?u32,
    /// Where the project's Zig actions run.
    zig: enum { server, process },
    /// A build for `kissly dev`.
    development: bool,
};

/// The whole project, as rules and emitters are given it.
pub const Project = struct {
    /// Sorted by path, no path twice.
    files: []const File,
    registry: []const Numbered,
    options: Options,
};

// =====================================================================
// Each kind
// =====================================================================

/// What every fact has, whatever its kind.
pub const Place = struct {
    lifecycle: Lifecycle = .none,
    under: u32 = none,
    start: u32,
    end: u32,
    line: u32,
    action: []const u8 = "",
};

/// `// [handle] .name`, at its text.
pub const Annotation = struct {
    binds: Binds,
    /// A comment under it was refused.
    comment_refused: bool,
    /// The function's name; empty when it binds none.
    function: []const u8,

    pub const Binds = enum(u8) {
        function = 1,
        /// A cron's, which annotates no function of its own.
        none = 2,
        /// A handle with no function: nothing to write.
        skipped = 3,
        refused = 4,
    };
    const Flags = packed struct(u8) { comment_refused: bool, unused: u7 = 0 };
};

pub fn annotation_of(fact: *const Fact) Annotation {
    const flags = flags_of(.annotation, fact);
    return .{
        .binds = how_of(.annotation, fact),
        .comment_refused = flags.comment_refused,
        .function = fact.name,
    };
}

pub fn annotation_fact(place: Place, annotation: Annotation) Fact {
    return fact_make(.annotation, place, annotation.binds, .{
        .comment_refused = annotation.comment_refused,
    }, .{ .name = annotation.function });
}

/// A comment under an annotation that says something of it: under the
/// annotation's fact.
pub const Directive = struct {
    what: What,
    /// `// match`: the method. `// query` and `// failed`: the name given.
    /// A parameter's hint: the body's field.
    name: []const u8 = "",
    /// `// match`: the pattern. A parameter's hint: the field's own field.
    text: []const u8 = "",
    /// `// timeout` and `// every`.
    duration_ms: u32 = 0,

    pub const What = enum(u8) {
        match = 1,
        query = 2,
        timeout = 3,
        failed = 4,
        every = 5,
        live = 6,
        parameter_hint = 7,
    };
};

pub fn directive_of(fact: *const Fact) Directive {
    return .{
        .what = how_of(.directive, fact),
        .name = fact.name,
        .text = fact.text,
        .duration_ms = @intCast(fact.number),
    };
}

pub fn directive_fact(place: Place, directive: Directive) Fact {
    return fact_make(.directive, place, directive.what, {}, .{
        .name = directive.name,
        .text = directive.text,
        .number = directive.duration_ms,
    });
}

/// A function, bound or a helper, from its header's first byte to its
/// body's last.
pub const Function = struct {
    name: []const u8,
    /// Where its body begins: past the `{` of a block.
    body_start: u32,
    exported: bool,
    asynchronous: bool,
    /// Its body is an arrow's expression, and no block: what is before
    /// `body_start` is then all its header, with no `{` between.
    expression: bool,

    const Flags = packed struct(u8) {
        exported: bool,
        asynchronous: bool,
        expression: bool,
        unused: u5 = 0,
    };
};

pub fn function_of(fact: *const Fact) Function {
    const flags = flags_of(.function, fact);
    return .{
        .name = fact.name,
        .body_start = @intCast(fact.number),
        .exported = flags.exported,
        .asynchronous = flags.asynchronous,
        .expression = flags.expression,
    };
}

pub fn function_fact(place: Place, function: Function) Fact {
    return fact_make(.function, place, {}, .{
        .exported = function.exported,
        .asynchronous = function.asynchronous,
        .expression = function.expression,
    }, .{
        .name = function.name,
        .number = function.body_start,
    });
}

/// A call of one of Kissly's names, at the name.
pub const Call = struct {
    what: What,
    /// The worker or the action named, or empty.
    name: []const u8 = "",

    pub const What = enum(u8) {
        worker = 1,
        action = 2,
        page = 3,
        pack = 4,
        unpack = 5,
        assert = 6,
        /// The storage given on to other code.
        database_given = 7,
    };
};

pub fn call_of(fact: *const Fact) Call {
    return .{ .what = how_of(.call, fact), .name = fact.name };
}

pub fn call_fact(place: Place, call: Call) Fact {
    return fact_make(.call, place, call.what, {}, .{ .name = call.name });
}

/// A call that runs SQL, at the argument that gives it, under its function.
pub const Query = struct {
    gives: Gives,
    /// The SQL whole, when it is written out; else empty.
    sql: []const u8,
    /// The SQL's first word, lower case, or empty.
    word: []const u8,
    /// The argument is one string and nothing else.
    plain: bool,
    /// How many values are given for its parameters. Null: they are not
    /// written out in the call.
    values: ?u32,

    pub const Gives = enum(u8) { row = 1, list = 2, write = 3 };
    const Flags = packed struct(u8) { plain: bool, values_written: bool, unused: u6 = 0 };
};

pub fn query_of(fact: *const Fact) Query {
    const flags = flags_of(.query, fact);
    return .{
        .gives = how_of(.query, fact),
        .sql = fact.text,
        .word = fact.name,
        .plain = flags.plain,
        .values = if (flags.values_written) @intCast(fact.number) else null,
    };
}

pub fn query_fact(place: Place, query: Query) Fact {
    return fact_make(.query, place, query.gives, .{
        .plain = query.plain,
        .values_written = query.values != null,
    }, .{
        .name = query.word,
        .text = query.sql,
        .number = query.values orelse 0,
    });
}

/// One value given to a query, as the code names it: under the query. Which
/// of its values it is, is where its fact stands among them (`facts_under`).
pub const Parameter = struct {
    source: Source,
    /// Of another source, 0.
    literal: i64 = 0,
    field: []const u8 = "",
    /// A list's: the field of each of its items.
    subfield: []const u8 = "",

    pub const Source = enum(u8) {
        id = 1,
        body_field = 2,
        literal = 3,
        body_list = 4,
        now = 5,
        visitor = 6,
        user = 7,
        not_followed = 8,
    };
};

pub fn parameter_of(fact: *const Fact) Parameter {
    return .{
        .source = how_of(.parameter, fact),
        .literal = fact.number,
        .field = fact.name,
        .subfield = fact.text,
    };
}

pub fn parameter_fact(place: Place, parameter: Parameter) Fact {
    return fact_make(.parameter, place, parameter.source, {}, .{
        .name = parameter.field,
        .text = parameter.subfield,
        .number = parameter.literal,
    });
}

/// A status a handle returns, or a render answers.
pub const Status = struct { name: []const u8 };

pub fn status_of(fact: *const Fact) Status {
    assert(fact.kind == .status);
    return .{ .name = fact.name };
}

pub fn status_fact(place: Place, status: Status) Fact {
    return fact_make(.status, place, {}, {}, .{ .name = status.name });
}

/// A name that a prefetch returns rows under: under its function. Under a
/// query of a plan it is the same one again, and says where its rows go.
pub const Key = struct {
    name: []const u8,
    /// Its place among the names returned, from 0.
    order: u32,
    gives: Gives,

    pub const Gives = enum(u8) { row = 1, list = 2 };
};

pub fn key_of(fact: *const Fact) Key {
    return .{
        .name = fact.name,
        .order = @intCast(fact.number),
        .gives = how_of(.key, fact),
    };
}

pub fn key_fact(place: Place, key: Key) Fact {
    return fact_make(.key, place, key.gives, {}, .{ .name = key.name, .number = key.order });
}

/// A module imported.
pub const Import = struct {
    from: From,
    /// The name it has in the file.
    name: []const u8,
    module: []const u8,

    pub const From = enum(u8) {
        /// Kissly's own.
        sdk = 1,
        project = 2,
        other = 3,
    };
};

pub fn import_of(fact: *const Fact) Import {
    return .{ .from = how_of(.import, fact), .name = fact.name, .module = fact.text };
}

pub fn import_fact(place: Place, import: Import) Fact {
    return fact_make(.import, place, import.from, {}, .{
        .name = import.name,
        .text = import.module,
    });
}

/// A watched name used in code: a clock, a random source, a primitive as
/// a bare word.
pub const Use = struct { name: []const u8 };

pub fn use_of(fact: *const Fact) Use {
    assert(fact.kind == .use);
    return .{ .name = fact.name };
}

pub fn use_fact(place: Place, use: Use) Fact {
    return fact_make(.use, place, {}, {}, .{ .name = use.name });
}

/// A type the build reads by its name.
pub const Declared = struct {
    what: What,
    name: []const u8,

    pub const What = enum(u8) {
        /// Of a function's first parameter.
        context_type = 1,
        status_enum = 2,
        prefetch_struct = 3,
        /// A field of the data a route gives, with its `route_value` under it.
        data_field = 4,
    };
};

pub fn declared_of(fact: *const Fact) Declared {
    return .{ .what = how_of(.declared, fact), .name = fact.name };
}

pub fn declared_fact(place: Place, declared: Declared) Fact {
    return fact_make(.declared, place, declared.what, {}, .{ .name = declared.name });
}

/// Where a route takes one value it gives from in the request. Under the
/// route's function: the action's id. Under a field of the data it gives:
/// the field's. A route whose data is not followed gives no field.
pub const RouteValue = struct {
    source: Source,
    /// The path's parameter, the body's field or the query's parameter.
    name: []const u8 = "",
    /// What stands for a query parameter that is absent.
    text: []const u8 = "",
    absent: ServerParameter.Absent = .null_value,

    pub const Source = enum(u8) {
        not_followed = 1,
        path_parameter = 2,
        body_field = 3,
        query_parameter = 4,
        /// The action is given no id.
        no_id = 5,
    };
};

pub fn route_value_of(fact: *const Fact) RouteValue {
    return .{
        .source = how_of(.route_value, fact),
        .name = fact.name,
        .text = fact.text,
        .absent = ServerParameter.absent_of(flags_of(.route_value, fact)),
    };
}

pub fn route_value_fact(place: Place, value: RouteValue) Fact {
    return fact_make(.route_value, place, value.source, ServerParameter.flags_for(value.absent), .{
        .name = value.name,
        .text = value.text,
    });
}

/// What each kind of value can say of an absent one: a path's parameter is
/// always there, and a field of the body has no other text in its place.
fn route_value_valid(fact: *const Fact) bool {
    const value = route_value_of(fact);
    const fallback = value.absent == .fallback or value.absent == .fallback_or_empty;
    if (value.text.len > 0 and !fallback) return false;
    return switch (value.source) {
        .not_followed, .no_id => value.name.len == 0 and value.absent == .null_value,
        .path_parameter => value.name.len > 0 and value.absent == .null_value,
        .body_field => value.name.len > 0 and !fallback,
        .query_parameter => value.name.len > 0,
    };
}

/// What a prefetch asks as far as its own file says, whatever its action's
/// route gives: every query it makes, which are under this, or why they
/// could not be read. The plan follows from it and the route.
pub const Asked = enum(u8) {
    queries = 1,
    // As the plans of these names:
    loop = 2,
    sql_built = 3,
    sometimes = 4,
    database_given = 5,
    queries_many = 6,
    parameter = 7,
    returned_object = 8,
};

pub fn asked_of(fact: *const Fact) Asked {
    return how_of(.asked, fact);
}

pub fn asked_fact(place: Place, asked: Asked) Fact {
    return fact_make(.asked, place, asked, {}, .{});
}

/// Whether the server runs an action's prefetch before the handler is
/// asked anything, and if not, why.
pub const Plan = enum(u8) {
    one_trip = 1,
    // Two trips, for what the build could not read:
    loop = 2,
    sql_built = 3,
    sometimes = 4,
    database_given = 5,
    queries_many = 6,
    parameter = 7,
    returned_object = 8,
    route = 9,
    keys = 10,
};

pub fn plan_of(fact: *const Fact) Plan {
    return how_of(.plan, fact);
}

pub fn plan_fact(place: Place, plan: Plan) Fact {
    return fact_make(.plan, place, plan, {}, .{});
}

/// Where the server takes one value of a query from in the request: under
/// the query, and which of its values as a `Parameter` is.
pub const ServerParameter = struct {
    source: Source,
    /// Of another source, 0.
    literal: i64 = 0,
    name: []const u8 = "",
    /// A list's: the field of each of its items. A query parameter's: what
    /// stands for it when it is absent.
    text: []const u8 = "",
    absent: Absent = .null_value,

    pub const Source = enum(u8) {
        path_id = 1,
        path_parameter = 2,
        body_field = 3,
        query_parameter = 4,
        no_id = 5,
        literal = 6,
        body_list = 7,
        now = 8,
        visitor = 9,
        user = 10,
    };

    /// What the query is given when the request has no such value.
    pub const Absent = enum { null_value, empty, fallback, fallback_or_empty };

    /// One at most: none is `null_value`.
    const Flags = packed struct(u8) {
        absent_empty: bool,
        absent_fallback: bool,
        absent_fallback_or_empty: bool,
        unused: u5 = 0,
    };

    fn absent_of(flags: Flags) Absent {
        if (flags.absent_empty) return .empty;
        if (flags.absent_fallback) return .fallback;
        if (flags.absent_fallback_or_empty) return .fallback_or_empty;
        return .null_value;
    }

    fn flags_for(absent: Absent) Flags {
        return .{
            .absent_empty = absent == .empty,
            .absent_fallback = absent == .fallback,
            .absent_fallback_or_empty = absent == .fallback_or_empty,
        };
    }
};

pub fn server_parameter_of(fact: *const Fact) ServerParameter {
    return .{
        .source = how_of(.server_parameter, fact),
        .literal = fact.number,
        .name = fact.name,
        .text = fact.text,
        .absent = ServerParameter.absent_of(flags_of(.server_parameter, fact)),
    };
}

pub fn server_parameter_fact(place: Place, parameter: ServerParameter) Fact {
    const flags = ServerParameter.flags_for(parameter.absent);
    return fact_make(.server_parameter, place, parameter.source, flags, .{
        .name = parameter.name,
        .text = parameter.text,
        .number = parameter.literal,
    });
}

/// Whether an action's handle may write or start a worker.
pub const Mutation = enum(u8) { yes = 1, no = 2, unknown = 3 };

pub fn mutation_of(fact: *const Fact) Mutation {
    return how_of(.mutation, fact);
}

pub fn mutation_fact(place: Place, mutation: Mutation) Fact {
    return fact_make(.mutation, place, mutation, {}, .{});
}

pub const Table = struct { name: []const u8 };

pub fn table_of(fact: *const Fact) Table {
    assert(fact.kind == .table);
    return .{ .name = fact.name };
}

pub fn table_fact(place: Place, table: Table) Fact {
    return fact_make(.table, place, {}, {}, .{ .name = table.name });
}

/// A table's column: under the table.
pub const Column = struct {
    name: []const u8,
    /// Its type as it is declared, or empty.
    declared_type: []const u8,
    not_null: bool,
    primary_key: bool,

    const Flags = packed struct(u8) { not_null: bool, primary_key: bool, unused: u6 = 0 };
};

pub fn column_of(fact: *const Fact) Column {
    const flags = flags_of(.column, fact);
    return .{
        .name = fact.name,
        .declared_type = fact.text,
        .not_null = flags.not_null,
        .primary_key = flags.primary_key,
    };
}

pub fn column_fact(place: Place, column: Column) Fact {
    return fact_make(.column, place, {}, .{
        .not_null = column.not_null,
        .primary_key = column.primary_key,
    }, .{
        .name = column.name,
        .text = column.declared_type,
    });
}

/// A table's constraint, or an index on it, under the table: its name,
/// which may be empty, and what it says.
pub const Constraint = struct { name: []const u8, text: []const u8 };

pub fn constraint_of(fact: *const Fact) Constraint {
    assert(fact.kind == .constraint);
    return .{ .name = fact.name, .text = fact.text };
}

pub fn constraint_fact(place: Place, constraint: Constraint) Fact {
    return fact_make(.constraint, place, {}, {}, .{
        .name = constraint.name,
        .text = constraint.text,
    });
}

pub const Index = struct { name: []const u8, text: []const u8 };

pub fn index_of(fact: *const Fact) Index {
    assert(fact.kind == .index);
    return .{ .name = fact.name, .text = fact.text };
}

pub fn index_fact(place: Place, index: Index) Fact {
    return fact_make(.index, place, {}, {}, .{ .name = index.name, .text = index.text });
}

/// A file of `migrations/`, the whole of it: its name and its number.
pub const Migration = struct { name: []const u8, number: u32 };

pub fn migration_of(fact: *const Fact) Migration {
    assert(fact.kind == .migration);
    return .{ .name = fact.name, .number = @intCast(fact.number) };
}

pub fn migration_fact(place: Place, migration: Migration) Fact {
    return fact_make(.migration, place, {}, {}, .{
        .name = migration.name,
        .number = migration.number,
    });
}

/// The facts that come from the file's own text alone: what may be kept
/// under its path and its text's hash. The rest, from the first plan on,
/// hold for this project only: each plan, and under it what the server runs
/// for it, which is nothing when the route makes it two trips.
///
/// A query is in both: under what its prefetch asks (`Asked`), which its
/// own file says, and again under the plan that has the server run it.
/// Only a Zig prefetch beside the server says what it asks. Of another
/// language's the plan's queries are the only ones.
pub fn facts_own(facts: []const Fact) []const Fact {
    const own = for (facts, 0..) |fact, seq| {
        if (fact.kind == .plan) break seq;
    } else facts.len;
    for (facts[0..own]) |fact| switch (fact.kind) {
        .plan, .server_parameter => unreachable,
        // Of `:operations` alone.
        .numbered => unreachable,
        // By what each is under, all of these are of what the file asks: a
        // query of the project's is under a plan, and comes after it.
        .query => assert(facts[fact.under].kind == .asked),
        .parameter => assert(facts[facts[fact.under].under].kind == .asked),
        else => {},
    };
    for (facts[own..]) |fact| switch (fact.kind) {
        .plan, .query, .parameter, .server_parameter, .key => {},
        else => unreachable,
    };
    return facts[0..own];
}

/// The facts after a file's own, as they are kept: in a reading of their own,
/// so that they are whole trees like any file's. Each plan is under none
/// there, and its number is the place its function has in the file.
pub fn plan_apart(arena: std.mem.Allocator, facts: []const Fact) error{OutOfMemory}![]const Fact {
    const own: u32 = @intCast(facts_own(facts).len);
    const apart = try arena.dupe(Fact, facts[own..]);
    for (apart) |*fact| {
        if (fact.kind == .plan) {
            assert(fact.under < own);
            assert(fact.number == 0);
            fact.number = fact.under;
            fact.under = none;
        } else fact.under -= own;
    }
    assert(trees_whole(apart));
    return apart;
}

/// A file's own facts, and after them those that `plan_apart` kept apart.
/// They come from outside, and may be of no file, or of another than this.
pub fn plan_join(
    arena: std.mem.Allocator,
    own: []const Fact,
    apart: []const Fact,
) ReadError![]const Fact {
    assert(facts_own(own).len == own.len);
    const facts = try std.mem.concat(arena, Fact, &.{ own, apart });
    for (facts[own.len..]) |*fact| {
        switch (fact.kind) {
            .plan => {
                if (fact.under != none) return error.FactsDamaged;
                if (fact.number >= own.len) return error.FactsDamaged;
                fact.under = @intCast(fact.number);
                fact.number = 0;
                if (own[fact.under].kind != .function) return error.FactsDamaged;
            },
            .query, .parameter, .server_parameter, .key => {
                if (fact.under == none) return error.FactsDamaged;
                fact.under += @intCast(own.len);
            },
            else => return error.FactsDamaged,
        }
    }
    return facts;
}

/// The facts of one kind under the fact at `under`, in their order: a
/// query's parameters as they are given to it. A fact is after the one it
/// is under.
pub fn facts_under(facts: []const Fact, kind: Kind, under: u32) UnderIterator {
    assert(under < facts.len);
    return .{ .facts = facts, .kind = kind, .under = under, .at = under + 1 };
}

pub const UnderIterator = struct {
    facts: []const Fact,
    kind: Kind,
    under: u32,
    /// Past the fact last given.
    at: u32,

    /// The place of the fact last given.
    pub fn seq(iterator: *const UnderIterator) u32 {
        assert(iterator.at > iterator.under + 1);
        return iterator.at - 1;
    }

    pub fn next(iterator: *UnderIterator) ?*const Fact {
        while (iterator.at < iterator.facts.len) {
            const fact = &iterator.facts[iterator.at];
            iterator.at += 1;
            if (fact.kind == iterator.kind and fact.under == iterator.under) return fact;
        }
        return null;
    }
};

/// The choice `Fact.how` holds for a kind; void for a kind with none.
pub fn HowType(comptime kind: Kind) type {
    return switch (kind) {
        .annotation => Annotation.Binds,
        .directive => Directive.What,
        .call => Call.What,
        .query => Query.Gives,
        .parameter => Parameter.Source,
        .key => Key.Gives,
        .import => Import.From,
        .declared => Declared.What,
        .route_value => RouteValue.Source,
        .asked => Asked,
        .plan => Plan,
        .server_parameter => ServerParameter.Source,
        .mutation => Mutation,
        .function, .status, .use => void,
        .table, .column, .constraint, .index, .migration, .numbered => void,
    };
}

/// The answers `Fact.flags` holds for a kind, a bit each; void for none.
fn FlagsType(comptime kind: Kind) type {
    return switch (kind) {
        .annotation => Annotation.Flags,
        .function => Function.Flags,
        .query => Query.Flags,
        .server_parameter, .route_value => ServerParameter.Flags,
        .column => Column.Flags,
        .directive, .call, .parameter, .status, .key => void,
        .import, .use, .declared => void,
        .asked, .plan, .mutation, .table, .constraint, .index, .migration, .numbered => void,
    };
}

comptime {
    // The compiler refuses a number given twice in one enum. These hold
    // what it does not: 0 is a kind with no choice (`fact_valid`), and a
    // byte has a value left for none of them to be taken by mistake.
    for (std.enums.values(Kind)) |kind| {
        const How = HowType(kind);
        if (How == void) continue;
        assert(@typeInfo(How).@"enum".is_exhaustive);
        for (std.enums.values(How)) |how| assert(@intFromEnum(how) > 0);
        for (std.enums.values(How)) |how| assert(@intFromEnum(how) < std.math.maxInt(u8));
    }
    for (std.enums.values(Kind)) |kind| assert(@intFromEnum(kind) > 0);
}

fn how_of(comptime kind: Kind, fact: *const Fact) HowType(kind) {
    assert(fact.kind == kind);
    return std.meta.intToEnum(HowType(kind), fact.how) catch unreachable; // `fact_valid`.
}

fn flags_of(comptime kind: Kind, fact: *const Fact) FlagsType(kind) {
    assert(fact.kind == kind);
    const flags: FlagsType(kind) = @bitCast(fact.flags);
    assert(flags.unused == 0);
    return flags;
}

/// A fact of `kind`, from its place and what the kind gives each field.
fn fact_make(
    comptime kind: Kind,
    place: Place,
    how: HowType(kind),
    flags: FlagsType(kind),
    given: struct { number: i64 = 0, name: []const u8 = "", text: []const u8 = "" },
) Fact {
    const fact: Fact = .{
        .kind = kind,
        .lifecycle = place.lifecycle,
        .how = if (HowType(kind) == void) 0 else @intFromEnum(how),
        .flags = if (FlagsType(kind) == void) 0 else @bitCast(flags),
        .under = place.under,
        .start = place.start,
        .end = place.end,
        .line = place.line,
        .number = given.number,
        .action = place.action,
        .name = given.name,
        .text = given.text,
    };
    if (!fact_valid(&fact)) unreachable; // Its reader's mistake.
    return fact;
}

/// Whether `fact` is one a reader could have made, which is what each
/// kind's function counts on: held to where a fact is made, before it is
/// written, and after it is read. Where it is in its file's list is held to
/// there too (`under_valid`).
fn fact_valid(fact: *const Fact) bool {
    if (fact.start > fact.end) return false;
    if (fact.line == 0) return false;
    switch (fact.kind) {
        inline else => |kind| {
            const How = HowType(kind);
            if (How == void) {
                if (fact.how != 0) return false;
            } else {
                _ = std.meta.intToEnum(How, fact.how) catch return false;
            }
            const Flags = FlagsType(kind);
            if (Flags == void) {
                if (fact.flags != 0) return false;
            } else {
                const flags: Flags = @bitCast(fact.flags);
                if (flags.unused != 0) return false;
            }
        },
    }
    if (!number_valid(fact)) return false;
    if (fact.under == none and !under_allows(fact.kind, null)) return false;
    const named = fact.name.len > 0;
    return switch (fact.kind) {
        .annotation => fact.action.len > 0 and
            named == (how_of(.annotation, fact) == .function),
        // One way at most of saying what stands for an absent value.
        .server_parameter => @popCount(fact.flags) <= 1,
        .route_value => @popCount(fact.flags) <= 1 and route_value_valid(fact),
        .function => named and fact.start < fact.number and fact.number <= fact.end,
        .call => switch (how_of(.call, fact)) {
            .worker, .action => named,
            .page, .pack, .unpack, .assert, .database_given => true,
        },
        .directive, .query, .parameter, .constraint, .index => true,
        .status, .key, .use, .declared, .table, .column, .migration => named,
        .numbered => named and fact.number <= std.math.maxInt(u16),
        .import => fact.text.len > 0,
        .asked, .plan, .mutation => fact.action.len > 0,
    };
}

/// A literal is any whole number, and another parameter has none; every
/// other number counts something.
fn number_valid(fact: *const Fact) bool {
    const literal = switch (fact.kind) {
        .parameter => how_of(.parameter, fact) == .literal,
        .server_parameter => how_of(.server_parameter, fact) == .literal,
        else => null,
    };
    if (literal) |is_literal| return is_literal or fact.number == 0;
    return fact.number >= 0 and fact.number <= std.math.maxInt(u32);
}

/// Whether a fact of `kind` may be under one of `under`, or, for null,
/// under none. A parameter is a query's and a column a table's: under
/// another, it would be read as no one's, or as what it is not.
pub fn under_allows(kind: Kind, under: ?Kind) bool {
    const over = under orelse return switch (kind) {
        .annotation, .function, .import, .use, .declared, .table, .migration => true,
        .numbered => true,
        // In a reading of its own, apart from its file's (`plan_apart`).
        .plan => true,
        // No reader gives a call outside a function.
        .call, .query => false,
        .directive, .parameter, .status, .key, .mutation => false,
        .server_parameter, .column, .constraint, .index => false,
        .route_value, .asked => false,
    };
    return switch (kind) {
        .annotation, .import, .table, .migration, .numbered => false,
        .directive, .mutation => over == .annotation,
        // Of a [handle] with no function, which has one status.
        .status => over == .annotation or over == .function,
        .function => over == .annotation,
        .call, .use, .declared, .asked, .plan => over == .function,
        // The id a route gives, or a field of its data.
        .route_value => over == .function or over == .declared,
        // What a prefetch's file says it asks, or what the plan has the
        // server run (`facts_own`).
        .query => over == .asked or over == .plan,
        .key => over == .function or over == .query,
        .parameter, .server_parameter => over == .query,
        .column, .constraint, .index => over == .table,
    };
}

/// Whether the last of `facts` is under one before it, of a kind it may be
/// under, or under none.
fn under_valid(facts: []const Fact) bool {
    const fact = &facts[facts.len - 1];
    if (fact.under == none) return under_allows(fact.kind, null);
    if (fact.under >= facts.len - 1) return false;
    return under_allows(fact.kind, facts[fact.under].kind);
}

// =====================================================================
// As rows
// =====================================================================

/// One fact as the table `facts` holds it, in the order of its columns.
pub const Row = struct {
    version: i64,
    seq: u32,
    kind: u8,
    lifecycle: u8,
    how: u8,
    flags: u8,
    under: ?u32,
    start: u32,
    end: u32,
    line: u32,
    number: i64,
    action: []const u8,
    name: []const u8,
    text: []const u8,
};

/// The facts of one file, of all its rows in order. They were facts when
/// they were written (`save_file`), and no row is ever changed.
pub fn facts_of_rows(arena: std.mem.Allocator, rows: []const Row) error{OutOfMemory}![]const Fact {
    assert(rows.len < none);
    const facts = try arena.alloc(Fact, rows.len);
    for (rows, facts, 0..) |*row, *fact, seq| {
        // One file's, and none left out.
        assert(row.version == rows[0].version);
        assert(row.seq == seq);
        fact.* = .{
            .kind = @enumFromInt(row.kind),
            .lifecycle = @enumFromInt(row.lifecycle),
            .how = row.how,
            .flags = row.flags,
            .under = row.under orelse none,
            .start = row.start,
            .end = row.end,
            .line = row.line,
            .number = row.number,
            .action = row.action,
            .name = row.name,
            .text = row.text,
        };
        assert(fact_valid(fact));
        assert(under_valid(facts[0 .. seq + 1]));
    }
    return facts;
}

// =====================================================================
// As JSON
// =====================================================================

/// The text of a fact is not UTF-8. A source file that is not is refused
/// before it is read, and JSON has no way to hold one.
pub const WriteError = error{TextNotUtf8};

/// Write the file's facts as one list. One fact has one way of being
/// written, so equal facts are equal bytes.
pub fn json_write(file: *const File, writer: anytype) !void {
    assert(file.facts.len < none);
    try writer.writeByte('[');
    for (0..file.facts.len) |seq| {
        if (seq > 0) try writer.writeByte(',');
        try json_fact_write(file.facts[0 .. seq + 1], 0, writer);
    }
    try writer.writeByte(']');
}

/// The file's facts as lists of at most `bytes_max` bytes each, cut
/// between two facts: one value of a write holds no more
/// (`cell_value_max` of the server). At least one list, which is empty for
/// a file with no facts. `FactTooLong`: one fact alone passes it.
pub fn json_lists(
    arena: std.mem.Allocator,
    file: *const File,
    bytes_max: u32,
) (WriteError || error{ OutOfMemory, FactTooLong })![]const []const u8 {
    return part_json_lists(arena, &.{ .first = 0, .facts = file.facts }, bytes_max);
}

/// The same of a part of them, each with its place in the whole file.
pub fn part_json_lists(
    arena: std.mem.Allocator,
    part: *const Part,
    bytes_max: u32,
) (WriteError || error{ OutOfMemory, FactTooLong })![]const []const u8 {
    assert(part.facts.len < none - part.first);
    assert(bytes_max >= 2);
    var lists = std.ArrayList([]const u8).init(arena);
    var list = std.ArrayList(u8).init(arena);
    try list.append('[');
    for (0..part.facts.len) |seq| {
        const before = list.items.len;
        if (before > 1) try list.append(',');
        const fact_start = list.items.len;
        try json_fact_write(part.facts[0 .. seq + 1], part.first, list.writer());
        const fact_size = list.items.len - fact_start;
        // With the brackets round it.
        if (fact_size + 2 > bytes_max) return error.FactTooLong;
        if (list.items.len + 1 <= bytes_max) continue;

        assert(before > 1);
        const next = try arena.dupe(u8, list.items[fact_start..]);
        list.shrinkRetainingCapacity(before);
        try list.append(']');
        assert(list.items.len <= bytes_max);
        try lists.append(try arena.dupe(u8, list.items));
        list.clearRetainingCapacity();
        try list.append('[');
        try list.appendSlice(next);
    }
    try list.append(']');
    assert(list.items.len <= bytes_max);
    // Only a file with no facts has a list with none.
    if (part.facts.len > 0) assert(list.items.len > 2);
    try lists.append(list.items);
    return lists.items;
}

/// A file's facts in parts, each of as many whole trees as are written in
/// `bytes_max`, a comma with each fact. At least one part, which is empty for
/// a file with no facts. `TreeTooLong`: one tree alone passes it.
pub fn parts_cut(
    arena: std.mem.Allocator,
    facts: []const Fact,
    bytes_max: u32,
) (WriteError || error{ OutOfMemory, TreeTooLong })![]const Part {
    assert(facts.len < none);
    assert(trees_whole(facts));
    var parts = std.ArrayList(Part).init(arena);
    var first: u32 = 0;
    var bytes: usize = 0;
    var tree: u32 = 0;
    while (tree < facts.len) {
        assert(facts[tree].under == none);
        var tree_bytes: usize = 0;
        var end = tree;
        while (end < facts.len) : (end += 1) {
            if (end > tree and facts[end].under == none) break;
            var counting = std.io.countingWriter(std.io.null_writer);
            try json_fact_write(facts[0 .. end + 1], 0, counting.writer());
            tree_bytes += counting.bytes_written + 1;
        }
        if (tree_bytes > bytes_max) return error.TreeTooLong;
        if (bytes + tree_bytes > bytes_max) {
            assert(tree > first);
            try parts.append(try part_of(arena, facts, first, tree));
            first = tree;
            bytes = 0;
        }
        bytes += tree_bytes;
        tree = end;
    }
    assert(bytes <= bytes_max);
    try parts.append(try part_of(arena, facts, first, @intCast(facts.len)));
    return parts.items;
}

fn part_of(
    arena: std.mem.Allocator,
    facts: []const Fact,
    first: u32,
    end: u32,
) error{OutOfMemory}!Part {
    const list = try arena.dupe(Fact, facts[first..end]);
    for (list) |*fact| {
        if (fact.under != none) fact.under -= first;
    }
    return .{ .first = first, .facts = list };
}

/// The last of `facts`, which are its part's up to it, and the part begins at
/// `first`: its place in the file and then the columns of the table `facts`,
/// in their order.
fn json_fact_write(facts: []const Fact, first: u32, writer: anytype) !void {
    const fact = &facts[facts.len - 1];
    const seq: u32 = first + @as(u32, @intCast(facts.len - 1));
    if (!fact_valid(fact)) unreachable; // Its reader's mistake.
    if (!under_valid(facts)) unreachable;
    try writer.print("[{d},{d},{d},{d},{d},", .{
        seq,      @intFromEnum(fact.kind), @intFromEnum(fact.lifecycle),
        fact.how, fact.flags,
    });
    if (fact.under == none) {
        try writer.writeAll("null");
    } else {
        try writer.print("{d}", .{under_of_file(first, fact.under)});
    }
    try writer.print(",{d},{d},{d},{d}", .{ fact.start, fact.end, fact.line, fact.number });
    for ([_][]const u8{ fact.action, fact.name, fact.text }) |text| {
        try writer.writeByte(',');
        try json_text_write(text, writer);
    }
    try writer.writeByte(']');
}

fn json_text_write(text: []const u8, writer: anytype) !void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.TextNotUtf8;
    try writer.writeByte('"');
    for (text) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0...8, 11, 12, 14...31 => try writer.print("\\u{x:0>4}", .{byte}),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

pub const ReadError = error{ OutOfMemory, FactsDamaged };

/// The facts of one file, from the lists `json_lists` cut them in, or the
/// one of `json_write`, in order. Only what those write is taken: a text
/// read is a text that would be written again byte for byte. What is
/// returned holds nothing of `lists`.
pub fn json_read(arena: std.mem.Allocator, lists: []const []const u8) ReadError![]const Fact {
    return (try part_json_read(arena, 0, lists)).facts;
}

/// The same of a part that begins at `first`, which `part_json_lists` wrote.
/// None of its facts is under one before the part.
pub fn part_json_read(
    arena: std.mem.Allocator,
    first: u32,
    lists: []const []const u8,
) ReadError!Part {
    assert(first < none);
    if (lists.len == 0) return error.FactsDamaged;
    var facts = std.ArrayList(Fact).init(arena);
    for (lists) |list| {
        const before = facts.items.len;
        try json_list_read(arena, first, &facts, list);
        // Only a file with no facts has a list with none.
        if (facts.items.len == before and lists.len > 1) return error.FactsDamaged;
    }
    return .{ .first = first, .facts = facts.items };
}

fn json_list_read(
    arena: std.mem.Allocator,
    first: u32,
    facts: *std.ArrayList(Fact),
    list: []const u8,
) ReadError!void {
    var reader: JsonReader = .{ .text = list, .at = 0 };
    try reader.expect('[');
    if (!reader.take(']')) while (true) {
        // Ends: each turn takes bytes of the list, or refuses it.
        if (facts.items.len >= none - first) return error.FactsDamaged;
        const seq: u32 = first + @as(u32, @intCast(facts.items.len));
        try facts.append(try reader.fact_read(arena, first, seq));
        if (!under_valid(facts.items)) return error.FactsDamaged;
        if (reader.take(',')) continue;
        try reader.expect(']');
        break;
    };
    if (reader.at != list.len) return error.FactsDamaged;
}

const JsonReader = struct {
    text: []const u8,
    at: usize,

    fn fact_read(
        reader: *JsonReader,
        arena: std.mem.Allocator,
        first: u32,
        seq: u32,
    ) ReadError!Fact {
        try reader.expect('[');
        if (try reader.number(u32) != seq) return error.FactsDamaged;
        try reader.expect(',');
        const kind = std.meta.intToEnum(Kind, try reader.number(u8)) catch
            return error.FactsDamaged;
        try reader.expect(',');
        const lifecycle = std.meta.intToEnum(Lifecycle, try reader.number(u8)) catch
            return error.FactsDamaged;
        try reader.expect(',');
        const how = try reader.number(u8);
        try reader.expect(',');
        const flags = try reader.number(u8);
        try reader.expect(',');
        const under = if (reader.null_take()) none else under: {
            const under = try reader.number(u32);
            if (under == none) return error.FactsDamaged;
            if (under < first) return error.FactsDamaged;
            break :under under - first;
        };
        try reader.expect(',');
        const start = try reader.number(u32);
        try reader.expect(',');
        const end = try reader.number(u32);
        try reader.expect(',');
        const line = try reader.number(u32);
        try reader.expect(',');
        const number_given = try reader.number(i64);
        try reader.expect(',');
        const action = try reader.string(arena);
        try reader.expect(',');
        const name = try reader.string(arena);
        try reader.expect(',');
        const text = try reader.string(arena);
        try reader.expect(']');
        const fact: Fact = .{
            .kind = kind,
            .lifecycle = lifecycle,
            .how = how,
            .flags = flags,
            .under = under,
            .start = start,
            .end = end,
            .line = line,
            .number = number_given,
            .action = action,
            .name = name,
            .text = text,
        };
        if (!fact_valid(&fact)) return error.FactsDamaged;
        return fact;
    }

    fn take(reader: *JsonReader, byte: u8) bool {
        if (reader.at == reader.text.len) return false;
        if (reader.text[reader.at] != byte) return false;
        reader.at += 1;
        return true;
    }

    fn expect(reader: *JsonReader, byte: u8) error{FactsDamaged}!void {
        if (!reader.take(byte)) return error.FactsDamaged;
    }

    fn null_take(reader: *JsonReader) bool {
        const word = "null";
        if (!std.mem.startsWith(u8, reader.text[reader.at..], word)) return false;
        reader.at += word.len;
        return true;
    }

    /// A whole number in the one way it is written: no sign but a minus,
    /// no zero before another digit, no minus before a zero.
    fn number(reader: *JsonReader, comptime T: type) error{FactsDamaged}!T {
        const start = reader.at;
        const minus = reader.take('-');
        const digits_start = reader.at;
        while (reader.at < reader.text.len) : (reader.at += 1) {
            if (!std.ascii.isDigit(reader.text[reader.at])) break;
        }
        const digits = reader.text[digits_start..reader.at];
        if (digits.len == 0) return error.FactsDamaged;
        if (digits[0] == '0' and (digits.len > 1 or minus)) return error.FactsDamaged;
        return std.fmt.parseInt(T, reader.text[start..reader.at], 10) catch
            return error.FactsDamaged;
    }

    fn string(reader: *JsonReader, arena: std.mem.Allocator) ReadError![]const u8 {
        try reader.expect('"');
        var text = std.ArrayList(u8).init(arena);
        while (reader.at < reader.text.len) {
            const byte = reader.text[reader.at];
            reader.at += 1;
            switch (byte) {
                '"' => break,
                '\\' => try text.append(try reader.escape()),
                // Written with a `\`, or not at all.
                0...31 => return error.FactsDamaged,
                else => try text.append(byte),
            }
        } else return error.FactsDamaged;
        if (!std.unicode.utf8ValidateSlice(text.items)) return error.FactsDamaged;
        return text.items;
    }

    /// What follows a `\`, as `json_text_write` writes each.
    fn escape(reader: *JsonReader) error{FactsDamaged}!u8 {
        if (reader.take('"')) return '"';
        if (reader.take('\\')) return '\\';
        if (reader.take('n')) return '\n';
        if (reader.take('r')) return '\r';
        if (reader.take('t')) return '\t';
        try reader.expect('u');
        try reader.expect('0');
        try reader.expect('0');
        if (reader.at + 2 > reader.text.len) return error.FactsDamaged;
        const digits = reader.text[reader.at..][0..2];
        reader.at += digits.len;
        for (digits) |digit| switch (digit) {
            '0'...'9', 'a'...'f' => {},
            else => return error.FactsDamaged,
        };
        const byte = std.fmt.parseInt(u8, digits, 16) catch unreachable;
        return switch (byte) {
            0...8, 11, 12, 14...31 => byte,
            else => error.FactsDamaged,
        };
    }
};
