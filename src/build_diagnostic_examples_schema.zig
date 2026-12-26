//! The examples of the kinds of a project's tables
//! (`build_diagnostic_schema.zig`), for `build_diagnostic_examples.zig`.
//! `annotation_migrations_test.zig` builds a project with each mistake,
//! by the build itself: an example is never only words.

const examples = @import("build_diagnostic_examples.zig");
const diagnostic = @import("build_diagnostic.zig");

const Example = examples.Example;

const schema = "schema.sql";
const items = "CREATE TABLE items (\n  id TEXT PRIMARY KEY,\n  name TEXT NOT NULL";
const second = "migrations/0002_add_weight.sql";

pub fn example(kind: diagnostic.Kind) ?Example {
    return switch (kind) {
        .schema_not_migrated => .{
            .path = schema,
            .source = items ++ ",\n  weight INTEGER NOT NULL DEFAULT 0\n);\n",
            .at = "weight",
            .name = "items.weight",
            .help_code = "-- migrations/0002_add_items_weight.sql\n" ++
                "ALTER TABLE items ADD COLUMN weight INTEGER NOT NULL DEFAULT 0;",
        },
        .migration_not_in_schema => .{
            .path = second,
            .source = "ALTER TABLE items ADD COLUMN weight INTEGER NOT NULL DEFAULT 0;\n",
            .at = "weight",
            .name = "items.weight",
        },
        .schema_object_differs => .{
            .path = schema,
            .source = "CREATE TABLE items (\n  id TEXT PRIMARY KEY,\n" ++
                "  name TEXT NOT NULL CHECK (name != '')\n);\n",
            .at = "CHECK",
            .name = "`CHECK` here, `)` after the migrations",
            .help_code = "`items` as the migrations leave it, last changed by " ++
                "0001_initial.sql:\n" ++ items ++ "\n)\n^",
        },
        .schema_rows_differ => .{
            .path = schema,
            .source = "CREATE TABLE plans (name TEXT PRIMARY KEY, seats INTEGER);\n" ++
                "INSERT INTO plans VALUES ('free', 3);\n",
            .at = "plans",
            .name = "plans",
            .help_code = "schema.sql makes:     name = 'free', seats = 3\n" ++
                "the migrations make: name = 'free', seats = 2",
        },
        .schema_row_from_clock => .{
            .path = schema,
            .source = "CREATE TABLE plans (name TEXT, since TEXT);\n" ++
                "INSERT INTO plans VALUES ('free', CURRENT_TIMESTAMP);\n",
            .at = "plans",
            .name = "plans",
        },
        .schema_default_changes => .{
            .path = schema,
            .source = "CREATE TABLE plans (\n  name TEXT PRIMARY KEY,\n" ++
                "  since TEXT DEFAULT CURRENT_TIMESTAMP\n);\n",
            .at = "since",
            .name = "the default of `plans.since` reads the clock",
        },
        .schema_missing => .{ .path = schema, .source = "", .at = "" },
        .migrations_missing => .{ .path = "migrations", .source = "", .at = "" },
        .migration_name => .{ .path = "migrations/add_weight.sql", .source = "", .at = "" },
        .migration_number_twice => .{
            .path = second,
            .source = "",
            .at = "",
            .name = "0002_add_color.sql",
        },
        .migration_number_missing => .{
            .path = "migrations/0003_add_weight.sql",
            .source = "",
            .at = "",
            .name = "0002",
        },
        .migration_empty => .{ .path = second, .source = "", .at = "" },
        .migration_refused_sql => .{
            .path = second,
            .source = "BEGIN;\nALTER TABLE items ADD COLUMN weight INTEGER;\nCOMMIT;\n",
            .at = "BEGIN",
            .name = "not authorized",
        },
        .migration_needs_empty_table => .{
            .path = second,
            .source = "ALTER TABLE items ADD COLUMN weight INTEGER NOT NULL;\n",
            .at = "ALTER TABLE items ADD COLUMN weight INTEGER NOT NULL",
            .name = "Cannot add a NOT NULL column with default value NULL",
        },
        .migration_failed => .{
            .path = second,
            .source = "ALTER TABLE itens ADD COLUMN weight INTEGER;\n",
            .at = "ALTER TABLE itens ADD COLUMN weight INTEGER",
            .name = "no such table: itens",
        },
        .foreign_key_no_parent => .{
            .path = schema,
            .source = "CREATE TABLE lines (\n  item_id TEXT REFERENCES itens (id)\n);\n",
            .at = "itens",
            .name = "itens",
        },
        .foreign_key_deferred => .{
            .path = schema,
            .source = items ++ "\n);\nCREATE TABLE lines (\n" ++
                "  item_id TEXT REFERENCES items (id) DEFERRABLE INITIALLY DEFERRED\n);\n",
            .at = "DEFERRABLE INITIALLY DEFERRED",
        },
        .schema_file_too_large => .{ .path = second, .source = "", .at = "" },
        .migrations_too_large => .{
            .path = "migrations/0009_load_cities.sql",
            .source = "",
            .at = "",
        },
        .migrations_too_many => .{ .path = "migrations", .source = "", .at = "" },
        .migrations_not_directory => .{
            .path = "migrations",
            .source = "",
            .at = "",
            .name = "NotDir",
        },
        .schema_file_unreadable => .{
            .path = second,
            .source = "",
            .at = "",
            .name = "AccessDenied",
        },
        else => null,
    };
}
