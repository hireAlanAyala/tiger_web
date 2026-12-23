const std = @import("std");
const assert = std.debug.assert;

/// Where the project compiled into this binary finds the framework
/// (it imports this file as `host`).
pub const tiger_web = @import("tiger_web.zig");
const stdx = @import("stdx");
pub const build_options = @import("build_options");
const IO = @import("framework/io.zig").IO;
const App = @import("app.zig");
// Resolve Handlers (needs IO for sidecar), then construct SM.
// SM is handler-agnostic — pure framework services.
const StateMachine = App.StateMachineWithType(App.Storage);
const ServerType = @import("framework/server.zig").ServerType;
const Time = @import("framework/time.zig").Time;
const TimeOS = @import("framework/time.zig").TimeOS;
const Trace = @import("trace.zig");
const TraceWriter = @import("framework/trace_writer.zig").TraceWriter;
const auth = @import("framework/auth.zig");
const constants = @import("framework/constants.zig");
const failure_record = @import("framework/failure_record.zig");
const failure_page = @import("framework/failure_page.zig");
const protocol = @import("framework/protocol.zig");
const call_text = @import("call_text.zig");
/// A CALL as text for this build's operations (`failures --export=*.json`,
/// `replay *.json`).
const CallText = call_text.CallTextType(call_text.ProjectType(App));

const Server = ServerType(App, IO, App.Storage);
const supervisor = @import("framework/supervisor.zig");
const Supervisor = supervisor.SupervisorType(supervisor.OS);
const admin = @import("framework/admin.zig");
const marks = @import("framework/marks.zig");
const log = marks.wrap_log(std.log.scoped(.main));

/// Tick interval in nanoseconds (10ms).
const tick_ns: u64 = constants.tick_ms * std.time.ns_per_ms;

/// Runtime log level — compile at .debug so nothing is stripped,
/// filter at runtime. Same pattern as TigerBeetle's main.zig.
pub var log_level_runtime: std.log.Level = .info;

pub fn log_runtime(
    comptime message_level: std.log.Level,
    comptime scope: @Type(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@intFromEnum(message_level) <= @intFromEnum(log_level_runtime)) {
        std.log.defaultLog(message_level, scope, format, args);
    }
}

pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = log_runtime,
};

/// One GPA for all init-time allocations. TB pattern: GPA at startup,
/// no allocations after init. page_allocator wastes 4KB per small alloc.
var gpa: std.heap.GeneralPurposeAllocator(.{}) = .{};

pub fn main() !void {
    var args = std.process.args();
    const cmd = stdx.flags(&args, Command);
    switch (cmd) {
        .start => |cli| cmd_start(cli, &args),
        .trace => |cli| cmd_trace(cli),
        .schema => |cli| cmd_schema(cli),
        .failures => |cli| cmd_failures(cli),
        .replay => |cli| cmd_replay(cli),
        .benchmark => |cli| cmd_benchmark(cli),
    }
}

fn cmd_benchmark(cli: BenchmarkArgs) void {
    const driver = @import("benchmark_driver.zig");
    driver.run(gpa.allocator(), cli) catch |err| {
        log.err("benchmark failed: {}", .{err});
        std.process.exit(1);
    };
}

pub fn cmd_start(cli: StartArgs, args: *std.process.ArgIterator) void {
    const sidecar_argv = collect_sidecar_argv(args);
    server_run(gpa.allocator(), .{
        .port = cli.port,
        .db = cli.db,
        .sidecar = cli.sidecar,
        .sidecar_argv = sidecar_argv,
        .log_debug = cli.log_debug,
        .log_trace = cli.log_trace,
        .log_quiet = cli.log_quiet,
        .trace = cli.trace,
        .trace_max = cli.@"trace-max",
        .failures = cli.failures,
        .failures_inputs = cli.failures_inputs,
        .failures_calls = cli.failures_calls,
        .failures_on_page = cli.failures_on_page,
        .workers = cli.workers,
    }) catch |err| {
        log.err("server failed: {}", .{err});
        std.process.exit(1);
    };
}

/// Server configuration.
/// No process args, no global state, no exit calls.
pub const ServerOptions = struct {
    port: u16 = 3000,
    db: [:0]const u8 = "tiger_web.db",
    sidecar: ?[]const u8 = null,
    sidecar_argv: ?[]const []const u8 = null,
    log_debug: bool = false,
    log_trace: bool = false,
    /// Only warnings and errors are logged.
    log_quiet: bool = false,
    trace: bool = false,
    trace_max: ?[]const u8 = null,
    /// Slots of the failure record (`<db>.failures`); 0 keeps none.
    failures: u32 = failure_record.slots_default,
    /// The failure record keeps each failure's CALL and answer.
    failures_inputs: bool = false,
    /// The failure record keeps every CALL answered, with its answer,
    /// not only failures; its inputs too (`failure_record.Options.calls`).
    failures_calls: bool = false,
    /// The failure page shows the failure's record
    /// (`failure_page.write_development`): for development only.
    failures_on_page: bool = false,
    /// Worker processes the supervisor starts (`StartArgs.workers`).
    workers: u8 = constants.worker_processes_default,
};

/// Run the server. Returns errors instead of calling process.exit.
/// Blocks indefinitely in the event loop until the process is killed.
pub fn server_run(allocator: std.mem.Allocator, opts: ServerOptions) !void {
    const secret_key = try validate_config_opts(opts);

    @import("framework/server.zig").batch_profile_init();

    var io = try IO.init();
    defer io.deinit();

    var storage = try App.Storage.init(opts.db);
    defer storage.deinit();

    var sm = StateMachine.init(
        &storage,
        @truncate(std.crypto.random.int(u128)),
        secret_key,
    );

    const listen_addr = std.net.Address.parseIp4("0.0.0.0", opts.port) catch unreachable;
    const listen_fd = try io.open_listener(listen_addr);
    const actual_port = resolve_port(listen_fd, opts.port);

    // The write-ahead log belongs to one database and is kept beside
    // it, under its name: two servers in one directory each have their
    // own, and a database moved or mounted elsewhere takes its log
    // along. (It was one fixed name in the working directory, which
    // every server started there appended to.)
    var wal_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const wal_path = std.fmt.bufPrintZ(&wal_path_buf, "{s}" ++ wal_suffix, .{opts.db}) catch {
        log.err("--db: the path is too long", .{});
        return error.InvalidConfig;
    };

    var pending_index = App.Wal.PendingIndex{};
    const wal_opened = App.Wal.open(
        wal_path,
        &pending_index,
        &storage,
        lineage_new(),
    ) catch |err| {
        log_open_refused(err, wal_path, opts.db);
        return error.InvalidConfig;
    };
    var wal = wal_opened;
    defer wal.deinit();

    // The failure record, beside the log (`failure_record.zig`).
    var failures_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const failures_path = std.fmt.bufPrintZ(
        &failures_path_buf,
        "{s}" ++ failures_suffix,
        .{opts.db},
    ) catch {
        log.err("--db: the path is too long", .{});
        return error.InvalidConfig;
    };
    var failures: ?failure_record.Writer = if (opts.failures == 0) null else blk: {
        break :blk failure_record.Writer.open(failures_path, .{
            .slot_count = opts.failures,
            // A call record is its frames: calls keep inputs.
            .inputs = opts.failures_inputs or opts.failures_calls,
            .calls = opts.failures_calls,
            .registry_checksum = comptime protocol.registry_checksum(App.Operation),
        }) catch |err| switch (err) {
            // Said by `open`; the server runs without a record.
            error.FailuresNoSpace => break :blk null,
            error.FailuresUnusable => return error.InvalidConfig,
        };
    };
    defer if (failures) |*writer| writer.deinit();

    // Failure pages that show their record: what a handler threw goes to
    // the browser. Only when asked for by name; no other flag implies it
    // (`docs/internal/decision-failure-record.md`).
    var failure_development: failure_page.Development =
        if (opts.failures_on_page) failure_page.Development.init(opts.db) else undefined;
    if (opts.failures_on_page) {
        log.info("failure pages show their record (--failures-on-page): for development; " ++
            "a server that users reach must not be started with it", .{});
    }

    var time_real = TimeOS{};

    var tracer = try Trace.Tracer.init(allocator, time_real.time(), .{
        .log_trace = opts.log_trace,
    });

    var server = try Server.init(
        allocator,
        &io,
        &sm,
        &tracer,
        listen_fd,
        time_real.time(),
        &wal,
        pending_index,
    );
    server.wire_connections();
    if (failures) |*writer| server.failures = writer;
    if (opts.failures_on_page) server.failure_development = &failure_development;

    // Sidecar machinery is compiled in unconditionally, but pairing a
    // sidecar process is opt-in at runtime: only when the user passes
    // `--sidecar=<path>` or supplies a `--` argv for the supervisor to
    // spawn. Pure-native deployments leave Server.sidecar_bus_wired
    // false; tick-side SHM operations short-circuit on that flag.
    const sidecar_path: ?[]const u8 = if (opts.sidecar != null or opts.sidecar_argv != null)
        opts.sidecar orelse sidecar_path_default
    else
        null;
    if (sidecar_path) |path| try server.wire_sidecar(allocator, path, actual_port);

    // The system's process calls, which the supervisor and the kills
    // of the sidecars the server gave up on make.
    var os: supervisor.OS = .{};
    if (opts.sidecar_argv) |argv| {
        var env_requests = try sidecar_env_init(allocator, &server, sidecar_path.?, .requests);
        defer env_requests.deinit();

        var env_workers = try sidecar_env_init(allocator, &server, sidecar_path.?, .worker);
        defer env_workers.deinit();

        var sup = try Supervisor.init(
            allocator,
            &os,
            argv,
            &env_requests,
            &env_workers,
            App.sidecar_count,
            worker_processes_count(opts),
        );
        // Before the first child: from then on a stop takes them too.
        stop_signals_install();
        try sup.spawn_all();
        var state = RunState{
            .server = &server,
            .io = &io,
            .time = time_real.time(),
            .os = &os,
            .supervisor = sup,
            .tracer = &tracer,
            .admin = admin.Socket.init(actual_port),
            .startup_trace_writer = null,
        };
        defer state.admin.deinit();

        log_startup_opts(opts, actual_port);
        emit_readiness_signal(actual_port);
        run_loop(&state);
    } else {
        var state = RunState{
            .server = &server,
            .io = &io,
            .time = time_real.time(),
            .os = &os,
            .supervisor = null,
            .tracer = &tracer,
            .admin = admin.Socket.init(actual_port),
            .startup_trace_writer = null,
        };
        defer state.admin.deinit();

        log_startup_opts(opts, actual_port);
        emit_readiness_signal(actual_port);
        run_loop(&state);
    }
}

/// The environment the supervisor starts a sidecar of `role` in: the
/// server's own, plus what tells the sidecar which server it belongs to
/// (`SHM`, `SOCK`) and what it is started for (`TIGERWEB_ROLE`,
/// `supervisor.env_role_put`). The same three names a project's `start`
/// hook is given by `tiger-web dev`.
fn sidecar_env_init(
    allocator: std.mem.Allocator,
    server: *const Server,
    sock: []const u8,
    role: protocol.ProcessRole,
) !std.process.EnvMap {
    assert(sock.len > 0);
    var env = try std.process.getEnvMap(allocator);
    errdefer env.deinit();

    const shm_bus = &server.shm_bus;
    assert(shm_bus.shm_name_len > 0);
    try env.put("SHM", shm_bus.shm_name[0..shm_bus.shm_name_len]);
    try env.put("SOCK", sock);
    try supervisor.env_role_put(&env, role);
    return env;
}

/// How many worker processes the supervisor starts: `--workers`, or none
/// for a project with no worker, whatever the flag says. A worker
/// process runs one run at a time and no request handler, so a project
/// with workers has at least one (`validate_config_opts`).
fn worker_processes_count(opts: ServerOptions) u8 {
    assert(opts.sidecar_argv != null);
    assert(opts.workers <= constants.worker_processes_max);
    if (!App.has_workers) return 0;
    assert(opts.workers >= 1);
    return opts.workers;
}

fn cmd_trace(cli: TraceArgs) void {
    // Parse ":port" target.
    if (cli.target.len < 2 or cli.target[0] != ':') {
        log.err("invalid target '{s}' — expected :port (e.g. :3000)", .{cli.target});
        std.process.exit(1);
    }
    const port = std.fmt.parseInt(u16, cli.target[1..], 10) catch 0;
    if (port == 0) {
        log.err("invalid port in '{s}'", .{cli.target});
        std.process.exit(1);
    }

    // Connect to admin socket.
    var path_buf: admin.PathBuffer = undefined;
    const admin_path = admin.path_format(&path_buf, port);

    const stdout = std.io.getStdOut().writer();
    stdout.print("connecting to server at :{d}...\n", .{port}) catch {};

    // Connect to the admin socket.
    const fd = std.posix.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0) catch |err| {
        stdout.print("failed to create socket: {}\n", .{err}) catch {};
        std.process.exit(1);
    };
    var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    stdx.copy_disjoint(.exact, u8, addr.path[0..admin_path.len], admin_path);
    std.posix.connect(fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un)) catch {
        stdout.print("could not connect to {s}\n", .{admin_path}) catch {};
        stdout.print("is the server running on port {d}?\n", .{port}) catch {};
        std.process.exit(1);
    };

    const max_bytes = parse_size(cli.max);

    // Send start_trace command with max bytes.
    var cmd_buf: [48]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "start_trace {d}\n", .{max_bytes}) catch unreachable;
    _ = std.posix.sendto(fd, cmd, 0, null, 0) catch {
        stdout.print("failed to send command\n", .{}) catch {};
        std.process.exit(1);
    };

    // Read response.
    var resp_buf: [128]u8 = undefined;
    const resp_n = std.posix.recv(fd, &resp_buf, 0) catch {
        stdout.print("failed to read response\n", .{}) catch {};
        std.process.exit(1);
    };
    const resp = std.mem.trimRight(u8, resp_buf[0..resp_n], "\n");
    stdout.print("{s}\n", .{resp}) catch {};

    if (!std.mem.startsWith(u8, resp, "started")) {
        std.process.exit(1);
    }

    stdout.print("tracing... press Ctrl-C to stop\n", .{}) catch {};

    // Wait for Ctrl-C (SIGINT).
    const handler = struct {
        var stop: bool = false;
        fn handle(_: c_int) callconv(.C) void {
            stop = true;
        }
    };
    const act = std.posix.Sigaction{
        .handler = .{ .handler = handler.handle },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);

    while (!handler.stop) {
        std.time.sleep(100 * std.time.ns_per_ms);
    }

    // Send stop_trace command. Set a receive timeout so we don't
    // hang if the server is slow or the connection is broken.
    stdout.print("\nstopping trace...\n", .{}) catch {};
    _ = std.posix.sendto(fd, "stop_trace\n", 0, null, 0) catch {
        stdout.print("failed to send stop command\n", .{}) catch {};
        std.posix.close(fd);
        return;
    };

    // Set 2-second receive timeout for the response.
    const timeout = std.posix.timeval{ .sec = 2, .usec = 0 };
    std.posix.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&timeout),
    ) catch {};

    const stop_n = std.posix.recv(fd, &resp_buf, 0) catch 0;
    if (stop_n > 0) {
        const stop_resp = std.mem.trimRight(u8, resp_buf[0..stop_n], "\n");
        stdout.print("{s}\n", .{stop_resp}) catch {};
    } else {
        stdout.print("trace stopped (no response from server)\n", .{}) catch {};
    }

    std.posix.close(fd);
}

fn cmd_failures(cli: FailuresArgs) void {
    failures_run(gpa.allocator(), cli) catch |err| {
        std.io.getStdErr().writer().print("error: {}\n", .{err}) catch {};
        std.process.exit(1);
    };
}

/// The operations' names, for a record of this server's registry.
fn operation_name(operation: u16) ?[]const u8 {
    const value = std.meta.intToEnum(App.Operation, operation) catch return null;
    return @tagName(value);
}

/// The failure record a command reads: the path as given when it names
/// a record itself (`.failures` in its name, as one moved aside has, or
/// a file whose first page is a record's: an export), else the record
/// beside the database it names, `<db>.failures`.
fn record_path(allocator: std.mem.Allocator, given: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, given, failures_suffix) != null) return given;
    if (std.fs.cwd().openFile(given, .{})) |file| {
        defer file.close();

        const record = failure_record.file_header_read(.{ .file = file.handle }) != null;
        if (record) return given;
    } else |_| {}
    return std.fmt.allocPrint(allocator, "{s}" ++ failures_suffix, .{given});
}

fn failures_run(allocator: std.mem.Allocator, cli: FailuresArgs) !void {
    const command = @import("failures_command.zig");
    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();
    const path = try record_path(allocator, cli.db);
    const file = std.fs.cwd().openFile(path, .{}) catch |err| {
        try stderr.print("error: {s}: {}\n", .{ path, err });
        std.process.exit(1);
    };
    defer file.close();

    const source: failure_record.Target = .{ .file = file.handle };
    const slot_count = try failures_slot_count(file, source, stderr, path);
    const names = command.Names{
        .registry_checksum = comptime protocol.registry_checksum(App.Operation),
        .name_of = &operation_name,
    };
    const prefix = cli.reference orelse {
        if (cli.raw or cli.call != null or cli.@"export" != null) {
            try stderr.print("error: --raw, --call and --export name a record: " ++
                "give its reference\n", .{});
            std.process.exit(1);
        }
        const count = try command.list(allocator, source, slot_count, names, cli.calls, stdout);
        if (count == 0) try stderr.print("{s}: no records\n", .{path});
        return;
    };
    var header: failure_record.SlotHeader = undefined;
    _ = command.lookup(source, slot_count, prefix, &header) catch |err| {
        try stderr.print("error: {s}: '{s}': {s}\n", .{ path, prefix, switch (err) {
            error.PrefixInvalid => "a reference is 8 to 32 hex digits",
            error.NotFound => "no record has this reference",
            error.Ambiguous => "more than one record's reference begins so: give more digits",
        } });
        std.process.exit(1);
    };
    try failures_reference_run(allocator, cli, source, slot_count, names, path, header.reference);
}

/// One reference's records: every one in full, or one's frames (`--raw`).
fn failures_reference_run(
    allocator: std.mem.Allocator,
    cli: FailuresArgs,
    source: failure_record.Target,
    slot_count: u32,
    names: @import("failures_command.zig").Names,
    path: []const u8,
    reference: u128,
) !void {
    const command = @import("failures_command.zig");
    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();
    if (cli.@"export") |export_path| {
        if (std.mem.endsWith(u8, export_path, ".json")) {
            if (cli.raw) {
                try stderr.print("error: --raw writes the frames to stdout, --export a file: " ++
                    "one or the other\n", .{});
                std.process.exit(1);
            }
            const exported = try failures_export_text(
                allocator,
                source,
                slot_count,
                reference,
                cli.call,
                export_path,
            );
            if (!exported) std.process.exit(1);
            return;
        }
        if (cli.raw) {
            try stderr.print("error: --raw writes the frames to stdout, --export a file: " ++
                "one or the other\n", .{});
            std.process.exit(1);
        }
        const target = try allocator.dupeZ(u8, export_path);
        const count = command.export_records(
            allocator,
            source,
            slot_count,
            reference,
            cli.call,
            target,
        ) catch |err| {
            const reason = switch (err) {
                error.NotFound => "no record of that CALL",
                error.FramesDamaged => "a record's frames do not match their checksum: " ++
                    "damaged, or written over by a running server; nothing exported",
                error.PathAlreadyExists => "a file is there already: give a new path",
                else => @errorName(err),
            };
            try stderr.print("error: {s}: {x:0>32}: {s}\n", .{ export_path, reference, reason });
            std.process.exit(1);
        };
        try stdout.print("{s}: {d} record{s} of {x:0>32}. Read with: tiger-web failures " ++
            "{s}; replay with: tiger-web replay {s}\n", .{
            export_path,
            count,
            if (count == 1) "" else "s",
            reference,
            export_path,
            export_path,
        });
        return;
    }
    if (!cli.raw) {
        const shown = try command.show_reference(
            allocator,
            stdout,
            source,
            slot_count,
            reference,
            cli.call,
            names,
        );
        if (shown == 0) {
            try stderr.print("error: {s}: {x:0>32}: no record of CALL {?d}\n", .{
                path,
                reference,
                cli.call,
            });
            std.process.exit(1);
        }
        return;
    }
    var header: failure_record.SlotHeader = undefined;
    const index = command.raw_pick(
        allocator,
        source,
        slot_count,
        reference,
        cli.call,
        &header,
    ) catch |err| {
        try stderr.print("error: {s}: {x:0>32}: {s}\n", .{ path, reference, switch (err) {
            error.NotFound => "no record of that CALL",
            error.CallNeeded => "it has a record per CALL: name one with --call=<n>",
            else => |e| return e,
        } });
        std.process.exit(1);
    };
    const frames = try allocator.create([failure_record.frames_size]u8);
    defer allocator.destroy(frames);

    const frames_checked = command.frames_checked(source, slot_count, index, &header, frames);
    try command.show(allocator, stderr, &header, names, frames_checked);
    if (frames_checked) |bytes| try stdout.writeAll(bytes);
}

/// `failures --export=<file>.json`: one record's CALL written as text
/// (`call_text.zig`), to a new file, to read, edit and run with
/// `tiger-web replay <file>.json`. False when refused, said on stderr.
fn failures_export_text(
    allocator: std.mem.Allocator,
    source: failure_record.Target,
    slot_count: u32,
    reference: u128,
    call_number: ?u8,
    export_path: []const u8,
) !bool {
    const replay = @import("replay_command.zig");
    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();
    var arena_instance = std.heap.ArenaAllocator.init(allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    const call = try replay.call_pick(
        arena,
        stderr,
        source,
        slot_count,
        reference,
        call_number,
        replay_project(),
    ) orelse return false;
    var diagnostic: call_text.Diagnostic = .{};
    const text = CallText.export_text(arena, call, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => {
            try stderr.print("error: {x:0>32}: its CALL cannot be written as text: {s}\n", .{
                reference,
                diagnostic.message,
            });
            return false;
        },
    };
    const file = std.fs.cwd().createFile(export_path, .{ .exclusive = true }) catch |err| {
        try stderr.print("error: {s}: {s}\n", .{ export_path, switch (err) {
            error.PathAlreadyExists => "a file is there already: give a new path",
            else => @errorName(err),
        } });
        return false;
    };
    defer file.close();

    try file.writeAll(text);
    try stdout.print("{s}: the CALL of {x:0>32} as text. Edit it, then run it with: " ++
        "tiger-web replay {s}\n", .{ export_path, reference, export_path });
    return true;
}

/// What replay knows of this build's project.
fn replay_project() @import("replay_command.zig").Project {
    return .{
        .names = .{
            .registry_checksum = comptime protocol.registry_checksum(App.Operation),
            .name_of = &operation_name,
        },
        .native = &operation_native,
    };
}

/// The slots of the file: its header's, or, when the header does not
/// check (a file moved aside for it), as many as its size holds.
fn failures_slot_count(
    file: std.fs.File,
    source: failure_record.Target,
    stderr: anytype,
    path: []const u8,
) !u32 {
    if (failure_record.file_header_read(source)) |header| return header.slot_count;
    const size = (try file.stat()).size;
    const slots = if (size <= failure_record.header_size)
        0
    else
        (size - failure_record.header_size) / failure_record.slot_size;
    const slot_count: u32 = @intCast(@min(slots, failure_record.slots_max));
    try stderr.print("{s}: its header is not this format's: reading the {d} slots its " ++
        "size holds\n", .{ path, slot_count });
    if (slot_count == 0) std.process.exit(1);
    return slot_count;
}

fn cmd_replay(cli: ReplayArgs) void {
    const exit = replay_run(gpa.allocator(), cli) catch |err| {
        std.io.getStdErr().writer().print("error: {}\n", .{err}) catch {};
        std.process.exit(@intFromEnum(@import("replay_command.zig").Exit.refused));
    };
    std.process.exit(@intFromEnum(exit));
}

/// The operation's handler is native Zig: the server calls it with no
/// CALL, so a record of it holds nothing to replay.
fn operation_native(operation: u16) bool {
    const value = std.meta.intToEnum(App.Operation, operation) catch return false;
    switch (value) {
        inline else => |comptime_value| {
            return !App.handler_dispatch.is_sidecar_operation(comptime_value);
        },
    }
}

fn replay_run(allocator: std.mem.Allocator, cli: ReplayArgs) !@import("replay_command.zig").Exit {
    const command = @import("failures_command.zig");
    const replay = @import("replay_command.zig");
    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();
    const handlers = cli.handlers orelse {
        try stderr.print("error: --handlers: the command that runs the project's handlers. " ++
            "tiger-web replay gives the TypeScript SDK's\n", .{});
        return .refused;
    };
    if (std.mem.endsWith(u8, cli.path, ".json")) {
        if (cli.all or cli.call != null or cli.reference != null) {
            try stderr.print("error: {s}: a CALL as text is one CALL: give no reference, no " ++
                "--call and no --all\n", .{cli.path});
            return .refused;
        }
        return replay_text_run(allocator, cli.path, handlers);
    }
    const path = try record_path(allocator, cli.path);
    const file = std.fs.cwd().openFile(path, .{}) catch |err| {
        try stderr.print("error: {s}: {}\n", .{ path, err });
        return .refused;
    };
    defer file.close();

    const source: failure_record.Target = .{ .file = file.handle };
    const slot_count = try failures_slot_count(file, source, stderr, path);
    const project = replay_project();
    if (cli.all) {
        if (cli.reference != null or cli.call != null) {
            try stderr.print("error: --all replays every record: give no reference and " ++
                "no --call\n", .{});
            return .refused;
        }
        return replay.run_all(allocator, stdout, source, slot_count, cli.path, handlers, project);
    }
    const reference = if (cli.reference) |prefix| reference: {
        var header: failure_record.SlotHeader = undefined;
        _ = command.lookup(source, slot_count, prefix, &header) catch |err| {
            try stderr.print("error: {s}: '{s}': {s}\n", .{ path, prefix, switch (err) {
                error.PrefixInvalid => "a reference is 8 to 32 hex digits",
                error.NotFound => "no record has this reference",
                error.Ambiguous => "more than one record's reference begins so: give more digits",
            } });
            return .refused;
        };
        break :reference header.reference;
    } else try replay.sole_reference(source, slot_count, stderr) orelse return .refused;
    const call = cli.call;
    return replay.run(allocator, stdout, source, slot_count, reference, call, handlers, project);
}

/// `replay <file>.json`: the CALL the text says, read as outside input
/// and encoded by the server's builders (`call_text.zig`), given to the
/// handlers (`replay_command.run_text`).
fn replay_text_run(
    allocator: std.mem.Allocator,
    path: []const u8,
    handlers: []const u8,
) !@import("replay_command.zig").Exit {
    const replay = @import("replay_command.zig");
    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();
    var arena_instance = std.heap.ArenaAllocator.init(allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    // One byte past the most read, so that a text over it is refused by
    // `import_frame`, which names the limit, and not cut short here.
    const text = std.fs.cwd().readFileAlloc(arena, path, call_text.text_size_max + 1) catch |err|
        switch (err) {
            error.FileTooBig => {
                try stderr.print("error: {s}: over {d} bytes, the most a CALL's text is " ++
                    "(text_size_max)\n", .{ path, call_text.text_size_max });
                return .refused;
            },
            else => {
                try stderr.print("error: {s}: {}\n", .{ path, err });
                return .refused;
            },
        };
    const frame = try arena.create([protocol.frame_max]u8);
    var diagnostic: call_text.Diagnostic = .{};
    const len = CallText.import_frame(arena, text, frame, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => {
            try stderr.print("error: {s}: {s}\n", .{ path, diagnostic.message });
            return .refused;
        },
    };
    try stdout.print("replay {s}\n", .{path});
    return replay.run_text(allocator, stdout, frame[0..len], handlers, replay_project().names);
}

pub fn cmd_schema(cli: SchemaArgs) void {
    const stdout = std.io.getStdOut().writer();

    if (std.mem.eql(u8, cli.action, "reset")) {
        // Delete the database file and recreate from schema.
        std.fs.cwd().deleteFile(cli.db) catch |err| switch (err) {
            error.FileNotFound => {},
            else => {
                stdout.print("error: could not delete {s}: {}\n", .{ cli.db, err }) catch {};
                std.process.exit(1);
            },
        };
        stdout.print("deleted {s}\n", .{cli.db}) catch {};
    } else if (!std.mem.eql(u8, cli.action, "apply")) {
        stdout.print(
            "error: unknown schema action '{s}' — use 'apply' or 'reset'\n",
            .{cli.action},
        ) catch {};
        std.process.exit(1);
    }

    // Read the SQL file, ended by the zero `sqlite3_exec` reads to.
    const sql = std.fs.cwd().readFileAllocOptions(
        gpa.allocator(),
        cli.file,
        1024 * 1024,
        null,
        @alignOf(u8),
        0,
    ) catch |err| {
        stdout.print("error: could not read {s}: {}\n", .{ cli.file, err }) catch {};
        std.process.exit(1);
    };

    // Open SQLite directly (not through Storage — schema is arbitrary DDL).
    const c = @cImport(@cInclude("sqlite3.h"));
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open(cli.db.ptr, &db) != c.SQLITE_OK) {
        stdout.print("error: could not open database {s}\n", .{cli.db}) catch {};
        std.process.exit(1);
    }
    defer _ = c.sqlite3_close(db);
    // The server's own refusals: a schema may not create, change or
    // reach a table whose name begins with `tiger_web_` (the
    // framework's), nor ATTACH a database or set writable_schema.
    const storage = @import("framework/storage.zig");
    if (c.sqlite3_set_authorizer(db, storage.authorize, null) != c.SQLITE_OK) {
        stdout.print("error: could not open database {s}\n", .{cli.db}) catch {};
        std.process.exit(1);
    }

    // Execute the SQL file (may contain multiple statements).
    var err_msg: [*c]u8 = null;
    const rc = c.sqlite3_exec(db, sql.ptr, null, null, &err_msg);
    if (rc == c.SQLITE_AUTH) {
        const msg: []const u8 = if (err_msg) |e| std.mem.sliceTo(e, 0) else "not authorized";
        stdout.print("error: schema refused: {s}\n  file: {s}\n  Names beginning with " ++
            storage.reserved_prefix ++ " are reserved for the framework's own tables: " ++
            "a schema may not create, change or use a table, index, trigger or view " ++
            "named so, nor ATTACH a database or set PRAGMA writable_schema. " ++
            "Statements before the refused one were applied.\n", .{ msg, cli.file }) catch {};
        if (err_msg) |e| c.sqlite3_free(e);
        std.process.exit(1);
    }
    if (rc != c.SQLITE_OK) {
        const msg: []const u8 = if (err_msg) |e| std.mem.sliceTo(e, 0) else "unknown error";
        stdout.print("error: schema failed: {s}\n  file: {s}\n", .{ msg, cli.file }) catch {};
        if (err_msg) |e| c.sqlite3_free(e);
        std.process.exit(1);
    }
    stdout.print("schema applied: {s} → {s}\n", .{ cli.file, cli.db }) catch {};
}

// --- Init helpers (each under 70 lines) ---

/// Parse a size string (e.g. "50mb", "100kb", "1gb") to bytes.
fn parse_size(raw: []const u8) u64 {
    var i: usize = 0;
    while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {}
    if (i == 0) {
        log.err("invalid size '{s}' (e.g. 50mb, 100kb, 1gb)", .{raw});
        std.process.exit(1);
    }
    const number = std.fmt.parseInt(u64, raw[0..i], 10) catch {
        log.err("invalid number in size '{s}'", .{raw[0..i]});
        std.process.exit(1);
    };
    const suffix = raw[i..];
    const multiplier: u64 = if (std.ascii.eqlIgnoreCase(suffix, "kb"))
        1024
    else if (std.ascii.eqlIgnoreCase(suffix, "mb"))
        1024 * 1024
    else if (std.ascii.eqlIgnoreCase(suffix, "gb"))
        1024 * 1024 * 1024
    else if (suffix.len == 0)
        1 // bare number = bytes
    else {
        log.err("unknown unit '{s}' (use kb, mb, or gb)", .{suffix});
        std.process.exit(1);
    };
    return number * multiplier;
}

/// Generate a trace filename from the current timestamp.
/// Format: trace-YYYY-MM-DD-HHMMSS.json (30 chars + sentinel)
const trace_path_len = "trace-YYYY-MM-DD-HHMMSS.json".len;

fn generate_trace_path() [trace_path_len:0]u8 {
    var buf: [trace_path_len:0]u8 = undefined;
    const ts: u64 = @intCast(std.time.timestamp());
    const epoch = std.time.epoch.EpochSeconds{ .secs = ts };
    const day = epoch.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    const day_secs = epoch.getDaySeconds();
    _ = std.fmt.bufPrint(&buf, "trace-{d:0>4}-{d:0>2}-{d:0>2}-{d:0>2}{d:0>2}{d:0>2}.json", .{
        day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch unreachable;
    buf[trace_path_len] = 0;
    return buf;
}

/// Collect sidecar command argv from extended args after `--`.
/// Static buffer — the returned slice must outlive main() because
/// the supervisor respawns processes using this argv.
var sidecar_argv_buf: [16][]const u8 = undefined;

fn collect_sidecar_argv(args: *std.process.ArgIterator) ?[]const []const u8 {
    var argc: usize = 0;
    while (args.next()) |arg| {
        if (argc >= sidecar_argv_buf.len) {
            log.err("too many sidecar command arguments (max {d})", .{sidecar_argv_buf.len});
            std.process.exit(1);
        }
        sidecar_argv_buf[argc] = arg;
        argc += 1;
    }
    return if (argc > 0) sidecar_argv_buf[0..argc] else null;
}

/// Read back the actual port when port=0 (OS-assigned).
fn resolve_port(listen_fd: IO.fd_t, requested: u16) u16 {
    if (requested != 0) return requested;
    var bound_addr = std.net.Address.initIp4(.{ 0, 0, 0, 0 }, 0);
    var addr_len = bound_addr.getOsSockLen();
    std.posix.getsockname(listen_fd, &bound_addr.any, &addr_len) catch unreachable;
    return bound_addr.getPort();
}

fn log_startup_opts(opts: ServerOptions, actual_port: u16) void {
    // cp-discipline: from tigerbeetle@5d934474:src/tigerbeetle/main.zig:331-334.
    // Stamps the binary's identity at startup. release_client_min is the
    // minimum compatible adapter package version (TigerWeb's analog to TB's
    // minimum compatible client SDK). releases_bundled is a Tracked
    // follow-up — wired once the server loads its own multiversion binary
    // on startup (currently multiversion code is present but not invoked
    // by main; logging it requires a `Multiversion.releases_bundled()`
    // call site, which lands with the multiversion-loader phase).
    log.info("release={}", .{constants.config.process.release});
    log.info("release_client_min={}", .{constants.config.process.release_client_min});
    log.info("git_commit={?s}", .{constants.config.process.git_commit});
    log.info("storage=sqlite db={s} wal={s}" ++ wal_suffix, .{ opts.db, opts.db });
    if (opts.failures == 0) log.info("failure record: none (--failures=0)", .{});
    log.info("tick_interval={d}ms connections={d}", .{
        tick_ns / std.time.ns_per_ms,
        Server.connections_max,
    });
    if (opts.log_debug) log.info("log_level=debug log_trace={}", .{opts.log_trace});
    if (opts.sidecar != null or opts.sidecar_argv != null) {
        // Not "paired": that is when one connects and passes the
        // handshake, which the server logs then.
        log.info("sidecar: expected on {s}", .{opts.sidecar orelse sidecar_path_default});
        if (App.has_workers) {
            if (opts.sidecar_argv != null) {
                log.info("worker processes: {d} (--workers), each runs one run at a time", .{
                    worker_processes_count(opts),
                });
            } else {
                log.info(
                    "worker processes: those that connect with TIGERWEB_ROLE=worker, at most {d}",
                    .{constants.worker_processes_max},
                );
            }
        }
    } else {
        // A cron and a worker run in sidecar processes, as handlers do:
        // without them, none runs, and nothing else would say so.
        if (App.crons.len > 0) {
            log.warn("{d} cron{s} and no sidecar: none runs. A cron runs in the sidecar; " ++
                "start the server with its command after `--`", .{
                App.crons.len,
                if (App.crons.len == 1) "" else "s",
            });
        }
        if (App.has_workers) {
            log.warn("this project has workers and no sidecar: none runs, and their " ++
                "dispatches wait. A worker runs in a worker process; start the server " ++
                "with its command after `--`", .{});
        }
    }
    log.info("listening on port {d}", .{actual_port});
}

/// The write-ahead log's file is the database's path with this added.
/// SQLite's own files beside a database are `-wal` and `-shm`.
const wal_suffix = ".wal";

/// The failure record's file, as the log's (`failure_record.zig`).
const failures_suffix = ".failures";

/// The lineage for a database that has never had a log: random, so
/// that no two deployments share one.
fn lineage_new() u128 {
    while (true) {
        const lineage = std.crypto.random.int(u128);
        if (lineage != 0) return lineage;
    }
}

/// Why the server does not start on this database and this log. It
/// starts on files it can show to be one history, and on a log that is
/// missing its end (said in the log output); on anything else it does
/// not, and changes nothing.
fn log_open_refused(err: App.Wal.OpenError, wal_path: []const u8, db: []const u8) void {
    const resolve = "Nothing was changed. Give the server the files that belong together, " ++
        "or move the log away: the server then begins a new one, and says what the " ++
        "database committed that it no longer has";
    switch (err) {
        error.NotALog => log.err("{s} is not a write-ahead log of this server. It is where " ++
            "the log of --db={s} is kept. Nothing was changed: move the file away to " ++
            "begin a new log, or give the database it belongs to", .{ wal_path, db }),
        error.LogVersionUnsupported => log.err("{s} is a write-ahead log in a format this " ++
            "server does not read (it reads versions {d} to {d}; the version found is in " ++
            "the warning above). Another version of the server wrote it. Nothing was " ++
            "changed: start that version on it, or move the file away to begin a new " ++
            "log for --db={s}", .{
            wal_path,
            App.Wal.entry_format_version_oldest_read,
            App.Wal.entry_format_version,
            db,
        }),
        error.EntryKindUnknown => log.err("{s} holds an entry of a kind its format version " ++
            "does not have (named in the warning above): a server of another build, or " ++
            "one with a fault, wrote it. Nothing was changed: start the server that wrote " ++
            "it, or move the file away to begin a new log for --db={s}", .{ wal_path, db }),
        error.LineageMismatch => log.err("{s} is the log of another database than " ++
            "--db={s}. {s}", .{ wal_path, db, resolve }),
        error.DatabaseNotOfThisLog => log.err("{s} is a log, and --db={s} has never had " ++
            "one: the database is new, or not the one this log was written for. {s}", .{
            wal_path,
            db,
            resolve,
        }),
        error.HistoryMismatch => log.err("{s} and --db={s} began together and went " ++
            "separate ways: the log holds another entry than the one the database " ++
            "committed last for a worker. One of the two was restored from a copy. {s}", .{
            wal_path,
            db,
            resolve,
        }),
        error.SetAsideFailed => log.err("{s} holds entries that must be moved to a file " ++
            "beside it before the server can start, and the copy could not be written " ++
            "or synced (is the disk full?). Nothing was removed from the log", .{wal_path}),
        error.LogIdentityUnreadable => log.err("--db={s}: its table tiger_web_log, which " ++
            "is the server's own, does not hold the row the server wrote. The server " ++
            "cannot tell which log belongs to this database. Restore the row or the " ++
            "database", .{db}),
    }
}

/// Where a sidecar connects when the server is given a sidecar command
/// and no `--sidecar=<path>`.
const sidecar_path_default = "/tmp/tiger_web_sidecar.sock";

fn validate_config_opts(opts: ServerOptions) error{InvalidConfig}!*const [auth.key_length]u8 {
    // SQLite takes an empty name and `:memory:` for databases that
    // are gone when the process is. The log would outlive them and be
    // replayed against the next, empty one.
    if (opts.db.len == 0 or opts.db[0] == ':') {
        log.err(
            "--db: '{s}' is not a file. The server keeps its write-ahead log beside " ++
                "its database, so the database has to be one.",
            .{opts.db},
        );
        return error.InvalidConfig;
    }
    if (opts.sidecar) |path| {
        // The kernel's limit on a socket address, less its final zero.
        const path_max = @typeInfo(std.meta.FieldType(std.posix.sockaddr.un, .path)).array.len - 1;
        if (path.len == 0 or path.len > path_max) {
            log.err(
                "--sidecar: a socket path has 1 to {d} bytes, this one has {d}: {s}",
                .{ path_max, path.len, path },
            );
            return error.InvalidConfig;
        }
    }
    if (opts.failures > failure_record.slots_max) {
        log.err("--failures: at most {d} slots, given {d}", .{
            failure_record.slots_max,
            opts.failures,
        });
        return error.InvalidConfig;
    }
    if (opts.failures_inputs and opts.failures == 0) {
        log.err("--failures-inputs keeps inputs in the failure record, and --failures=0 " ++
            "keeps none", .{});
        return error.InvalidConfig;
    }
    if (opts.failures_on_page and opts.failures == 0) {
        log.err("--failures-on-page shows each failure's record, and --failures=0 " ++
            "keeps none", .{});
        return error.InvalidConfig;
    }
    if (opts.failures_on_page and opts.db.len > failure_page.db_path_max) {
        log.err("--failures-on-page: the page's commands name the database, of at most " ++
            "{d} bytes; --db has {d}", .{ failure_page.db_path_max, opts.db.len });
        return error.InvalidConfig;
    }
    if (opts.failures_calls and opts.failures == 0) {
        log.err("--failures-calls keeps every call in the failure record, and --failures=0 " ++
            "keeps none", .{});
        return error.InvalidConfig;
    }
    if (opts.workers > constants.worker_processes_max) {
        log.err("--workers: at most {d} worker processes, given {d}", .{
            constants.worker_processes_max,
            opts.workers,
        });
        return error.InvalidConfig;
    }
    // A worker runs only in a worker process: with none, every dispatch
    // would wait for good (`docs/internal/lifecycles.md`).
    if (App.has_workers and opts.sidecar_argv != null and opts.workers == 0) {
        log.err("this project has workers: --workers is 1 to {d}", .{
            constants.worker_processes_max,
        });
        return error.InvalidConfig;
    }
    if (opts.log_trace and !opts.log_debug) {
        log.err("--log-debug must be provided when using --log-trace", .{});
        return error.InvalidConfig;
    }
    if (opts.log_quiet and opts.log_debug) {
        log.err("--log-quiet and --log-debug ask for opposite things", .{});
        return error.InvalidConfig;
    }
    log_level_runtime = if (opts.log_debug) .debug else if (opts.log_quiet) .warn else .info;

    const dev_default_key = "tiger-web-dev-default-key-0!!!!!";
    const secret_env = std.posix.getenv("SECRET_KEY") orelse blk: {
        log.warn("SECRET_KEY not set — using development default (not safe for production: " ++
            "cookies can be forged, and handlers' random values follow from a failure's " ++
            "reference)", .{});
        break :blk dev_default_key;
    };
    if (secret_env.len != auth.key_length) {
        log.err(
            "SECRET_KEY must be exactly {d} bytes, got {d}",
            .{ auth.key_length, secret_env.len },
        );
        return error.InvalidConfig;
    }
    return secret_env[0..auth.key_length];
}

/// Readiness signal: the port, as a bare number on a line of its own,
/// is the first thing the server writes to stdout, and it is written
/// once the server is listening and, if it has a sidecar, the shared
/// memory the sidecar attaches to exists. Whoever started the server
/// (`tiger-web dev`, the benchmark and integration harnesses) waits for it.
///
/// TB prints its port only when asked for port 0, since that is the
/// only time its tests cannot know it. Ours is printed always: the dev
/// loop starts the server on a fixed port too and still has to know
/// when the shared memory is there, and one behaviour is one path less
/// than two.
fn emit_readiness_signal(actual_port: u16) void {
    assert(actual_port != 0);
    std.io.getStdOut().writer().print("{d}\n", .{actual_port}) catch {};
}

// --- Main event loop ---

/// All mutable state for the event loop. No module-level vars.
/// TB pattern: state on a struct, passed by pointer.
const RunState = struct {
    server: *Server,
    io: *IO,
    /// Paces the ticks. Monotonic: a wall-clock step must not stretch
    /// or skip one.
    time: Time,
    os: *supervisor.OS,
    supervisor: ?Supervisor,
    tracer: *Trace.Tracer,
    admin: admin.Socket,

    // Startup trace (--trace flag). Owned by cmd_start's stack.
    startup_trace_writer: ?*TraceWriter,

    // Runtime trace (admin socket toggle). Owned by RunState.
    runtime_trace_file: ?std.fs.File = null,
    runtime_trace_writer: ?TraceWriter = null,
    /// The admin client that started the runtime trace: told when it
    /// fills.
    runtime_trace_client: ?admin.Client = null,

    /// The sidecar process each connection had ready when last looked
    /// at, by its id (0 for none): a process newly paired is told to the
    /// supervisor (`sidecars_paired_notify`).
    sidecars_paired: [sidecar_connections_max]u64 = .{0} ** sidecar_connections_max,
    trace_limit_logged: bool = false,

    const sidecar_connections_max = @typeInfo(@FieldType(Server, "sidecar_channels")).array.len;

    fn active_writer(self: *RunState) ?*TraceWriter {
        if (self.runtime_trace_writer != null) return &self.runtime_trace_writer.?;
        if (self.startup_trace_writer) |tw| return tw;
        return null;
    }

    fn close_runtime_trace(self: *RunState) void {
        self.runtime_trace_writer = null;
        self.runtime_trace_client = null;
        if (self.runtime_trace_file) |*f| {
            f.close();
            self.runtime_trace_file = null;
        }
    }
};

fn run_loop(state: *RunState) void {
    while (true) {
        if (state.supervisor != null) stop_signal_check(state);
        const tick_start = state.time.monotonic();
        state.server.tick();
        // Before the supervisor's tick, which reaps what was killed.
        sidecar_kills_carry_out(state);

        // Stop tracing when size limit reached.
        if (state.active_writer()) |tw| {
            if (tw.limit_reached() and !state.trace_limit_logged) {
                log.info(
                    "trace file limit reached ({d} bytes), tracing stopped",
                    .{tw.bytes_written},
                );
                state.tracer.options.writer = null;
                state.trace_limit_logged = true;
                if (state.runtime_trace_client) |client| {
                    state.admin.respond(client, "stopped: limit reached\n");
                }
                state.close_runtime_trace();
            }
        }

        if (state.admin.poll()) |received| admin_command_run(state, received);

        // Composition root wiring: server ↔ supervisor.
        if (state.supervisor) |*sup| {
            sidecars_paired_notify(state);
            sup.tick(state.server.tick_count);
        }

        // Run IO until the next tick is due. Ticks stay `tick_ns`
        // apart however busy the server is: see `Server.wait_next`.
        while (true) {
            const elapsed = state.time.monotonic().duration_since(tick_start);
            switch (state.server.wait_next(tick_ns, elapsed.ns)) {
                .tick => break,
                .poll => {
                    state.io.run();
                    state.server.poll();
                },
                .block_ns => |wait_ns| state.io.run_once_for_ns(wait_ns),
            }
            // The IO's callbacks reach the server too (a frame read
            // from a sidecar's socket).
            sidecar_kills_carry_out(state);
        }
    }
}

/// Carry out a command from the admin socket (`framework/admin.zig`),
/// and answer the client that sent it.
fn admin_command_run(state: *RunState, received: admin.Received) void {
    const client = received.client;
    switch (received.command) {
        .start_trace => |max_bytes| runtime_trace_start(state, client, max_bytes),
        .stop_trace => {
            if (state.runtime_trace_writer) |*tw| {
                log.info("runtime tracing stopped ({d} bytes)", .{tw.bytes_written});
                state.tracer.options.writer = null;
                var resp_buf: [80]u8 = undefined;
                const resp = std.fmt.bufPrint(
                    &resp_buf,
                    "stopped: {d} bytes\n",
                    .{tw.bytes_written},
                ) catch "stopped\n";
                state.admin.respond(client, resp);
                state.close_runtime_trace();
            } else {
                state.admin.respond(client, "error: tracing not active\n");
            }
        },
        .sidecars_restart => sidecars_restart(state, client),
        .unknown => state.admin.respond(client, "error: unknown command\n"),
    }
}

fn runtime_trace_start(state: *RunState, client: admin.Client, max_bytes: u64) void {
    if (state.tracer.options.writer != null) {
        state.admin.respond(client, "error: tracing already active\n");
        return;
    }
    const path = generate_trace_path();
    state.runtime_trace_file = std.fs.cwd().createFile(&path, .{}) catch |err| {
        var resp_buf: [64]u8 = undefined;
        const resp = std.fmt.bufPrint(&resp_buf, "error: {}\n", .{err}) catch "error\n";
        state.admin.respond(client, resp);
        return;
    };
    state.runtime_trace_writer = TraceWriter.init(state.runtime_trace_file.?, max_bytes);
    state.runtime_trace_client = client;
    const writer = state.runtime_trace_writer.?.any();
    writer.writeAll("[\n") catch {};
    state.tracer.options.writer = writer;
    state.trace_limit_logged = false;
    log.info("runtime tracing started: {s}", .{@as([]const u8, &path)});
    var resp_buf: [80]u8 = undefined;
    const resp = std.fmt.bufPrint(
        &resp_buf,
        "started: {s}\n",
        .{@as([]const u8, &path)},
    ) catch "started\n";
    state.admin.respond(client, resp);
}

/// `sidecars-restart`: every sidecar process this server started is
/// replaced by one started now, from the command as it is on the disk
/// (`tiger-web dev`, after a handler changed). The server gives up on
/// every connection, as it gives up on one for cause, and asks each
/// process's kill (`Server.Processes.sidecars_restart`, which says what
/// becomes of the work they held); the kills are carried out at once,
/// before the server runs again, and the supervisor kills what has no
/// connection yet and starts each again after its reap, with no backoff
/// (`Supervisor.restart`). Refused by a server that started no process
/// (`--sidecar` without `--`): whoever started its sidecars restarts
/// them.
fn sidecars_restart(state: *RunState, client: admin.Client) void {
    const sup = if (state.supervisor) |*sup| sup else {
        state.admin.respond(client, "error: this server started no sidecar process " ++
            "(start ... -- <command>): whoever started its sidecars restarts them\n");
        return;
    };
    const connections = Server.Processes.sidecars_restart(state.server);
    // Before the server runs again, as every kill it asks for.
    while (state.server.sidecar_kill_take()) |pid| {
        Supervisor.kill_sidecar(state.os, sup, pid, .restart);
    }
    sup.restart(state.server.tick_count);
    log.info("sidecars-restart: {d} connections given up on, {d} processes started again", .{
        connections,
        sup.processes.len,
    });
    var answer_buffer: [64]u8 = undefined;
    const answer = std.fmt.bufPrint(
        &answer_buffer,
        admin.sidecars_restart_answer ++ "{d} processes\n",
        .{sup.processes.len},
    ) catch unreachable;
    state.admin.respond(client, answer);
}

/// Tell the supervisor of each sidecar process the server paired since
/// the last look (`Supervisor.notify_paired`): it started, and its
/// backoff is reset. Its pid is the kernel's, for its connection; one
/// with none is told nothing, and its next exit counts as a start that
/// failed.
fn sidecars_paired_notify(state: *RunState) void {
    const sup = &state.supervisor.?;
    for (&state.server.sidecar_channels, &state.sidecars_paired, 0..) |*channel, *seen, index| {
        const process: u64 = if (channel.ready) channel.process else 0;
        if (process == seen.*) continue;
        seen.* = process;
        if (process == 0) continue;
        const pid = state.server.sidecar_bus.connections[index].peer_pid orelse continue;
        sup.notify_paired(pid);
    }
}

/// Kill the sidecar processes the server gave up on (a response
/// timeout, a protocol violation, a worker process whose run the server
/// ended and that did not stop in the grace after it) or replaces (a
/// worker process whose run did not end cleanly): it names them, by
/// pid, and kills none itself (`Server.sidecar_kills`). Called after
/// every call into the server, so that each kill follows its request in
/// the same turn of the loop, while the pid still names that process
/// (why that matters: `Supervisor.kill_sidecar`); `tick` asserts all
/// were taken. Who is killed, and why SIGKILL: `Supervisor.kill_sidecar`.
fn sidecar_kills_carry_out(state: *RunState) void {
    while (state.server.sidecar_kill_take()) |pid| {
        const supervising = if (state.supervisor) |*sup| sup else null;
        Supervisor.kill_sidecar(state.os, supervising, pid, .server_asked);
    }
}

/// The signal that asked a server that runs its sidecars to stop
/// (SIGTERM, SIGINT), 0 for none: set by the handler, read by the loop
/// (`stop_signal_check`). The handler only stores it: nothing else is
/// safe in a signal handler.
var stop_signal = std.atomic.Value(u8).init(0);

fn stop_signal_store(signal: c_int) callconv(.C) void {
    stop_signal.store(@intCast(signal), .release);
}

/// A server that starts its sidecars stops them as it stops: each
/// process group killed and its leader reaped (`Supervisor.shutdown`).
/// Left to see their sockets close, as a sidecar does, one stuck in a
/// handler's loop would see nothing and run on with no server, and
/// under `tiger-web dev` every reload of the server would leave one.
/// The server has no shutdown procedure of its own: after its sidecars
/// it dies by the signal that came, as it did with none caught.
fn stop_signals_install() void {
    const action = std.posix.Sigaction{
        .handler = .{ .handler = stop_signal_store },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &action, null);
    std.posix.sigaction(std.posix.SIG.INT, &action, null);
}

fn stop_signal_check(state: *RunState) void {
    assert(state.supervisor != null);
    const signal: u6 = @intCast(stop_signal.load(.acquire));
    if (signal == 0) return;
    assert(signal == std.posix.SIG.TERM or signal == std.posix.SIG.INT);
    log.info("signal {d}: the sidecar processes are killed, then the server", .{signal});
    state.supervisor.?.shutdown();
    state.admin.deinit();
    const default = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    };
    std.posix.sigaction(signal, &default, null);
    std.posix.raise(signal) catch {};
    // A signal blocked, or ignored since: still stopped, as asked.
    std.process.exit(128 + @as(u8, signal));
}

const Command = union(enum) {
    start: StartArgs,
    trace: TraceArgs,
    schema: SchemaArgs,
    failures: FailuresArgs,
    replay: ReplayArgs,
    benchmark: BenchmarkArgs,

    pub const help =
        \\Usage:
        \\  tiger-web start     [options] [-- sidecar-command...]
        \\  tiger-web trace     --max=<size> :<port>
        \\  tiger-web schema    [--db=<path>] apply <file.sql>
        \\  tiger-web failures  [--calls] [--call=<n>] [--raw | --export=<file>]
        \\                      <db> [<reference>]
        \\  tiger-web replay    --handlers=<command> [--call=<n>]
        \\                      <db or record file> [<reference>]
        \\  tiger-web replay    --handlers=<command> --all <db or record file>
        \\  tiger-web replay    --handlers=<command> <file>.json
        \\  tiger-web benchmark [options]
        \\
        \\Runtime commands:
        \\  start      Run the server
        \\  trace      Attach to a running server, capture a Chrome Tracing file
        \\  schema     Apply SQL schema to the database
        \\  failures   The failure record beside <db> (<db>.failures; a path with
        \\             .failures in it, one moved aside too, is read as given):
        \\             every failure, newest first, and with --calls every call
        \\             recorded too (--failures-calls); with a reference (8 to 32
        \\             of its hex digits), its records in full, one per CALL
        \\             (--call=<n>: CALL n's only); --raw writes one record's
        \\             CALL then its answer to stdout (--call=<n> picks it when
        \\             there are several); --export=<file> copies its records to
        \\             a new file of the same format, which failures and replay
        \\             read as given; --export=<file>.json writes one record's
        \\             CALL as text to read and edit (--call=<n> when there are
        \\             several). Only reads: safe beside a running server
        \\  replay     The project's handlers, as they are now, given a record's
        \\             CALLs again (every CALL of the reference, or --call=<n>):
        \\             what they print, then whether they answer as recorded,
        \\             and what differs. Opens no database, applies nothing,
        \\             runs no worker. --handlers is the shell command that runs
        \\             them (tiger-web replay gives the TypeScript SDK's). Exit
        \\             0: every answer the recorded one; 1: one differs; 2:
        \\             refused, or the handlers could not answer. --all: every
        \\             record that can be replayed, oldest first, each CALL in
        \\             a process of its own, the handlers' output held back;
        \\             a line for each CALL that differs or is not answered
        \\             in 10 s (its process killed), then the counts
        \\             (replayed, same, different, skipped and why). Exit 2
        \\             also when nothing could be replayed. <file>.json: the
        \\             CALL a text says (failures --export=<file>.json, edited
        \\             or not), checked as outside input, encoded and given to
        \\             the handlers: what they print, then their answer
        \\             decoded. Exit 0: they answered; 1: they refused it (a
        \\             handler threw, or the SDK's limits); 2: the file was
        \\             refused, or the handlers could not answer
        \\  benchmark  Closed-loop HTTP load test; emits latency percentiles + throughput
        \\
        \\Development commands (via zig build):
        \\  zig build test       Simulation tests (correctness)
        \\  zig build unit-test  Unit tests
        \\  zig build bench      Primitive + pipeline benchmarks
        \\  zig build scan       Validate handler annotations
        \\  zig build fuzz       Fuzz testing
        \\
    ;
};

pub const StartArgs = struct {
    port: u16 = 3000,
    log_debug: bool = false,
    log_trace: bool = false,
    /// Only warnings and errors are logged.
    log_quiet: bool = false,
    trace: bool = false,
    @"trace-max": ?[]const u8 = null,
    sidecar: ?[]const u8 = null,
    db: [:0]const u8 = "tiger_web.db",
    /// Slots of the failure record, `<db>.failures`: each keeps one
    /// failure (`failure_record.zig`). 0 keeps none.
    failures: u32 = failure_record.slots_default,
    /// Keep each failure's CALL and answer, the user's input with
    /// them.
    failures_inputs: bool = false,
    /// Keep every CALL the sidecar answered, with its answer, not only
    /// failures: what replay gives the sidecar again. Implies
    /// `--failures-inputs`. `tiger-web dev` passes it, with
    /// `--failures=4096` (`failure_record.slots_development`).
    failures_calls: bool = false,
    /// Each failure page shows the failure's record under its message:
    /// the operation, stage, cause, what was applied, how long its CALL
    /// took, what the handler threw, and the commands that read and
    /// replay it. For development: `tiger-web dev` passes it, and no
    /// other flag implies it. Without it the page says only what is
    /// known and the reference (`docs/internal/decision-teapot.md`).
    failures_on_page: bool = false,
    /// Worker processes the supervisor starts with the command after
    /// `--`, beside the `sidecar_count` processes that answer requests:
    /// how many workers' runs go at once, since one runs one run at a
    /// time and no request handler. 1 to `worker_processes_max`; none is
    /// started for a project with no worker, whatever this says. Without
    /// `--` the server starts no process, and the worker processes are
    /// whichever connect with `TIGERWEB_ROLE=worker` (`tiger-web dev` starts two).
    workers: u8 = constants.worker_processes_default,
    /// Extended args after `--` are the sidecar command argv.
    @"--": void,
};

const TraceArgs = struct {
    max: []const u8,
    /// Positional args follow @"--" sentinel.
    @"--": void,
    /// Positional: ":port" (e.g. ":3000")
    target: []const u8,
};

/// Closed-loop HTTP load test. Drives N persistent TCP connections
/// against a running server, issues `--requests` total operations
/// across them according to `--ops` weights, and prints per-metric
/// throughput + latency percentiles.
///
/// Output shape matches TB's `get_measurement` parser
/// (`docs/internal/decision-benchmark-tracking.md` DR-2):
///   `label = value unit`. Fed into `scripts/devhub.zig` when invoked
/// from CI on main.
///
/// **No warmup.** The initial `--warmup-seconds` flag was stripped
/// after Phase D.5 measured zero p50 delta on a cold DB (plan
/// speculated ≥20% reduction; actual 0%). Our system hits steady
/// state within the first few requests — SQLite prepared-statement
/// cache and TCP handshake complete too fast for warmup to shift the
/// histogram. Per TIGER_STYLE "don't design for hypothetical future
/// requirements": if a future workload reveals the need, add it back
/// then with observed data.
pub const BenchmarkArgs = struct {
    port: u16 = 3000,
    connections: u16 = 128,
    requests: u32 = 100_000,
    /// Operation-weight mix, e.g. `create_product:80,list_products:20`.
    /// Weights are relative; PRNG-driven selection per request so
    /// replay under the same seed is deterministic.
    ops: []const u8 = "create_product:80,list_products:20",
};

/// `tiger-web failures`: reads the failure record (`failures_command.zig`).
pub const FailuresArgs = struct {
    /// Write the record's CALL and answer, as bytes, to stdout.
    raw: bool = false,
    /// List the call records too, not only failures.
    calls: bool = false,
    /// The record of this CALL of the reference's operation, from 1.
    call: ?u8 = null,
    /// Copy the reference's records (or CALL `call`'s) to a new file of
    /// the record's format, to keep past the ring and replay later; or,
    /// to a name ending `.json`, write one record's CALL as text, to
    /// read, edit and replay (`call_text.zig`).
    @"export": ?[]const u8 = null,
    @"--": void,
    /// The database the record is beside, or the record's own file.
    db: []const u8,
    /// A record's reference, or at least 8 of its first hex digits.
    reference: ?[]const u8 = null,
};

/// `tiger-web replay`: a record's CALLs given to the project's handlers
/// again (`replay_command.zig`).
pub const ReplayArgs = struct {
    /// The shell command that runs the project's handlers for replay,
    /// from the project's directory. The CLI gives the TypeScript SDK's.
    handlers: ?[]const u8 = null,
    /// Replay only this CALL of the reference's operation, from 1.
    call: ?u8 = null,
    /// Replay every record that can be replayed, each CALL in a process
    /// of its own (`replay_command.run_all`): the determinism check of a
    /// whole session or test run.
    all: bool = false,
    @"--": void,
    /// The database the record is beside, a record's own file (one
    /// `failures --export` made), or a CALL as text (a name ending
    /// `.json`, one `failures --export=<file>.json` made).
    path: []const u8,
    /// A record's reference, or at least 8 of its first hex digits. Not
    /// needed for a file that holds one reference's records.
    reference: ?[]const u8 = null,
};

pub const SchemaArgs = struct {
    db: [:0]const u8,
    /// Positional: subcommand (apply/reset) + file path
    @"--": void,
    action: []const u8, // "apply" or "reset"
    file: []const u8, // "schema.sql"
};
