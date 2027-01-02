//! Why a command is refused, or could not go on: `new`, `build`, `check`,
//! `failures`, `replay`, `trace`, `create`, `backup`, `restore` and
//! `reset`. One list of names, and the one function that prints them. The
//! words are where each is raised. What the build says of a line of the
//! project's source is `build_diagnostic.zig`'s, and what `check` says of
//! a test's is `check_refusal.zig`'s. The shape: `stdx.error_shape`.

const std = @import("std");
const stdx = @import("stdx");
const start_error = @import("dte/start_error.zig");

/// What can be searched for, and never changes its meaning. A name that is
/// a start's too (`start_error.zig`), or the flags' (`stdx.FlagsError`),
/// says the same there.
pub const Name = enum {
    // The command line.
    command_unknown,
    /// A command, or an argument, that is there no more.
    command_gone,
    argument_gone,
    argument_unknown,
    argument_value,
    argument_missing,
    data_unnamed,
    /// Two flags that are given together, or not at all.
    flags_apart,
    language_missing,
    /// A command that does not work yet for a project in this language.

    // The project, and the machine it is built on.
    project_missing,
    project_exists,
    version_missing,
    version_other,
    src_missing,
    src_is_file,
    src_outside,
    actions_missing,
    folder_missing,
    folder_closed,
    folder_unmade,
    folder_unread,
    folder_not_writable,
    folder_shared,
    files_many,
    files_large,
    file_large,
    file_unread,
    file_name,
    annotation_unread,
    plugin_language,
    plugins_application,
    node_missing,
    node_old,
    rust_missing,
    rust_old,
    npm_missing,
    install_failed,
    packages_missing,
    package_unnamed,
    memory_low,
    compiler_download,
    /// A variable of the environment that names no whole path.
    path_relative,
    /// Of our own tests' variables (`product.env_compile_with`).
    compile_with_unknown,
    compile_with_unbuilt,
    wsl_1,
    kernel_old,
    io_uring_off,
    io_uring_blocked,

    // The build's own files, and the server it made.
    registry_unread,
    registry_damaged,
    registry_conflict,
    registry_number_twice,
    registry_locked,
    registry_moved,
    manifest_damaged,
    client_unchecked,
    build_failed,
    server_missing,
    server_stale,
    program_failed,
    restart_failed,

    // `check`.
    tests_missing,
    test_missing,
    test_ending,
    test_twice,
    list_twice,
    test_damaged,
    check_failed,
    random_failed,
    units_failed,
    pages_uninstalled,
    pages_fault,
    keep_one_test,
    keep_name,
    keep_number,
    keep_unmigrated,
    keep_exists,
    keep_worker,
    keep_large,
    keep_empty,
    keep_failed,

    // `repl`.
    repl_terminal,
    repl_start,
    repl_large,
    repl_page,
    repl_failed,
    worker_unasked,
    worker_end_shape,

    // `failures` and `replay`.
    record_twice,
    record_missing,
    record_unread,
    record_unknown,
    record_is_folder,
    record_is_database,
    record_format,
    record_empty,
    record_damaged,
    reference_missing,
    reference_invalid,
    reference_unknown,
    reference_ambiguous,
    call_unknown,
    call_unnamed,
    call_unreplayable,
    export_twice,
    export_exists,
    export_folder,
    export_failed,
    text_alone,
    text_refused,
    texts_missing,
    folder_large,
    all_alone,
    nothing_replayed,
    handlers_unnamed,
    handlers_unstarted,
    handlers_late,
    handlers_ended,
    handlers_stale,

    // `trace`.
    trace_name,
    trace_or_file,
    trace_incomplete,
    trace_unread,
    trace_unmade,
    trace_running,
    server_unreachable,
    server_ended,

    // `benchmark`: the framework's own (`benchmark_driver.zig`), then a
    // project's (`benchmark_command.zig`).
    server_not_development,
    benchmark_program_missing,
    benchmark_commit_unknown,
    benchmark_rows_unreadable,
    benchmark_earlier_build,
    benchmark_program_failed,
    benchmark_trial_ran,

    // `create`, `backup`, `restore` and `reset`.
    disk_full,
    create_running,
    create_failed,
    backup_exists,
    backup_among_data,
    backup_failed,
    backup_unread,
    backup_closed,
    backup_is_folder,
    backup_not_site,
    /// `restore` was not told whether the database is the site or a trial.
    restore_as_missing,
    restore_stopped,
    reset_stopped,
    data_of_site,
    data_unmarked,
    data_unsure,
    database_missing,
    database_link,
    database_linked,
    database_damaged,
    database_newer,
    database_unrecorded,
    database_not_created,
    not_a_database,

    /// What no command expects: a fault of ours.
    command_failed,
};

/// Set by `kissly benchmark`, which stops at a Ctrl-C by itself. The
/// terminal sends it to every process the command started too: a
/// compiler or a `node` that it ended is then no error, and no wrong one
/// is said (`node could not be run`). Null: every error is written.
pub var stop: ?*const std.atomic.Value(bool) = null;

/// One error, whole. `format` is everything after `error[name]: `.
pub fn write(
    writer: anytype,
    comptime name: Name,
    comptime format: []const u8,
    args: anytype,
) !void {
    comptime stdx.error_shape.check(format);
    if (stop) |flag| {
        if (flag.load(.acquire)) return;
    }
    try writer.print("error[" ++ @tagName(name) ++ "]: " ++ format, args);
}

/// The names that are in this list and in a start's: the same mistake,
/// found by a command and by a start.
const shared = [_]Name{
    .argument_value,      .project_missing,      .folder_missing,   .folder_closed,
    .node_missing,        .node_old,             .packages_missing, .handlers_late,
    .disk_full,           .restore_stopped,      .reset_stopped,    .database_missing,
    .database_link,       .database_linked,      .database_damaged, .database_newer,
    .database_unrecorded, .database_not_created, .not_a_database,   .handlers_stale,
};

test "command error: nothing is written once a benchmark is stopped" {
    var buffer: [128]u8 = undefined;
    var said = std.io.fixedBufferStream(&buffer);
    var flag = std.atomic.Value(bool).init(false);
    stop = &flag;
    defer stop = null;

    try write(said.writer(), .node_missing, "no node\n  = help: {s}\n", .{"install it"});
    const whole = "error[node_missing]: no node\n  = help: install it\n";
    try std.testing.expectEqualStrings(whole, said.getWritten());
    flag.store(true, .release);
    try write(said.writer(), .node_missing, "no node\n  = help: {s}\n", .{"install it"});
    try std.testing.expectEqualStrings(whole, said.getWritten());
}

test "command error: a name that a start has too is one of those that mean the same" {
    for (std.enums.values(Name)) |name| {
        const both = std.meta.stringToEnum(start_error.Name, @tagName(name)) != null;
        errdefer std.debug.print("{s} is in both lists\n", .{@tagName(name)});
        try std.testing.expectEqual(both, std.mem.indexOfScalar(Name, &shared, name) != null);
    }
}
