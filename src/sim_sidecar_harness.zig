//! The sidecar simulation's harness, for the test files `sim_sidecar.zig`
//! imports: the simulated sidecar, `TestHarness`, and the helpers the
//! tests of more than one subject use.

const std = @import("std");
const paths = @import("framework/testing/paths.zig");
const stdx = @import("stdx");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const App = @import("app.zig");
const Storage = App.Storage;
const ServerType = @import("framework/server.zig").ServerType;
const PRNG = @import("stdx").PRNG;
const time_mod = @import("framework/time.zig");
const init_time = time_mod.init_time;
const auth = @import("framework/auth.zig");
pub const SimIO = @import("sim_io.zig").SimIO;
const SimOS = @import("sim_os.zig").SimOS;
const supervisor_framework = @import("framework/supervisor.zig");
pub const Supervisor = supervisor_framework.SupervisorType(SimOS);
pub const Supervision = @import("framework/supervision.zig").SupervisionType(Server, Supervisor);
/// What a failure page says is known (`framework/failure_page.zig`):
/// the tests assert it from the response (`SimIO.HttpResponse.failure`).
pub const FailureOutcome = @import("framework/failure_page.zig").Outcome;
const build_wire_frame = @import("sim_io.zig").build_wire_frame;
const shm_process = @import("framework/shm_process.zig");
const shm_layout = @import("framework/shm_layout.zig");
const marks = @import("framework/marks.zig");
const http = @import("framework/http.zig");
const kissly = @import("framework/kissly.zig");
const wal_framework = @import("framework/wal.zig");
const EntryHeader = wal_framework.EntryHeader;
const revocations = @import("framework/revocations.zig");
const failure_record = @import("framework/failure_record.zig");
const failure_page = @import("framework/failure_page.zig");
const call_text = @import("call_text.zig");
const CallText = call_text.CallTextType(call_text.ProjectType(App));
const checksum = @import("framework/checksum.zig").checksum;
const pd = @import("framework/pending_dispatch.zig");

/// A request that takes two round trips: `POST /orders`, whose handler
/// builds its queries from the request (the order's items), so the
/// project file has no queries the server could run ahead of it. A
/// mutation. A path the route table does not hold never reaches a
/// sidecar: the server answers it as unmapped.
pub const two_trips_path = "/orders";

comptime {
    const operation = App.Operation.create_order;
    assert(App.prefetch_specs[@intFromEnum(operation)] == null);
    assert(operation.is_mutation());
}

/// What the server under test expects in READY.
pub const registry_checksum_compiled = protocol.registry_checksum(App.Operation);
/// The build the server under test is of: what READY must state.
pub const build_digest_compiled: u128 = App.build_digest;

/// The engine's build of the server under test (`App.engine_build`), as
/// a call states it: the header line every engine's request here sends.
pub const engine_build_header = std.fmt.comptimePrint(
    "Kissly-Build: {x:0>32}\r\n",
    .{App.engine_build},
);

/// What a simulated sidecar's READY says, where a test makes it say
/// otherwise than the server under test expects.
pub const ReadyOptions = struct {
    registry_checksum: u32 = registry_checksum_compiled,
    build_digest: u128 = build_digest_compiled,
    version: u16 = protocol.protocol_version,
    /// What the process runs: a request process, unless it is one of
    /// the harness's worker processes (`SimWorkerProcess`).
    role: protocol.ProcessRole = .requests,
};

pub const Server = ServerType(App, SimIO, Storage);
const constants = @import("framework/constants.zig");
const StateMachine = App.StateMachineWithType(Storage);
const Trace = @import("trace.zig");

const test_key: *const [auth.key_length]u8 = "tiger-web-test-key-0123456789ab!";

// =====================================================================
// SimSidecar — deterministic sidecar process simulator
// =====================================================================

const ShmBus = @import("framework/shm_bus.zig").SharedMemoryBusType(.{
    .slot_count = @import("build_options").pipeline_slots,
});

/// The worker the lifecycle tests dispatch. Its run is played by the
/// test, in the worker region (`TestHarness.worker_answer`); what its
/// end submits runs in the simulated request process.
pub const worker_operation: App.Operation = .charge_payment;
pub const worker_name = @tagName(worker_operation);
/// A second worker, for a handler that dispatches two and for a
/// submitted operation that dispatches another. Its failure operation
/// is the first's (`sim_sidecar_project.zig`, `worker_failures`).
pub const worker_operation_second: App.Operation = .send_order_email;
pub const worker_name_second = @tagName(worker_operation_second);

/// What a run of the worker submits when it fails: its `// failed`
/// operation, given `{ "worker", "ended", "data" }`.
pub const worker_failure_operation: App.Operation = App.worker_failure(worker_operation);
/// An operation the worker's body names, that no request reaches.
pub const worker_named: App.Operation = named: {
    for (App.worker_operations[@intFromEnum(worker_operation)]) |operation| {
        if (operation != worker_named_routed) break :named operation;
    }
    @compileError("the simulation's worker names no operation but its routed one");
};
/// An operation the worker's body names that a request also reaches,
/// by `POST /products` (`sim_sidecar_project.zig`).
pub const worker_named_routed: App.Operation = native_project.worker_named_routed;

comptime {
    assert(worker_operation.is_worker());
    assert(worker_operation_second.is_worker());
    assert(worker_operation != worker_operation_second);
    assert(App.worker_names(worker_operation, worker_named));
    assert(App.worker_names(worker_operation, worker_named_routed));
    assert(worker_named != worker_named_routed);
    assert(!App.worker_names(worker_operation, worker_failure_operation));
    // Two workers, one failure operation (rule 4).
    assert(App.worker_failure(worker_operation_second) == worker_failure_operation);
    for ([_]App.Operation{ worker_named, worker_named_routed, worker_failure_operation }) |op| {
        assert(App.is_submitted(op));
        assert(op.is_mutation());
    }
}

/// How many worker processes the harness starts beside its request
/// process, when it has a log (`TestHarness.connect_sidecar`): two, so
/// that one run can be out while another process is idle, and a test
/// of the processes being full needs only two runs.
pub const sim_worker_processes = 2;
/// The supervisor's places: the request processes, then the workers.
pub const supervised_places = App.sidecar_count + sim_worker_processes;
/// What the simulated handler dispatches: an id and a JSON body
/// (`pending_dispatch.dispatch_args_id_size`).
pub const worker_dispatch_id: u128 = 0x0f0e0d0c0b0a09080706050403020100;
pub const worker_dispatch_body = "{\"amount\":1299}";
pub const worker_dispatch_args =
    std.mem.toBytes(std.mem.nativeToLittle(u128, worker_dispatch_id)) ++ worker_dispatch_body;

/// The one operation with a native handler, which dispatches the same
/// worker with the same id and body from Zig.
const native_project = @import("project");
pub const native_operation: App.Operation = native_project.native_operation;
pub const native_script = native_project.native_script;
pub const native_path = "/orders/aabbccdd11223344aabbccdd11223344/cancel";

comptime {
    assert(native_project.native_worker_operation == worker_operation);
    assert(native_project.native_dispatch_id == worker_dispatch_id);
    assert(std.mem.eql(
        u8,
        std.fmt.comptimePrint("{{\"amount\":{d}}}", .{native_project.native_amount}),
        worker_dispatch_body,
    ));
}

/// A CALL of an operation a worker's end submitted, as the simulated
/// request process received it: its `submitted_prefetch` (no rows), or
/// its `handle_render` (no route, no visitor; the rows of its
/// prefetch's queries).
pub const SubmittedSeen = struct {
    operation: App.Operation,
    id: u128,
    body_buf: [App.body_max]u8,
    body_len: u16,
    row_set_count: u8,
    rows_buf: [rows_max]u8,
    rows_len: u16,

    const rows_max = 1024;

    pub fn body(seen: *const SubmittedSeen) []const u8 {
        return seen.body_buf[0..seen.body_len];
    }

    pub fn rows(seen: *const SubmittedSeen) []const u8 {
        return seen.rows_buf[0..seen.rows_len];
    }
};

/// A cron's handle_render CALL as the simulated sidecar received it.
pub const CronSeen = struct {
    operation: App.Operation,
    now_ms: i64,
    /// The run's seed: an operation of its own.
    seed: [32]u8,
    slot: u8,
    id: u128,
    /// Whether the CALL carried a route section, and the bytes of its
    /// body: a cron's has neither.
    routed: bool,
    body_len: u16,
    row_set_count: u8,
    rows_buf: [rows_max]u8,
    rows_len: u16,

    const rows_max = 512;

    pub fn rows(seen: *const CronSeen) []const u8 {
        return seen.rows_buf[0..seen.rows_len];
    }
};

/// How the simulated sidecar answers a cron's CALL.
pub const CronAnswer = enum {
    /// The handle ran: status ok, with `cron_write_sql` and
    /// `cron_dispatch_name` if set, and `cron_page` (none by default).
    ok,
    /// Flagged a failure, as when the handler threw.
    fails,
    /// One byte long, too short for a status. No correct sidecar.
    violation,
    /// No answer at all: the handler never returns.
    silent,
};

/// Each simulated request process's own copies of its CALLs, one per
/// slot, so that what a test keeps of a CALL's arguments (`rows_seen`,
/// `route_seen`) lasts until that slot's next CALL, as the request
/// area did. Test-only, and the simulator runs one harness at a time:
/// one per place (`SimSidecar.init`'s `place`).
var sim_call_bufs: [2][ShmBus.slot_count][protocol.frame_max]u8 = undefined;

pub const SimSidecar = struct {
    io: *SimIO,
    /// The simulated OS its process runs in (`SimOS`).
    os: *SimOS,
    shm_bus: *ShmBus,
    slot: usize,
    listen_fd: SimIO.fd_t,

    /// What the process keeps of each SHM slot (rule H): the last
    /// assignment it judged, and the last request it ran.
    holders: [ShmBus.slot_count]shm_process.Holder,
    /// The assignment of the CALL being answered (`tick`), and the
    /// process's own copy of its frame: handler code reads no shared
    /// memory.
    answering: u64 = 0,
    call_bufs: *[ShmBus.slot_count][protocol.frame_max]u8,

    /// Enabled — cleared on disconnect, set on connect.
    /// When disabled, tick is a no-op (simulates dead sidecar).
    enabled: bool,

    /// Count of CALLs processed. Tests use this to detect pipeline
    /// progress (e.g., wait until handle CALL is done before
    /// injecting a fault during render).
    calls_processed: u32,

    /// When set, a handle_render RESULT for a request (not for a
    /// submitted operation) carries one worker dispatch with this name.
    dispatch_worker_name: ?[]const u8,

    /// When set along with `dispatch_worker_name`, the RESULT carries a
    /// second dispatch, after the first.
    dispatch_worker_name_second: ?[]const u8,

    /// When set, the next submitted operation's handle RESULT
    /// dispatches this worker. Once: cleared when used, or two workers
    /// whose operations dispatch each other would never end.
    submitted_dispatch_name: ?[]const u8,

    /// When set, every handle_render RESULT carries this one SQL write,
    /// whatever the operation.
    write_sql: ?[]const u8,

    /// When set along with `write_sql`, the RESULT carries this as a
    /// second SQL write, after the first.
    write_sql_second: ?[]const u8,

    /// When set, `write_sql` goes only in the answers of mutations: a
    /// stream's test writes while its stream's reads are answered.
    writes_mutations_only: bool,

    /// When set, a route_prefetch RESULT declares this one prefetch
    /// query (mode `query_all`), with no parameters unless
    /// `route_query_param` is set.
    route_query_sql: ?[]const u8,
    /// Whether that query is declared for one row (`db.query`), not for
    /// a list.
    route_query_one: bool,

    /// When set along with `route_query_sql`, the query declared has
    /// this one text parameter.
    route_query_param: ?[]const u8,

    /// When set, the parameter's length says 100 bytes more than
    /// follow it. No correct sidecar does this.
    route_query_param_cut: bool,

    /// When set, a route_prefetch RESULT carries exactly these bytes as
    /// its declarations (queries and keys), after the body: a test's
    /// own (`Declarations`), correct or not.
    route_declarations: ?[]const u8,

    /// When set, a route result for `GET /products?q=...` is the
    /// TypeScript example's search: `list_products`, the body its
    /// `route` returns, and the one query its `prefetch` declares.
    route_search: bool,

    /// When set, a route_prefetch RESULT (not a search's) returns
    /// these bytes as the data `route` built. Unset, the simulated
    /// `route` returns the request's body as its data, as a route that
    /// writes `data: JSON.parse(req.body)` does: its choice, not the
    /// framework's (a route that returns no data gives `{}`).
    route_body: ?[]const u8,

    /// When set, a route_prefetch RESULT names this operation in place
    /// of the one its path picks. No correct sidecar names a worker's
    /// or a cron's.
    route_operation: ?App.Operation,

    /// The body of the last handle_render CALL for a request: a slice
    /// of the CALL in its SHM slot, good until the slot carries another
    /// CALL.
    body_seen: ?[]const u8,

    /// The row set count of the last handle_render CALL for a request:
    /// how many of its prefetch's queries the server ran and sent.
    row_sets_seen: ?u8,

    /// The row sets of that CALL, after their count: a slice of the
    /// CALL in its SHM slot, good until the slot carries another CALL.
    rows_seen: ?[]const u8,

    /// When set, a handle_render RESULT is one byte long: too short to
    /// hold a status. No correct sidecar does this.
    handle_result_cut_short: bool,

    /// When set, a request's RESULT (route_prefetch or handle_render)
    /// is sent as a frame on the process's control socket, and its
    /// CALL is left unanswered in shared memory. A request process says
    /// one thing on its socket, its READY: no correct sidecar does this.
    answer_on_socket: bool,

    /// When set, a handle_render RESULT (for a request, not a submitted
    /// operation) carries exactly these bytes as its data, in place
    /// of the answer this sidecar builds: a test's own answer, correct
    /// or not (`Answer`).
    handle_result_data: ?[]const u8,

    /// The id this process gives in READY: the one its supervisor
    /// started it with (`TIGERWEB_PROCESS`), taken by the harness each
    /// time the supervisor starts its place again
    /// (`TestHarness.actors_follow`); 0 before.
    process: u64,
    /// The simulated process that is this sidecar (`SimOS`), by its
    /// serial: the supervisor's child, or what it started, which
    /// connects (`TestHarness.actor_descendant`); 0 before the first.
    os_serial: u64,
    /// The pid that process had when it connected: what the kernel
    /// recorded for its connection, whose group is read at accept
    /// (`TestHarness.peer_group_of_client`).
    connected_pid: std.posix.pid_t,
    /// Its place among the supervisor's processes.
    place: u8,
    /// The fingerprint of the code it states in READY: one of its own
    /// per sidecar, so records name the process that answered. A test
    /// sets another before a READY to stand for edited handlers.
    handlers_fingerprint: u128,

    /// When set, a handle_render RESULT is flagged a failure, as when
    /// the handler threw, and still carries everything a success
    /// would: the writes and the dispatches. A correct sidecar sends
    /// none of that with a failure; the server must not read it.
    handle_fails: bool,

    /// When set, a failure flag (`handle_fails`, `route_prefetch_fails`)
    /// carries this text, as the SDK's (`[phase] .operation: why`).
    fail_text: ?[]const u8,
    /// The class a failure flag carries before its text (protocol 26),
    /// `threw` unless a test sets another; null: none at all, a failure
    /// no correct sidecar answers (`failure_data`).
    fail_class: ?protocol.FailureClass,

    /// The last CALL this sidecar read and the RESULT it wrote for it,
    /// by checksum and length: what a failure record keeps of them.
    call_last_checksum: u128,
    call_last_len: u32,
    answer_last_checksum: u128,
    answer_last_len: u32,
    /// Every CALL run, in order, with the answer written for it (a
    /// length of zero when none was): the frames a call record keeps,
    /// by checksum and length.
    frames_seen: [frames_seen_max]FramesSeen,
    frames_seen_count: u32,

    /// As `handle_fails`, for a submitted operation's handle RESULT.
    submitted_fails: bool,
    /// When set, a submitted_prefetch RESULT is flagged a failure, as
    /// when the operation's prefetch threw.
    submitted_prefetch_fails: bool,
    /// When set, a submitted_prefetch RESULT carries exactly these
    /// bytes as its declarations (queries and keys); otherwise none
    /// (`[0][0]`): a test's own, correct or not (`Declarations`).
    submitted_declarations: ?[]const u8,
    /// When set, a submitted operation's handle_render CALL is taken
    /// and never answered, as a handle that never returns: the
    /// server's time limit ends it. Counted in `submitted_handle_calls`.
    submitted_silent: bool,

    /// When set, a route_prefetch RESULT is flagged a failure, as when
    /// a prefetch threw, and still carries the route result. The
    /// server must not read it.
    route_prefetch_fails: bool,

    /// When set, a dispatch carries these bytes as its args in place
    /// of `worker_dispatch_args`. No correct sidecar sends args
    /// without an id.
    dispatch_args_override: ?[]const u8,
    /// When set, a request's second dispatch carries these args in
    /// place of the first's: two dispatches of one entry told apart by
    /// their data (`worker_lifecycle_fuzz.zig`, I5).
    dispatch_args_second_override: ?[]const u8,
    /// When set, the dispatch a submitted operation's handle makes
    /// (`submitted_dispatch_name`) carries these args.
    submitted_dispatch_args: ?[]const u8,
    /// Every submitted operation's handle RESULT dispatches this many
    /// workers (0 to 2: `worker_name`, then `worker_name_second`), each
    /// with data of its own (`post` from `submitted_fan_out_post`, `i`
    /// its place): a chain of workers, or a fan-out. Unlike
    /// `submitted_dispatch_name`, kept when used: what the handle of a
    /// project's named operation does every time it runs.
    submitted_fan_out: u8,
    submitted_fan_out_post: u64,
    submitted_fan_out_args: [2][128]u8,
    /// The answers sent under `submitted_fan_out` with two dispatches:
    /// a count its reader takes and zeroes.
    submitted_fan_outs: u64,
    /// When set, the handle of a worker's failure operation writes its
    /// body into `worker_failures_seen` (first of its writes, in its
    /// transaction): the failure, recorded as an application records
    /// it, once per commit (`worker_lifecycle_fuzz.zig`, I5). The
    /// table, with no unique constraint, is the test's to create.
    submitted_failure_rows: bool,

    /// Count of submitted_prefetch CALLs: operations a worker's end
    /// submitted, at their first trip. The last of them, and the
    /// operations of the first few, in order.
    submitted_prefetch_calls: u32,
    submitted_prefetch_last: ?SubmittedSeen,
    submitted_operations: [submitted_operations_max]App.Operation,
    /// Count of the handle_render CALLs of submitted operations (no
    /// route, no visitor), answered or not, and the last of them.
    submitted_handle_calls: u32,
    submitted_handle_last: ?SubmittedSeen,

    /// Which CALLs this sidecar answers with `route_declined`, as a
    /// handler whose `route` returned null would.
    route_decline: RouteDecline,

    /// The route section of the last handle_render CALL: the request's
    /// method and path when the server asks the sidecar to run the
    /// handler's `route`, null when the route was already applied.
    route_seen: ?RouteSeen,

    /// The operation's time, visitor and user each CALL carried
    /// (`protocol.operation_context_size`), with its function and slot:
    /// the first `call_times_max` CALLs, in the order they were run.
    /// `call_times_count` counts every CALL, past the first too.
    call_times: [call_times_max]CallTime,
    call_times_count: u32,

    /// When set, a request's CALL (not a submitted one's or a cron's) from
    /// this visitor is taken and never answered, as a handler that
    /// never returns: the server's time limit ends it. Counted in
    /// `hang_calls`. Other CALLs are answered: the simulation's sidecar
    /// is not blocked by one that hangs, as Node is.
    hang_visitor: ?u128,
    hang_calls: u32,

    /// Cron runs: handle_render CALLs for a cron's operation. Counted
    /// and recorded apart from a request's CALLs (none of the fields
    /// above sees them): the crons run once after every READY
    /// (`TestHarness.connect_sidecar`), and from then on as their
    /// intervals say, in tests that are not about them too.
    cron_calls_processed: u32,
    /// The first `cron_seen_max` of them, in the order they were run.
    cron_seen: [cron_seen_max]CronSeen,
    /// When set, the three below apply to this cron's CALLs only, and
    /// another cron's are answered `.ok` with nothing in them: a test
    /// of one cron is not disturbed by the other's runs.
    cron_operation: ?App.Operation,
    /// How the next cron CALLs are answered.
    cron_answer: CronAnswer,
    /// When set, a cron's answer carries this one SQL write.
    cron_write_sql: ?[]const u8,
    /// When set, a cron's answer dispatches this worker.
    cron_dispatch_name: ?[]const u8,
    /// The last cron CALL, past the first `cron_seen_max` too.
    cron_last: ?CronSeen,
    /// What each CALL was for, the first `calls_order_max` of every
    /// kind together, in the order they were run.
    calls_order: [calls_order_max]CallFor,
    calls_order_count: u32,

    /// The session change a request's handle answer carries
    /// (`build_handle_result`); a submitted operation's and a cron's
    /// carry their own, which no correct sidecar sends.
    session: App.SessionChange,
    submitted_session: App.SessionChange,
    cron_session: App.SessionChange,

    /// The page a request's handle answer carries (`build_handle_result`):
    /// a stream's test changes it to see a re-render sent.
    page: []const u8,
    /// A request's render's whole list, encoded (`[count]` then per item
    /// `[kind][len: u32 BE][bytes]`), in place of `page`: the engine's
    /// tests answer js and signals items, and markup in several.
    items: ?[]const u8 = null,
    /// Each answer's page numbered by the CALLs answered before it,
    /// `<div>sim N</div>`, in place of `page`: a test of order tells
    /// one answer from another.
    page_numbered: bool = false,
    /// The page a submitted operation's answer and a scripted cron's
    /// carry: none, as a correct sidecar sends. A test sets one to see
    /// it refused.
    submitted_page: []const u8,
    cron_page: []const u8,

    const call_times_max = 32;
    const cron_seen_max = 8;
    const calls_order_max = 32;
    const submitted_operations_max = 4;

    pub const CallFor = enum { request, submitted, cron };

    pub const CallTime = struct {
        function: Function,
        slot: u8,
        now_ms: i64,
        visitor: u128,
        user: u128,
        /// The operation's seed (`handler_random.zig`).
        seed: [32]u8,
        /// The order of dispatch the CALL stated (`http.Dispatch`).
        dispatch: http.Dispatch,
    };

    pub const Function = enum { handle_render, route_prefetch, submitted_prefetch };

    const handlers_fingerprint_first: u128 = 0xf1f2_0000_0000_0000_0000_0000_0000_5100;

    /// The first `post` of a fan-out's data (`submitted_fan_out`): past
    /// any a test or fuzzer counts from 1, so that no two dispatches
    /// name the same data.
    pub const submitted_fan_out_post_first: u64 = 1 << 40;

    const RouteDecline = enum {
        never,
        /// Every CALL that asks for `route`: route_prefetch, and a
        /// handle_render that carries a route section.
        routed,
        /// A handle_render that carries no route section. No correct
        /// sidecar does this: there is no route to decline.
        unrouted_handle_render,
        /// A handle_render that carries a route section is answered
        /// `rerouted`: the named operation's route declined, and the
        /// operation `build_route_result` picks accepted.
        reroute,
        /// A CALL that carries no route (route_prefetch, or the 2-RT
        /// handle_render) is answered `rerouted`. No correct sidecar
        /// does this.
        reroute_unrouted,
    };

    const RouteSeen = struct {
        /// The id the CALL carried: the one the server read from the
        /// path (`native_route`).
        id: u128,
        method: http.Method,
        path_buf: [path_max]u8,
        path_len: u16,
        /// What the server gave its own prefetch queries.
        params_buf: [params_max]u8,
        params_len: u16,

        /// A request line's path is at most a header's size.
        const path_max = http.max_header_size;
        const params_max = 256;

        pub fn params(seen: *const RouteSeen) []const u8 {
            return seen.params_buf[0..seen.params_len];
        }

        pub fn path(seen: *const RouteSeen) []const u8 {
            return seen.path_buf[0..seen.path_len];
        }
    };

    fn init(
        io: *SimIO,
        os: *SimOS,
        shm_bus: *ShmBus,
        slot: usize,
        listen_fd: SimIO.fd_t,
        place: u8,
    ) SimSidecar {
        return .{
            .io = io,
            .os = os,
            .shm_bus = shm_bus,
            .slot = slot,
            .listen_fd = listen_fd,
            .holders = @splat(.{}),
            .call_bufs = &sim_call_bufs[place],
            .enabled = false,
            .calls_processed = 0,
            .dispatch_worker_name = null,
            .dispatch_worker_name_second = null,
            .submitted_dispatch_name = null,
            .write_sql = null,
            .write_sql_second = null,
            .writes_mutations_only = false,
            .route_query_sql = null,
            .route_query_one = false,
            .route_query_param = null,
            .route_query_param_cut = false,
            .route_declarations = null,
            .route_search = false,
            .route_body = null,
            .route_operation = null,
            .body_seen = null,
            .row_sets_seen = null,
            .rows_seen = null,
            .handle_result_cut_short = false,
            .answer_on_socket = false,
            .handle_result_data = null,
            .handle_fails = false,
            .submitted_fails = false,
            .submitted_prefetch_fails = false,
            .submitted_declarations = null,
            .submitted_silent = false,
            .route_prefetch_fails = false,
            .fail_text = null,
            .fail_class = .threw,
            .call_last_checksum = 0,
            .call_last_len = 0,
            .answer_last_checksum = 0,
            .answer_last_len = 0,
            .frames_seen = undefined,
            .frames_seen_count = 0,
            .process = 0,
            .os_serial = 0,
            .connected_pid = 0,
            .place = place,
            .handlers_fingerprint = handlers_fingerprint_first + slot,
            .dispatch_args_override = null,
            .dispatch_args_second_override = null,
            .submitted_dispatch_args = null,
            .submitted_fan_out = 0,
            .submitted_fan_out_post = submitted_fan_out_post_first,
            .submitted_fan_out_args = undefined,
            .submitted_fan_outs = 0,
            .submitted_failure_rows = false,
            .submitted_prefetch_calls = 0,
            .submitted_prefetch_last = null,
            .submitted_operations = undefined,
            .submitted_handle_calls = 0,
            .submitted_handle_last = null,
            .route_decline = .never,
            .route_seen = null,
            .call_times = undefined,
            .call_times_count = 0,
            .hang_visitor = null,
            .hang_calls = 0,
            .cron_calls_processed = 0,
            .cron_seen = undefined,
            .cron_operation = null,
            .cron_answer = .ok,
            .cron_write_sql = null,
            .cron_dispatch_name = null,
            .cron_last = null,
            .calls_order = undefined,
            .calls_order_count = 0,
            .session = .none,
            .submitted_session = .none,
            .cron_session = .none,
            .page = "<div>sim</div>",
            .submitted_page = "",
            .cron_page = "",
        };
    }

    /// Connect the sidecar to the server's sidecar bus (control channel).
    /// Also enables SHM polling. The caller must run ticks for the
    /// accept to complete, then call inject_ready().
    pub fn connect(self: *SimSidecar) void {
        assert(!self.io.clients[self.slot].connected);
        // Only a process that runs connects: its pid is what the kernel
        // records for the connection.
        self.connected_pid = self.os.running(self.os_serial).?.pid;
        self.io.connect_client(self.slot, self.listen_fd);
        self.enabled = true;
    }

    /// Inject the READY handshake frame over the Unix socket.
    /// Call after the bus has accepted the connection.
    pub fn inject_ready(self: *SimSidecar) void {
        self.inject_ready_with(.{});
    }

    /// READY as sent by a sidecar built from the registry with this
    /// checksum.
    pub fn inject_ready_with_checksum(self: *SimSidecar, registry_checksum: u32) void {
        self.inject_ready_with(.{ .registry_checksum = registry_checksum });
    }

    /// READY as sent by a sidecar built from the registry, in the build
    /// and announcing the protocol version, that the options say.
    pub fn inject_ready_with(self: *SimSidecar, options: ReadyOptions) void {
        var ready_payload: [protocol.ready_frame_size]u8 = undefined;
        protocol.build_ready_frame(
            &ready_payload,
            options.registry_checksum,
            self.process,
            self.handlers_fingerprint,
            options.build_digest,
            options.role,
        );
        std.mem.writeInt(u16, ready_payload[1..3], options.version, .big);
        var wire_buf: [8 + protocol.ready_frame_size]u8 = undefined;
        const wire = build_wire_frame(&wire_buf, &ready_payload);
        self.io.inject_bytes(self.slot, wire);
    }

    pub fn disconnect(self: *SimSidecar) void {
        self.io.disconnect_client(self.slot);
        self.enabled = false;
    }

    /// Another process was started in this one's place, with id
    /// `process` (`TestHarness.actors_follow`). Unlike a connection that
    /// drops, a new process remembers nothing: it has seen no CALL, so
    /// whatever CALL the shared memory still holds looks new to it. The
    /// real sidecar keeps what it has seen in process memory
    /// (`lastSeenSeqs`, shm_client.ts).
    fn process_new(self: *SimSidecar, process: u64, os_serial: u64) void {
        assert(!self.enabled);
        assert(!self.io.clients[self.slot].connected);
        assert(process != 0);
        assert(process != self.process);
        self.holders = @splat(.{});
        self.process = process;
        self.os_serial = os_serial;
    }

    /// Process one tick. Scans SHM slots for new CALLs (assignment
    /// changed), parses them, builds RESULTs, writes back to SHM.
    /// Same model as the real TS sidecar: poll SHM, not Unix socket.
    pub fn tick(self: *SimSidecar) void {
        if (!self.enabled) return;
        const region = self.shm_bus.region orelse return;

        for (&region.slots, &self.holders, 0..) |*shm_slot, *holder, slot_idx| {
            // A CALL is run by the process its slot names, as the real
            // sidecar does (shm.c, pollDispatch); one given up before it
            // ran is finished with nothing as it is taken. The server
            // writes CALLs whole.
            const call_buf = &self.call_bufs[slot_idx];
            const taken = shm_process.call_take(shm_slot, holder, self.process, call_buf);
            const call = switch (taken) {
                .call => |call| call,
                .none, .other => continue,
                .finished => |why| {
                    assert(why == .cancelled);
                    continue;
                },
            };
            const request_len: u32 = @intCast(call.frame.len);

            // Parse and respond.
            self.call_last_checksum = checksum(call.frame);
            self.call_last_len = request_len;
            self.answering = call.assignment;
            self.process_call(call, shm_slot, @intCast(slot_idx));
            const answered = @atomicLoad(u64, &shm_slot.header.done, .seq_cst) == call.assignment;
            self.answering = 0;
            const answer_len: u32 = if (answered) shm_slot.header.response_len else 0;
            if (self.frames_seen_count < frames_seen_max) {
                self.frames_seen[self.frames_seen_count] = .{
                    .call_checksum = self.call_last_checksum,
                    .call_len = request_len,
                    .answer_checksum = checksum(shm_slot.response[0..answer_len]),
                    .answer_len = answer_len,
                };
            }
            self.frames_seen_count += 1;
        }
    }

    pub const frames_seen_max = 32;

    pub const FramesSeen = struct {
        call_checksum: u128,
        call_len: u32,
        answer_checksum: u128,
        answer_len: u32,
    };

    fn process_call(
        self: *SimSidecar,
        call: shm_process.Call,
        shm_slot: *ShmBus.SlotPair,
        slot_idx: u8,
    ) void {
        const request_id = call.request_id;
        const function = std.meta.stringToEnum(Function, call.name) orelse
            @panic("sim sidecar: a CALL for a function no sidecar has");
        // Every CALL the sidecar runs is an operation's, and starts with
        // its context: its time, and who is asking.
        const context = protocol.operation_context_read(call.args).?;
        const now_ms = context.now_ms;
        // Pair: the server takes a seed with every operation's slot;
        // the reader refuses a seed of zeros.
        assert(!std.mem.allEqual(u8, &context.seed, 0));
        const call_args = call.args[protocol.operation_context_size..];
        const cron = if (function == .handle_render) cron: {
            const operation: App.Operation =
                @enumFromInt(std.mem.readInt(protocol.OperationValue, call_args[0..2], .big));
            break :cron App.is_cron(operation);
        } else false;
        // An operation a worker's end submitted: its first trip, or its
        // handle_render, which names no visitor. One operation can be
        // both requested and submitted (`worker_named_routed`): the
        // visitor tells the two apart, as the SDK tells them.
        const submitted = !cron and
            (function == .submitted_prefetch or (function == .handle_render and
                context.visitor == 0));
        if (self.calls_order_count < calls_order_max) {
            self.calls_order[self.calls_order_count] = if (cron)
                .cron
            else if (submitted) .submitted else .request;
        }
        self.calls_order_count += 1;
        // A request has a visitor; a submitted operation and a cron
        // have no browser, and name nobody.
        const request = !cron and !submitted;
        assert((context.visitor != 0) == request);
        if (!request) assert(context.user == 0);
        // Pair: `Server.operation_context` states one only for a request.
        if (!request) assert(context.dispatch.page == 0);
        if (submitted) {
            const operation: App.Operation =
                @enumFromInt(std.mem.readInt(protocol.OperationValue, call_args[0..2], .big));
            assert(App.is_submitted(operation));
            assert(operation.is_mutation());
        }
        if (cron) {
            self.process_cron_call(request_id, call_args, &context, shm_slot, slot_idx);
            return;
        }
        if (self.call_times_count < call_times_max) {
            self.call_times[self.call_times_count] = .{
                .function = function,
                .slot = slot_idx,
                .now_ms = now_ms,
                .visitor = context.visitor,
                .user = context.user,
                .seed = context.seed,
                .dispatch = context.dispatch,
            };
        }
        self.call_times_count += 1;
        if (self.hang_visitor) |visitor| {
            if (context.visitor == visitor) {
                self.hang_calls += 1;
                return;
            }
        }
        if (submitted) {
            self.process_submitted_call(function, request_id, call_args, shm_slot);
            return;
        }
        const args = call_args;

        // Build RESULT data based on function name. As large as a
        // RESULT can be: some tests send more than the server holds.
        var data_buf: [protocol.frame_max]u8 = undefined;
        var data_pos: usize = 0;
        var flag: protocol.ResultFlag = .success;

        if (function == .handle_render) {
            // 1-RT combined: [status][session][writes][dispatches][html]
            // Args start with the operation. A worker's operation is
            // never run by this CALL: it runs in a worker process.
            assert(args.len >= 2);
            const operation: App.Operation =
                @enumFromInt(std.mem.readInt(protocol.OperationValue, args[0..2], .big));
            assert(!operation.is_worker());
            self.route_seen = route_section(args);
            const routed = self.route_seen != null;
            self.row_sets_seen = handle_render_row_set_count(args);
            self.rows_seen = handle_render_rows(args);
            self.body_seen = handle_render_body(args);
            flag = switch (self.route_decline) {
                .never => .success,
                .routed => if (routed) .route_declined else .success,
                .unrouted_handle_render => if (routed) .success else .route_declined,
                .reroute => if (routed) .rerouted else .success,
                .reroute_unrouted => if (routed) .success else .rerouted,
            };
            if (flag == .rerouted and routed) {
                const seen = &self.route_seen.?;
                const body = handle_render_body(args);
                data_pos = build_route_result(
                    &data_buf,
                    seen.method,
                    seen.path(),
                    body,
                    self.route_search,
                );
            }
            const dispatch_names = [2]?[]const u8{
                self.dispatch_worker_name,
                self.dispatch_worker_name_second,
            };
            if (dispatch_names[0] == null) assert(dispatch_names[1] == null);
            if (self.handle_fails) {
                assert(flag == .success);
                flag = .failure;
            }
            if (self.handle_result_data) |answer| {
                assert(flag == .success);
                assert(!self.handle_fails);
                assert(data_pos == 0);
                stdx.copy_disjoint(.exact, u8, data_buf[0..answer.len], answer);
                data_pos = answer.len;
            } else if (flag == .success or self.handle_fails) {
                const writes = !self.writes_mutations_only or operation.is_mutation();
                const args_first = self.dispatch_args_override orelse worker_dispatch_args;
                data_pos += build_handle_result(
                    data_buf[data_pos..],
                    self.session,
                    dispatch_names,
                    .{ args_first, self.dispatch_args_second_override orelse args_first },
                    if (writes) self.write_sql else null,
                    if (writes) self.write_sql_second else null,
                );
                // A request's render ran: its page is one html item, or
                // the list a test gave.
                if (self.items) |list| {
                    stdx.copy_disjoint(.exact, u8, data_buf[data_pos..][0..list.len], list);
                    data_pos += list.len;
                } else if (self.page_numbered) {
                    var page_buf: [32]u8 = undefined;
                    const page = std.fmt.bufPrint(&page_buf, "<div>sim {d}</div>", .{
                        self.calls_processed,
                    }) catch unreachable;
                    data_pos += protocol.items_write_page(data_buf[data_pos..], page);
                } else {
                    data_pos += protocol.items_write_page(data_buf[data_pos..], self.page);
                }
                if (self.handle_result_cut_short) data_pos = 1;
            }
        } else {
            assert(function == .route_prefetch);
            // Args: [method: u8][path_len: u16 BE][path][body_len: u16 BE][body]
            assert(args.len >= 5);
            const path_len = std.mem.readInt(u16, args[1..3], .big);
            const path = args[3..][0..path_len];
            const body_len = std.mem.readInt(u16, args[3 + path_len ..][0..2], .big);
            const body = args[3 + path_len + 2 ..][0..body_len];
            data_pos += build_route_result(
                &data_buf,
                @enumFromInt(args[0]),
                path,
                self.route_body orelse body,
                self.route_search,
            );
            if (self.route_operation) |operation| {
                const value = @intFromEnum(operation);
                std.mem.writeInt(protocol.OperationValue, data_buf[0..2], value, .big);
            }
            if (self.route_declarations) |declarations| {
                // In place of the two zero counts `build_route_result`
                // ends with.
                assert(self.route_query_sql == null);
                data_pos -= 2;
                stdx.copy_disjoint(
                    .exact,
                    u8,
                    data_buf[data_pos..][0..declarations.len],
                    declarations,
                );
                data_pos += declarations.len;
            }
            if (self.route_query_sql) |sql| {
                // Replace the two zero counts `build_route_result` ends
                // with: one query declaration, then its one key (none
                // after a cut parameter, which claims the rest).
                // [mode: 1][sql_len: u16 BE][sql][param_count: 1][params]
                data_pos -= 2;
                data_buf[data_pos] = 1; // query_count
                const mode: protocol.QueryMode = if (self.route_query_one) .query else .query_all;
                data_buf[data_pos + 1] = @intFromEnum(mode);
                std.mem.writeInt(u16, data_buf[data_pos + 2 ..][0..2], @intCast(sql.len), .big);
                data_pos += 4;
                stdx.copy_disjoint(.exact, u8, data_buf[data_pos..][0..sql.len], sql);
                data_pos += sql.len;
                if (self.route_query_param) |param| {
                    data_buf[data_pos] = 1; // param_count
                    data_buf[data_pos + 1] = @intFromEnum(protocol.TypeTag.text);
                    const past_the_end: usize = if (self.route_query_param_cut) 100 else 0;
                    const said: u16 = @intCast(param.len + past_the_end);
                    std.mem.writeInt(u16, data_buf[data_pos + 2 ..][0..2], said, .big);
                    data_pos += 4;
                    stdx.copy_disjoint(.exact, u8, data_buf[data_pos..][0..param.len], param);
                    data_pos += param.len;
                    if (!self.route_query_param_cut) {
                        data_pos += write_one_key(data_buf[data_pos..], mode);
                    }
                } else {
                    data_buf[data_pos] = 0; // param_count
                    data_pos += 1;
                    data_pos += write_one_key(data_buf[data_pos..], mode);
                }
            }
            flag = switch (self.route_decline) {
                .routed => .route_declined,
                .reroute_unrouted => .rerouted,
                .never, .unrouted_handle_render, .reroute => .success,
            };
            if (self.route_prefetch_fails) {
                assert(flag == .success);
                flag = .failure;
            }
        }

        // Build RESULT frame using protocol helper, write to SHM.
        var failure_buf: [failure_data_max]u8 = undefined;
        const data: []const u8 = if (flag == .route_declined)
            ""
        else if (flag == .failure)
            self.failure_data(&failure_buf, self.fail_text orelse data_buf[0..data_pos])
        else
            data_buf[0..data_pos];
        const pos = protocol.build_result(
            &shm_slot.response,
            request_id,
            flag,
            data,
        ) orelse return;

        const response_len: u32 = @intCast(pos);
        self.answer_last_checksum = checksum(shm_slot.response[0..response_len]);
        self.answer_last_len = response_len;
        if (self.answer_on_socket) {
            // Its slot's answer area holds the bytes, unannounced: the
            // server reads the area only once the process stores `done`
            // for the CALL (rule H), which it does not do here. The
            // slot stays the process's.
            self.socket_frame_send(shm_slot.response[0..response_len]);
        } else {
            shm_process.call_answer(shm_slot, self.answering, self.process, response_len);
        }

        self.calls_processed += 1;
    }

    /// Send `payload` as a frame on the process's control socket.
    fn socket_frame_send(self: *SimSidecar, payload: []const u8) void {
        assert(payload.len > 0);
        assert(self.io.clients[self.slot].connected);
        var wire_buf: [8 + 1024]u8 = undefined;
        assert(8 + payload.len <= wire_buf.len);
        self.io.inject_bytes(self.slot, build_wire_frame(&wire_buf, payload));
    }

    /// A cron's run: recorded, and answered as `cron_answer` says.
    fn process_cron_call(
        self: *SimSidecar,
        request_id: u64,
        args: []const u8,
        context: *const protocol.OperationContext,
        shm_slot: *ShmBus.SlotPair,
        slot_idx: u8,
    ) void {
        const rows = handle_render_rows(args);
        var seen: CronSeen = .{
            .operation = @enumFromInt(std.mem.readInt(protocol.OperationValue, args[0..2], .big)),
            .now_ms = context.now_ms,
            .seed = context.seed,
            .slot = slot_idx,
            .id = std.mem.readInt(u128, args[2..18], .little),
            .routed = route_len_read(args) > 0,
            .body_len = @intCast(handle_render_body(args).len),
            .row_set_count = handle_render_row_set_count(args),
            .rows_buf = undefined,
            .rows_len = @intCast(rows.len),
        };
        assert(rows.len <= CronSeen.rows_max);
        stdx.copy_disjoint(.exact, u8, seen.rows_buf[0..rows.len], rows);
        if (self.cron_calls_processed < cron_seen_max) {
            self.cron_seen[self.cron_calls_processed] = seen;
        }
        self.cron_last = seen;
        self.cron_calls_processed += 1;

        const scripted = if (self.cron_operation) |operation|
            operation == seen.operation
        else
            true;
        const answer: CronAnswer = if (scripted) self.cron_answer else .ok;
        var failure_buf: [failure_data_max]u8 = undefined;
        var data_buf: [protocol.frame_max]u8 = undefined;
        var data_pos: usize = 0;
        const flag: protocol.ResultFlag = switch (answer) {
            .silent => return,
            .fails => .failure,
            .ok, .violation => .success,
        };
        data_pos += build_handle_result(
            &data_buf,
            if (scripted) self.cron_session else .none,
            .{ if (scripted) self.cron_dispatch_name else null, null },
            .{ worker_dispatch_args, worker_dispatch_args },
            if (scripted) self.cron_write_sql else null,
            null,
        );
        const page = if (scripted) self.cron_page else "";
        data_pos += items_unrendered_write(data_buf[data_pos..], page);
        if (answer == .violation) data_pos = 1;
        const data = if (flag == .failure)
            self.failure_data(&failure_buf, data_buf[0..data_pos])
        else
            data_buf[0..data_pos];
        self.result_write(shm_slot, request_id, flag, data);
    }

    /// The most bytes of a failure's data the simulated sidecar writes:
    /// its class and a text past the limit the server reads
    /// (`protocol.failure_text_max`), so that a long one is cut there.
    const failure_data_max = 1 + protocol.failure_text_max + 64;

    /// A failure's data as the SDK writes it (protocol 26): the class
    /// byte (`fail_class`) and the text, cut to `failure_data_max`.
    fn failure_data(
        self: *const SimSidecar,
        buf: *[failure_data_max]u8,
        text: []const u8,
    ) []const u8 {
        const class = self.fail_class orelse {
            const len = @min(text.len, buf.len);
            stdx.copy_disjoint(.exact, u8, buf[0..len], text[0..len]);
            return buf[0..len];
        };
        buf[0] = @intFromEnum(class);
        const len = @min(text.len, buf.len - 1);
        stdx.copy_disjoint(.exact, u8, buf[1..][0..len], text[0..len]);
        return buf[0 .. 1 + len];
    }

    /// Write a RESULT into the slot and tell the server.
    fn result_write(
        self: *const SimSidecar,
        shm_slot: *ShmBus.SlotPair,
        request_id: u64,
        flag: protocol.ResultFlag,
        data: []const u8,
    ) void {
        const pos = protocol.build_result(&shm_slot.response, request_id, flag, data).?;
        shm_process.call_answer(shm_slot, self.answering, self.process, @intCast(pos));
    }

    /// The CALLs of an operation a worker's end submitted: its first
    /// trip, answered with its prefetch's declarations
    /// (`submitted_declarations`, none by default), and its
    /// handle_render, answered as a request's handle is, with what the
    /// `submitted_*` fields say. Recorded apart from a request's.
    fn process_submitted_call(
        self: *SimSidecar,
        function: Function,
        request_id: u64,
        args: []const u8,
        shm_slot: *ShmBus.SlotPair,
    ) void {
        var data_buf: [protocol.frame_max]u8 = undefined;
        var data_pos: usize = 0;
        var flag: protocol.ResultFlag = .success;
        switch (function) {
            .submitted_prefetch => {
                const seen = submitted_prefetch_parse(args);
                self.submitted_prefetch_last = seen;
                if (self.submitted_prefetch_calls < submitted_operations_max) {
                    self.submitted_operations[self.submitted_prefetch_calls] = seen.operation;
                }
                self.submitted_prefetch_calls += 1;
                const declarations = self.submitted_declarations orelse "\x00\x00";
                stdx.copy_disjoint(.exact, u8, data_buf[0..declarations.len], declarations);
                data_pos = declarations.len;
                if (self.submitted_prefetch_fails) flag = .failure;
            },
            .handle_render => {
                // No route: the server chose the operation, id and body.
                assert(route_section(args) == null);
                self.submitted_handle_last = submitted_handle_parse(args);
                self.submitted_handle_calls += 1;
                if (self.submitted_silent) return;
                var dispatch_names = [2]?[]const u8{ self.submitted_dispatch_name, null };
                self.submitted_dispatch_name = null;
                var dispatch_args = [2][]const u8{
                    self.submitted_dispatch_args orelse worker_dispatch_args,
                    self.submitted_dispatch_args orelse worker_dispatch_args,
                };
                // A one-time dispatch (`submitted_dispatch_name`) comes
                // first.
                const fan_out = self.submitted_fan_out > 0 and dispatch_names[0] == null;
                if (fan_out) self.submitted_fan_out_build(
                    &dispatch_names,
                    &dispatch_args,
                );
                var row_buf: [protocol.sql_max]u8 = undefined;
                const failure = failure_operation_is(self.submitted_handle_last.?.operation);
                const writes = if (self.submitted_failure_rows and failure) writes: {
                    assert(self.write_sql_second == null);
                    const row = failure_row_sql(&row_buf, self.submitted_handle_last.?.body());
                    break :writes [2]?[]const u8{ row, self.write_sql };
                } else [2]?[]const u8{ self.write_sql, self.write_sql_second };
                data_pos += build_handle_result(
                    &data_buf,
                    self.submitted_session,
                    dispatch_names,
                    dispatch_args,
                    writes[0],
                    writes[1],
                );
                data_pos += items_unrendered_write(data_buf[data_pos..], self.submitted_page);
                if (self.handle_result_cut_short) data_pos = 1;
                if (self.submitted_fails) flag = .failure;
            },
            .route_prefetch => unreachable, // A request's: it has a visitor.
        }
        var failure_buf: [failure_data_max]u8 = undefined;
        const data = if (flag == .failure)
            self.failure_data(&failure_buf, self.fail_text orelse data_buf[0..data_pos])
        else
            data_buf[0..data_pos];
        self.result_write(shm_slot, request_id, flag, data);
        const response_len = shm_slot.header.response_len;
        self.answer_last_checksum = checksum(shm_slot.response[0..response_len]);
        self.answer_last_len = response_len;
        self.calls_processed += 1;
    }

    /// The dispatches of a submitted operation's handle under
    /// `submitted_fan_out`: each names its own data, `post` counted
    /// from `submitted_fan_out_post_first` and `i` its place, in the
    /// shape `worker_lifecycle_fuzz.zig` reads (`dispatch_args`).
    fn submitted_fan_out_build(
        self: *SimSidecar,
        names: *[2]?[]const u8,
        args: *[2][]const u8,
    ) void {
        assert(self.submitted_fan_out >= 1);
        assert(self.submitted_fan_out <= 2);
        assert(names[0] == null);
        const names_fan_out = [2][]const u8{ worker_name, worker_name_second };
        const post = self.submitted_fan_out_post;
        self.submitted_fan_out_post += 1;
        self.submitted_fan_outs += @intFromBool(self.submitted_fan_out == 2);
        for (0..self.submitted_fan_out) |index| {
            const buf = &self.submitted_fan_out_args[index];
            const id_bytes = worker_dispatch_args[0..pd.dispatch_args_id_size];
            stdx.copy_disjoint(.exact, u8, buf[0..id_bytes.len], id_bytes);
            const data = std.fmt.bufPrint(
                buf[id_bytes.len..],
                "{{\"amount\":1299,\"post\":{d},\"i\":{d}}}",
                .{ post, index },
            ) catch unreachable;
            names[index] = names_fan_out[index];
            args[index] = buf[0 .. id_bytes.len + data.len];
        }
    }

    /// submitted_prefetch args, after the context:
    ///   [operation: u16 BE][id: 16 LE][body_len: u16 BE][body]
    /// and nothing after: no route, no rows.
    fn submitted_prefetch_parse(args: []const u8) SubmittedSeen {
        const fixed = 2 + 16 + 2;
        assert(args.len >= fixed);
        const body_len = std.mem.readInt(u16, args[18..20], .big);
        assert(args.len == fixed + body_len);
        assert(body_len <= App.body_max);
        var seen: SubmittedSeen = .{
            .operation = @enumFromInt(std.mem.readInt(protocol.OperationValue, args[0..2], .big)),
            .id = std.mem.readInt(u128, args[2..18], .little),
            .body_buf = undefined,
            .body_len = body_len,
            .row_set_count = 0,
            .rows_buf = undefined,
            .rows_len = 0,
        };
        stdx.copy_disjoint(.exact, u8, seen.body_buf[0..body_len], args[fixed..]);
        return seen;
    }

    /// A submitted operation's handle_render args: its operation, id
    /// and body, and the rows of its prefetch's queries.
    fn submitted_handle_parse(args: []const u8) SubmittedSeen {
        const body = handle_render_body(args);
        const rows = handle_render_rows(args);
        assert(body.len <= App.body_max);
        assert(rows.len <= SubmittedSeen.rows_max);
        var seen: SubmittedSeen = .{
            .operation = @enumFromInt(std.mem.readInt(protocol.OperationValue, args[0..2], .big)),
            .id = std.mem.readInt(u128, args[2..18], .little),
            .body_buf = undefined,
            .body_len = @intCast(body.len),
            .row_set_count = handle_render_row_set_count(args),
            .rows_buf = undefined,
            .rows_len = @intCast(rows.len),
        };
        stdx.copy_disjoint(.exact, u8, seen.body_buf[0..body.len], body);
        stdx.copy_disjoint(.exact, u8, seen.rows_buf[0..rows.len], rows);
        return seen;
    }

    /// Where the route section's method byte is in handle_render args:
    /// after the operation, the id and the section's length.
    const route_at = 2 + 16 + 2;

    fn route_len_read(args: []const u8) u16 {
        return std.mem.readInt(u16, args[route_at - 2 ..][0..2], .big);
    }

    /// The route section of handle_render args:
    ///   [operation: u16 BE][id: 16 bytes LE][route_len: u16 BE]
    ///   [method: u8][path: route_len - 1 bytes]
    /// Null when route_len is 0.
    fn route_section(args: []const u8) ?RouteSeen {
        assert(args.len >= route_at);
        const route_len = route_len_read(args);
        if (route_len == 0) return null;
        assert(route_len >= 2); // Method and a path of at least "/".
        assert(args.len >= route_at + route_len);
        const path = args[route_at + 1 ..][0 .. route_len - 1];
        assert(path[0] == '/');
        const params = handle_render_params(args);
        var seen: RouteSeen = .{
            .id = std.mem.readInt(u128, args[2..][0..16], .little),
            .method = @enumFromInt(args[route_at]),
            .path_buf = undefined,
            .path_len = @intCast(path.len),
            .params_buf = undefined,
            .params_len = @intCast(params.len),
        };
        stdx.copy_disjoint(.exact, u8, seen.path_buf[0..path.len], path);
        stdx.copy_disjoint(.exact, u8, seen.params_buf[0..params.len], params);
        return seen;
    }

    /// The query parameters of handle_render args, after the route
    /// section: what the server gave its own prefetch queries.
    fn handle_render_params(args: []const u8) []const u8 {
        const route_len = route_len_read(args);
        const params_at = route_at + route_len;
        const params_len = std.mem.readInt(u16, args[params_at..][0..2], .big);
        if (route_len == 0) assert(params_len == 0);
        if (route_len > 0) assert(params_len > 0);
        return args[params_at + 2 ..][0..params_len];
    }

    /// The request body of handle_render args, after the parameters.
    fn handle_render_body(args: []const u8) []const u8 {
        const route_len = route_len_read(args);
        const body_at = route_at + route_len + 2 + handle_render_params(args).len;
        const body_len = std.mem.readInt(u16, args[body_at..][0..2], .big);
        return args[body_at + 2 ..][0..body_len];
    }

    /// The row set count of handle_render args, after the body.
    fn handle_render_row_set_count(args: []const u8) u8 {
        const body = handle_render_body(args);
        const body_end = @intFromPtr(body.ptr) - @intFromPtr(args.ptr) + body.len;
        assert(body_end < args.len);
        return args[body_end];
    }

    /// The row sets of a handle_render CALL, after their count.
    fn handle_render_rows(args: []const u8) []const u8 {
        const body = handle_render_body(args);
        const body_end = @intFromPtr(body.ptr) - @intFromPtr(args.ptr) + body.len;
        assert(body_end < args.len);
        return args[body_end + 1 ..];
    }

    /// The keys of one query (mode `query_all`), named "k":
    /// [key_count: 1][key_len: 1]["k"][mode: 1].
    fn write_one_key(buf: []u8, mode: protocol.QueryMode) usize {
        buf[0] = 1; // key_count
        buf[1] = 1; // key_len
        buf[2] = 'k';
        buf[3] = @intFromEnum(mode);
        return 4;
    }

    /// The TypeScript example's list and search (`handlers/list_products.ts`):
    /// its prefetch's one query and the name it is returned under.
    const search_sql = "SELECT id, name, description, price_cents, inventory, version, " ++
        "active FROM products WHERE ?1 = '' OR (active = 1 AND name LIKE '%' || ?1 || '%') " ++
        "ORDER BY id LIMIT 50";
    const search_key = "products";

    /// Build route RESULT data matching parse_route_prefetch_result:
    ///   [operation: u16 BE][id: 16 bytes LE][body_len: u16 BE][body]
    ///   [query_count: u8 = 0][key_count: u8 = 0] — sim has no prefetch SQL
    /// but for `search`, a `GET /products?q=...` the TypeScript
    /// example's search accepts (`build_search_result`).
    fn build_route_result(
        buf: []u8,
        method: http.Method,
        path: []const u8,
        body: []const u8,
        search: bool,
    ) usize {
        assert(path.len > 0);
        // The path up to the query string picks the operation.
        const query_start = std.mem.indexOfScalar(u8, path, '?') orelse path.len;
        const path_only = path[0..query_start];
        const query = path[query_start..];
        if (search and method == .get and std.mem.eql(u8, path_only, "/products") and
            std.mem.startsWith(u8, query, "?q="))
        {
            return build_search_result(buf, query["?q=".len..]);
        }

        const op: App.Operation =
            if (method == .post and std.mem.eql(u8, path_only, "/products"))
                .create_product
            else if (method == .post and std.mem.eql(u8, path_only, "/orders"))
                .create_order
            else
                .list_products;

        var pos: usize = 0;
        std.mem.writeInt(protocol.OperationValue, buf[pos..][0..2], @intFromEnum(op), .big);
        pos += 2;
        @memset(buf[pos..][0..16], 0); // zero UUID
        pos += 16;
        // body_len prefix — parse_route_prefetch_result reads this.
        std.mem.writeInt(u16, buf[pos..][0..2], @intCast(body.len), .big);
        pos += 2;
        if (body.len > 0) {
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..body.len], body);
            pos += body.len;
        }
        // No SQL declarations — sim renders without prefetch. The
        // counts are still written, as the real sidecar writes them.
        buf[pos] = 0; // query_count
        pos += 1;
        buf[pos] = 0; // key_count
        pos += 1;
        return pos;
    }

    /// What the TypeScript example's list answers for `q` (taken as
    /// given, no percent-decoding): its `route` returns the zero id and
    /// the body {"query":q}, and its `prefetch` declares one query of
    /// all rows, with `q`, returned as "products".
    fn build_search_result(buf: []u8, q: []const u8) usize {
        var pos: usize = 0;
        std.mem.writeInt(
            protocol.OperationValue,
            buf[pos..][0..2],
            @intFromEnum(App.Operation.list_products),
            .big,
        );
        pos += 2;
        @memset(buf[pos..][0..16], 0);
        pos += 16;
        const body_head = "{\"query\":\"";
        const body_tail = "\"}";
        const body_len = body_head.len + q.len + body_tail.len;
        std.mem.writeInt(u16, buf[pos..][0..2], @intCast(body_len), .big);
        pos += 2;
        for ([_][]const u8{ body_head, q, body_tail }) |part| {
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..part.len], part);
            pos += part.len;
        }
        buf[pos] = 1; // query_count
        buf[pos + 1] = @intFromEnum(protocol.QueryMode.query_all);
        std.mem.writeInt(u16, buf[pos + 2 ..][0..2], search_sql.len, .big);
        pos += 4;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..search_sql.len], search_sql);
        pos += search_sql.len;
        buf[pos] = 1; // param_count
        buf[pos + 1] = @intFromEnum(protocol.TypeTag.text);
        std.mem.writeInt(u16, buf[pos + 2 ..][0..2], @intCast(q.len), .big);
        pos += 4;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..q.len], q);
        pos += q.len;
        buf[pos] = 1; // key_count
        buf[pos + 1] = search_key.len;
        pos += 2;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..search_key.len], search_key);
        pos += search_key.len;
        buf[pos] = @intFromEnum(protocol.QueryMode.query_all);
        pos += 1;
        return pos;
    }

    /// A session change in a RESULT's bytes, as a sidecar writes it
    /// (`protocol.SessionByte`): the byte, then the user when the byte
    /// names one. Returns the bytes written.
    pub fn session_write(buf: []u8, session: App.SessionChange) usize {
        const byte: protocol.SessionByte = switch (session) {
            .none => .none,
            .sign_in => .sign_in,
            .sign_out => .sign_out,
            .revoke => .revoke,
            .revoke_sign_in => .revoke_sign_in,
        };
        buf[0] = @intFromEnum(byte);
        const user: u128 = switch (session) {
            .none, .sign_out => return 1,
            .sign_in, .revoke, .revoke_sign_in => |user| user,
        };
        assert(protocol.SessionByte.names_user(byte));
        std.mem.writeInt(u128, buf[1..][0..protocol.session_user_size], user, .little);
        return 1 + protocol.session_user_size;
    }

    /// The items of an operation no render runs for (a cron's run, a
    /// submitted operation): none, as the SDK sends, or, for a test of
    /// the refusal, `page` as one html item.
    fn items_unrendered_write(buf: []u8, page: []const u8) usize {
        if (page.len > 0) return protocol.items_write_page(buf, page);
        buf[0] = 0;
        return 1;
    }

    /// Build handle RESULT data:
    /// [status_name_len: u16 BE]["ok"][session: 0 or 2, or 1, 3 or 4
    /// and the user: 16 LE][keep: 0][write_count: u8][rows: unstated
    /// each] then per write [sql_len: u16 BE][sql][param_count: 0]
    /// [dispatch_count: u8][name_len: u8][name][args_len: u16 BE][args]
    /// Whether `operation` is a worker's failure operation.
    fn failure_operation_is(operation: App.Operation) bool {
        for (std.enums.values(App.Operation)) |worker| {
            if (!worker.is_worker()) continue;
            if (App.worker_failure(worker) == operation) return true;
        }
        return false;
    }

    /// The write that records a failure operation's body
    /// (`submitted_failure_rows`): its body as a text literal.
    fn failure_row_sql(buf: []u8, body: []const u8) []const u8 {
        assert(std.mem.indexOfScalar(u8, body, '\'') == null);
        return std.fmt.bufPrint(
            buf,
            "INSERT INTO worker_failures_seen (body) VALUES ('{s}');",
            .{body},
        ) catch unreachable;
    }

    fn build_handle_result(
        buf: []u8,
        session: App.SessionChange,
        dispatch_names: [2]?[]const u8,
        dispatch_args: [2][]const u8,
        write_sql: ?[]const u8,
        write_sql_second: ?[]const u8,
    ) usize {
        var pos: usize = 0;
        const status_name = "ok";
        std.mem.writeInt(u16, buf[pos..][0..2], status_name.len, .big);
        pos += 2;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..status_name.len], status_name);
        pos += status_name.len;
        pos += session_write(buf[pos..], session);
        buf[pos] = 0; // keep: "ok" keeps nothing of its own
        pos += 1;
        if (write_sql == null) assert(write_sql_second == null);
        const write_count: u8 = @as(u8, @intFromBool(write_sql != null)) +
            @intFromBool(write_sql_second != null);
        buf[pos] = write_count;
        pos += 1;
        const rows_size = @as(usize, write_count) * protocol.rows_expectation_size;
        @memset(buf[pos..][0..rows_size], 0);
        pos += rows_size;
        for ([_]?[]const u8{ write_sql, write_sql_second }) |write| {
            const sql = write orelse continue;
            assert(sql.len > 0);
            std.mem.writeInt(u16, buf[pos..][0..2], @intCast(sql.len), .big);
            pos += 2;
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..sql.len], sql);
            pos += sql.len;
            buf[pos] = 0; // param_count = 0
            pos += 1;
        }
        const dispatch_count_pos = pos;
        buf[dispatch_count_pos] = 0;
        pos += 1;
        for (dispatch_names, dispatch_args) |dispatch_name, args| {
            const name = dispatch_name orelse continue;
            assert(name.len > 0);
            buf[dispatch_count_pos] += 1;
            buf[pos] = @intCast(name.len);
            pos += 1;
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..name.len], name);
            pos += name.len;
            std.mem.writeInt(u16, buf[pos..][0..2], @intCast(args.len), .big);
            pos += 2;
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..args.len], args);
            pos += args.len;
        }
        return pos;
    }
};

/// A worker process of the simulation: it connects, says READY as a
/// worker (`protocol.ProcessRole.worker`), and ends. What it runs is
/// played by the test in the worker region (`TestHarness.worker_answer`,
/// `worker_query`, `worker_stopped_answer`), as a worker host answers:
/// the bytes there are the test's. On a small client of the simulated
/// IO, from the last down: it reads and writes one frame, READY.
const SimWorkerProcess = struct {
    io: *SimIO,
    os: *SimOS,
    client: usize,
    listen_fd: SimIO.fd_t,
    /// The id it gives in READY: the one its supervisor started it
    /// with, taken each time its place is started again
    /// (`TestHarness.actors_follow`); 0 before.
    process: u64,
    /// The simulated process that is this worker process, and the pid
    /// it connected from, as `SimSidecar`'s.
    os_serial: u64,
    connected_pid: std.posix.pid_t,
    /// Its place among the supervisor's processes.
    place: u8,

    const handlers_fingerprint: u128 = 0xf1f2_0000_0000_0000_0000_0000_0000_7700;

    fn init(io: *SimIO, os: *SimOS, index: usize, listen_fd: SimIO.fd_t) SimWorkerProcess {
        assert(index < sim_worker_processes);
        comptime assert(SimIO.max_clients - sim_worker_processes >= SimIO.client_small_first);
        return .{
            .io = io,
            .os = os,
            .client = SimIO.max_clients - 1 - index,
            .listen_fd = listen_fd,
            .process = 0,
            .os_serial = 0,
            .connected_pid = 0,
            .place = @intCast(App.sidecar_count + index),
        };
    }

    fn connected(self: *const SimWorkerProcess) bool {
        return self.io.clients[self.client].connected;
    }

    fn connect(self: *SimWorkerProcess) void {
        assert(!self.connected());
        self.connected_pid = self.os.running(self.os_serial).?.pid;
        self.io.connect_client(self.client, self.listen_fd);
    }

    fn inject_ready(self: *SimWorkerProcess) void {
        var ready_payload: [protocol.ready_frame_size]u8 = undefined;
        protocol.build_ready_frame(
            &ready_payload,
            registry_checksum_compiled,
            self.process,
            handlers_fingerprint,
            build_digest_compiled,
            .worker,
        );
        var wire_buf: [8 + protocol.ready_frame_size]u8 = undefined;
        self.io.inject_bytes(self.client, build_wire_frame(&wire_buf, &ready_payload));
    }

    fn disconnect(self: *SimWorkerProcess) void {
        self.io.disconnect_client(self.client);
    }

    /// Its supervisor started another in its place, with id `process`
    /// (`TestHarness.actors_follow`).
    fn process_new(self: *SimWorkerProcess, process: u64, os_serial: u64) void {
        assert(!self.connected());
        assert(process != 0);
        assert(process != self.process);
        self.process = process;
        self.os_serial = os_serial;
    }
};

// =====================================================================
// Test harness — shared setup/teardown for all sidecar sim tests
// =====================================================================

pub const TestHarness = struct {
    io: SimIO,
    /// The machine the server runs on: the processes its supervisor
    /// starts, what they start, and everyone else's (`sim_os.zig`, which
    /// takes a pid again the moment it is free). Kept across the
    /// server's restarts, as a machine is.
    os: SimOS,
    /// The server and the supervisor of its sidecar processes, wired as
    /// main.zig wires them (`framework/supervision.zig`): the request
    /// processes (`sidecar`, `sidecar_b`) and the worker processes
    /// (`workers`) are its children, each the place it starts again. One
    /// per server.
    supervision: Supervision,
    /// Whether the server's sidecar processes are its supervisor's
    /// (`start ... -- <command>`): every test's but those of a server
    /// whose sidecars someone else runs (`--sidecar` without `--`,
    /// `init_with`'s `supervised`), where each sidecar is a process of
    /// its own, started by no one the server knows, that draws its id,
    /// and `supervision` is not set.
    supervised: bool,
    /// The environments the supervisor starts its processes in.
    env_requests: std.process.EnvMap,
    env_workers: std.process.EnvMap,
    /// The supervisor's ticks: one after each of the server's, as
    /// main.zig ticks it, and as many as a test waits for a place to be
    /// started again (`place_restarted_wait`).
    supervisor_ticks: u64,
    /// The clock the server and the tracer read. A field, because both
    /// keep a pointer to it for as long as they live.
    time_sim: time_mod.TimeSim,
    storage: Storage,
    sm: StateMachine,
    tracer: Trace.Tracer,
    server: Server,
    sidecar: SimSidecar,
    sidecar_b: SimSidecar, // standby (hot standby tests)
    /// The worker processes, connected when the harness has a log
    /// (`connect_sidecar`).
    workers: [sim_worker_processes]SimWorkerProcess,
    /// Every worker CALL the server has sent, by the dispatch it is a
    /// run of (`worker_calls_take`): a worker's function is started at
    /// most once per dispatch (I2), across restarts too.
    worker_calls: [worker_calls_max]WorkerCall,
    worker_calls_count: u32,
    /// Which server of the harness this is: a request id is a server's
    /// own, and starts again with the next (`restart`).
    server_generation: u32,
    /// The standby's connection on the sidecar bus, once accepted
    /// (`standby_accepted`).
    standby_connection: ?usize,
    allocator: std.mem.Allocator,
    post_count: u8,
    /// Present only for worker tests: dispatches are recorded in the
    /// WAL, so without one the server never queues a worker.
    wal: ?App.Wal,
    /// Where the log is: the tests' one path, or a fuzzer's own, as
    /// seeds of a fuzzer run side by side (`init_with`).
    wal_path: [:0]const u8,
    /// The seed every server of the harness starts from: the test
    /// runner's, or a fuzzer's.
    seed: u64,
    /// Called after every tick, of the server alone or of everything:
    /// a fuzzer's model checks the server between any two ticks,
    /// those the harness's helpers run included. None in the tests.
    tick_observer: ?*const fn (h: *TestHarness) void,
    /// Called around each carrying out of the kills the server asked
    /// for (`kills_take`): before it, with `before` set, and after it. A
    /// fuzzer checks what the supervisor signalled against what was
    /// asked. None in the tests.
    kills_observer: ?*const fn (h: *TestHarness, before: bool) void,
    /// The sidecar processes the server asked to kill, by id, in the
    /// order it asked: taken after every call into the server, as
    /// main.zig takes them, and carried out by the supervisor against
    /// the simulated OS (`kills_take`).
    killed: [killed_max]u64,
    killed_count: u8,
    /// What the test, playing the worker processes, keeps of each worker
    /// slot (rule H): a holder (`shm_process.Holder`: one per slot does
    /// for every process, as no assignment is used twice in a region),
    /// and the assignment the run there was taken under and not yet
    /// finished, 0 for none. Each server's region is fresh, and so are
    /// these (`server_start`).
    worker_holders: [worker_slots]shm_process.Holder,
    worker_taken: [worker_slots]u64,
    /// The failure record, in memory, for the tests that ask for it
    /// (`failures_record`): no file is made.
    failures: ?failure_record.Writer,
    failures_memory: ?[]u8,
    /// Failure pages that show their record (`failures_on_page`).
    failure_development: failure_page.Development,

    /// A worker process is killed after each run that did not end
    /// cleanly (`kills_take`): a test of several has several.
    const killed_max = 32;
    const worker_calls_max = 64;
    const worker_slots = @import("framework/constants.zig").in_flight_workers_max;

    const WorkerCall = struct {
        server_generation: u32,
        request_id: u64,
        dispatch: pd.DispatchId,
    };

    fn wal_path_test() [:0]const u8 {
        // The process's id in the name: two test binaries, or the gates of
        // two checkouts on one machine, run at once without sharing a log.
        const static = struct {
            var buf: [paths.path_max]u8 = undefined;
        };
        return paths.temporary(&static.buf, "sim_sidecar_worker_test", ".wal");
    }
    pub const http_listen_fd: SimIO.fd_t = 1;
    const sidecar_listen_fd: SimIO.fd_t = 2;
    const sidecar_slot: usize = 0;
    const sidecar_slot_b: usize = 2; // second sidecar connection
    pub const http_slot: usize = 1;
    pub const http_slot_b: usize = 3; // second HTTP client (concurrent tests)
    /// Max ticks for run_until/run_server_until before panic.
    /// 500 ticks = 5s at 10ms/tick. Tight enough to catch slow
    /// convergence, generous enough for partial delivery + timeout.
    pub const max_wait_ticks: usize = 600;

    /// In-place init — the harness must be at its final address
    /// before init because Server stores &io and &sm pointers.
    /// Caller: `var h: TestHarness = undefined; try h.init();`
    pub fn init(h: *TestHarness) !void {
        try h.init_options(.{ .wal = false });
    }

    pub fn init_options(
        h: *TestHarness,
        options: struct { wal: bool, supervised: bool = true },
    ) !void {
        try h.init_with(std.testing.allocator, .{
            .wal = options.wal,
            .wal_path = wal_path_test(),
            .seed = std.testing.random_seed,
            .supervised = options.supervised,
        });
    }

    /// `init_options` outside the test runner: a fuzzer gives its own
    /// allocator, its own log path (a test's is shared by every test),
    /// and its seed.
    pub fn init_with(
        h: *TestHarness,
        allocator: std.mem.Allocator,
        options: struct {
            wal: bool,
            wal_path: [:0]const u8,
            seed: u64,
            supervised: bool = true,
        },
    ) !void {
        h.allocator = allocator;
        h.supervised = options.supervised;
        h.wal_path = options.wal_path;
        h.seed = options.seed;
        h.tick_observer = null;
        h.kills_observer = null;
        h.storage = try Storage.init(":memory:");
        h.os = SimOS.init(options.seed ^ 0x05);
        h.env_requests = std.process.EnvMap.init(allocator);
        h.env_workers = std.process.EnvMap.init(allocator);
        try supervisor_framework.env_role_put(&h.env_requests, .requests);
        try supervisor_framework.env_role_put(&h.env_workers, .worker);
        h.supervisor_ticks = 0;
        h.post_count = 0;
        h.wal = null;
        h.killed_count = 0;
        h.failures = null;
        h.failures_memory = null;
        h.worker_calls_count = 0;
        h.server_generation = 0;
        // A stale file from a crashed run would be recovered as state.
        if (options.wal) std.posix.unlink(h.wal_path) catch {};
        try h.server_start(options.wal);
        assert(h.server.pending_index.len == 0);
    }

    /// Start a server on the harness's database, and on its log when
    /// `wal` is set: whatever the log holds is recovered, as at any
    /// start.
    fn server_start(h: *TestHarness, wal: bool) !void {
        var seed_prng = PRNG.from_seed(h.seed);
        // In place: a SimIO is megabytes, too large for a fuzzer's stack
        // to build by value (`SimIO.init_in_place`).
        h.io.init_in_place(seed_prng.int(u64));

        h.time_sim = init_time(.{});
        h.sm = StateMachine.init(&h.storage, 0, test_key);
        h.tracer = try Trace.Tracer.init(h.allocator, h.time_sim.time(), .{});

        var pending_index = App.Wal.PendingIndex{};
        assert(h.wal == null);
        if (wal) {
            const lineage = seed_prng.int(u128) | 1;
            h.wal = try App.Wal.open(h.wal_path, &pending_index, &h.storage, lineage);
        }
        h.storage.test_log_fd = if (h.wal) |*log_file| log_file.fd else null;

        h.server = try Server.init(
            h.allocator,
            &h.io,
            &h.sm,
            &h.tracer,
            http_listen_fd,
            h.time_sim.time(),
            if (h.wal) |*log_file| log_file else null,
            pending_index,
        );
        h.server.wire_connections();
        if (h.failures) |*writer| h.server.failures = writer;
        try h.server.wire_sidecar_test(h.allocator);
        h.server.sidecar_bus.listen_fd = sidecar_listen_fd;

        h.sidecar = SimSidecar.init(
            &h.io,
            &h.os,
            &h.server.shm_bus,
            sidecar_slot,
            sidecar_listen_fd,
            0,
        );
        h.sidecar_b = SimSidecar.init(
            &h.io,
            &h.os,
            &h.server.shm_bus,
            sidecar_slot_b,
            sidecar_listen_fd,
            1,
        );
        for (&h.workers, 0..) |*worker, index| {
            worker.* = SimWorkerProcess.init(&h.io, &h.os, index, sidecar_listen_fd);
        }
        h.worker_holders = @splat(.{});
        h.worker_taken = @splat(0);
        // The kernel's answer for a connection's peer: the group, now,
        // of the pid that connected it.
        h.io.peer_groups = .{
            .context = h,
            .group_of_client = peer_group_of_client,
            .pid_of_client = peer_pid_of_client,
        };
        if (!h.supervised) {
            // Each sidecar a process of someone else's, with an id of its
            // own drawing.
            for ([_]*SimSidecar{ &h.sidecar, &h.sidecar_b }) |sidecar| {
                h.unsupervised_start(sidecar);
            }
            for (&h.workers) |*worker| {
                const pid = h.os.stranger_start();
                worker.process = h.os.id_draw() | 1;
                worker.os_serial = h.os.process_of_pid(pid).?.serial;
            }
            h.server_generation += 1;
            h.standby_connection = null;
            return;
        }
        // The supervisor starts every process as the server starts, as
        // main.zig's does.
        const supervisor = try Supervisor.init(
            h.allocator,
            &h.os,
            &.{"sidecar"},
            &h.env_requests,
            &h.env_workers,
            App.sidecar_count,
            sim_worker_processes,
        );
        h.supervision = Supervision.init(&h.server, supervisor);
        try h.supervision.start(&h.server);
        h.actors_follow();
        h.server_generation += 1;
        h.standby_connection = null;
    }

    /// Everything of the running server but its database and the log
    /// file on disk. The process ends here: what the ticks below make it
    /// do (its processes' closes, ended as a stop ends them) reaches
    /// neither file, as nothing of a process that has ended does
    /// (`Storage.test_log_fd`): its log takes no more writes, and every
    /// COMMIT rolls back.
    fn server_stop(h: *TestHarness) void {
        if (h.wal) |*log_file| {
            h.storage.test_died = true;
            const full = std.posix.open("/dev/full", .{ .ACCMODE = .WRONLY }, 0) catch
                @panic("server_stop: /dev/full");
            defer std.posix.close(full);

            std.posix.dup2(full, log_file.fd) catch @panic("server_stop: dup2");
        }
        defer h.storage.test_died = false;
        // Disconnect both sidecars and drain until bus connections close.
        if (h.io.clients[sidecar_slot].connected) {
            h.sidecar.disconnect();
        }
        if (h.io.clients[sidecar_slot_b].connected) {
            h.sidecar_b.disconnect();
        }
        for (&h.workers) |*worker| {
            if (worker.connected()) worker.disconnect();
        }
        // A server that stopped itself is not ticked again (main.zig
        // exits): only its IO runs, for the closes to be read.
        if (h.server.stop != null) {
            for (0..max_wait_ticks) |_| {
                if (all_bus_connections_closed(h)) break;
                h.io.run_for_ns(10 * std.time.ns_per_ms);
                h.kills_take();
            } else @panic("server_stop: a stopped server's connections did not close");
        }
        if (!all_bus_connections_closed(h)) {
            h.run_server_until(all_bus_connections_closed);
        }
        // Its supervisor dies with it: its children are orphans, and
        // each exits as its server's socket is gone.
        if (h.supervised) {
            h.supervision.supervisor.deinit();
            h.os.supervised_orphan();
        } else {
            for ([_]u64{ h.sidecar.os_serial, h.sidecar_b.os_serial }) |serial| {
                if (h.os.running(serial)) |process| h.os.exit(process.pid);
            }
            for (&h.workers) |*worker| {
                if (h.os.running(worker.os_serial)) |process| h.os.exit(process.pid);
            }
        }
        h.server.deinit(h.allocator);
        h.tracer.deinit(h.allocator);
        if (h.wal) |*wal| wal.deinit();
        h.wal = null;
    }

    /// The server process ends and another starts on the same database
    /// and log. Nothing in memory survives: the pending index is
    /// whatever recovery reads from the log, and the sidecar and the
    /// clients are new too.
    pub fn restart(h: *TestHarness) !void {
        assert(h.wal != null);
        h.server_stop();
        try h.server_start(true);
    }

    pub fn deinit(h: *TestHarness) void {
        const wal = h.wal != null;
        h.server_stop();
        h.env_requests.deinit();
        h.env_workers.deinit();
        h.storage.deinit();
        if (h.failures != null) h.calls_as_text_check();
        if (h.failures_memory) |memory| h.allocator.free(memory);
        if (wal) std.posix.unlink(h.wal_path) catch {};
    }

    /// Every CALL the record kept, written as text (`call_text.zig`):
    /// `export_text` asserts the text encodes back to the CALL's bytes.
    /// A CALL the text cannot say is refused, not checked: one whose
    /// row sets are not its operation's keys (the simulated sidecar
    /// declares what queries it likes on two trips; the SDK names them
    /// by the scanner's keys), or of the operation with a native Zig
    /// handle. Every other CALL of every sim test with a record is
    /// written and read back, and again with its answer when the record
    /// holds one.
    fn calls_as_text_check(h: *TestHarness) void {
        const writer = &h.failures.?;
        var arena_instance = std.heap.ArenaAllocator.init(h.allocator);
        defer arena_instance.deinit();

        const arena = arena_instance.allocator();
        const frames = arena.create([failure_record.frames_size]u8) catch unreachable;
        var header: failure_record.SlotHeader = undefined;
        for (0..writer.slot_count) |index| {
            const read = failure_record.slot_header_read(
                writer.target,
                writer.slot_count,
                @intCast(index),
                &header,
            );
            if (read != .valid or header.call_len == 0) continue;
            if (!failure_record.slot_frames_read(
                writer.target,
                writer.slot_count,
                @intCast(index),
                &header,
                frames,
            )) continue;
            var diagnostic: call_text.Diagnostic = .{};
            const call = frames[0..header.call_len];
            _ = CallText.export_text(arena, call, null, &diagnostic) catch |err|
                switch (err) {
                    error.OutOfMemory => unreachable,
                    error.Refused => continue,
                };
            if (header.answer_len == 0) continue;
            // With its answer, as `failures --export=<file>.json` writes
            // it: every answer a record keeps is a RESULT of its CALL.
            const answer: call_text.Answer = .{
                .handlers = header.handlers_fingerprint,
                .result = frames[header.call_len..][0..header.answer_len],
            };
            _ = CallText.export_text(arena, call, answer, &diagnostic) catch |err| switch (err) {
                error.OutOfMemory => unreachable,
                error.Refused => std.debug.panic("calls_as_text_check: a recorded answer " ++
                    "refused: {s}", .{diagnostic.message}),
            };
        }
    }

    /// Keep a failure record of `slot_count` slots in memory, with
    /// the frames when `inputs` (`--failures-inputs`).
    pub fn failures_record(h: *TestHarness, slot_count: u32, inputs: bool) !void {
        try h.failures_record_options(.{
            .slot_count = slot_count,
            .inputs = inputs,
            .calls = false,
            .registry_checksum = registry_checksum_compiled,
        });
    }

    /// Keep a failure record of `slot_count` slots in memory, with a
    /// record of every CALL answered (`--failures-calls`).
    pub fn failures_record_calls(h: *TestHarness, slot_count: u32) !void {
        try h.failures_record_options(.{
            .slot_count = slot_count,
            .inputs = true,
            .calls = true,
            .registry_checksum = registry_checksum_compiled,
        });
    }

    fn failures_record_options(h: *TestHarness, options: failure_record.Options) !void {
        assert(h.failures == null);
        const memory = try h.allocator.alloc(u8, failure_record.file_size(options.slot_count));
        @memset(memory, 0);
        h.failures_memory = memory;
        h.failures = failure_record.Writer.init_memory(memory, options);
        h.server.failures = &h.failures.?;
    }

    /// Failure pages show their record, as with `--failures-on-page`
    /// (`tiger-web dev`); the commands name `db_path`.
    pub fn failures_on_page(h: *TestHarness, db_path: []const u8) void {
        assert(h.server.failure_development == null);
        h.failure_development = failure_page.Development.init(db_path);
        h.server.failure_development = &h.failure_development;
    }

    /// The record of `reference` in the failure record, or null.
    pub fn failure_find(h: *TestHarness, reference: u128) ?FailureFound {
        const writer = &h.failures.?;
        var found: FailureFound = undefined;
        found.index = failure_record.find(
            writer.target,
            writer.slot_count,
            reference,
            &found.header,
        ) orelse return null;
        return found;
    }

    /// How many records the failure record holds.
    pub fn failures_count(h: *TestHarness) u32 {
        const writer = &h.failures.?;
        return failure_record.count_valid(writer.target, writer.slot_count);
    }

    /// The newest record, or null when there is none.
    pub fn failure_newest(h: *TestHarness) ?failure_record.SlotHeader {
        const writer = &h.failures.?;
        var newest: ?failure_record.SlotHeader = null;
        var header: failure_record.SlotHeader = undefined;
        for (0..writer.slot_count) |index| {
            const read = failure_record.slot_header_read(
                writer.target,
                writer.slot_count,
                @intCast(index),
                &header,
            );
            if (read != .valid) continue;
            if (newest == null or header.sequence > newest.?.sequence) newest = header;
        }
        return newest;
    }

    pub const FailureFound = struct {
        index: u32,
        header: failure_record.SlotHeader,
    };

    pub fn all_bus_connections_closed(h: *TestHarness) bool {
        for (&h.server.sidecar_bus.connections) |*conn| {
            if (conn.state != .closed) return false;
        }
        return true;
    }

    /// Connect primary sidecar and complete READY handshake, and let
    /// the crons that are due run: every one is due when a server
    /// starts, and runs once its sidecar is ready. A test that is not
    /// about crons starts after them; the next are an interval away
    /// (`App.cron_intervals_ms`: a minute or more in this project).
    ///
    /// With a log, its worker processes too (`connect_workers`): only a
    /// server with a log records a dispatch, so only it runs workers.
    pub fn connect_sidecar(h: *TestHarness) void {
        h.connect_sidecar_unsettled();
        if (h.wal != null) h.connect_workers();
        // Not a tick more than the crons need: the sidecar answers
        // whatever else is out on every tick.
        if (!h.crons_settled()) h.run_until(crons_settled);
    }

    /// Connect every worker process that is not connected, each with
    /// its READY as a worker, and wait until the server has it ready.
    /// One whose process ended waits for its place to be started again
    /// (`actors_follow`).
    pub fn connect_workers(h: *TestHarness) void {
        for (&h.workers, 0..) |*worker, index| {
            if (worker.connected()) continue;
            for (0..max_wait_ticks) |_| {
                if (h.os.running(worker.os_serial) != null) break;
                h.tick_all();
            } else @panic("connect_workers: the worker process's place was not started again");
            h.worker_connect_ready_sent(index);
            for (0..max_wait_ticks) |_| {
                h.tick_all();
                if (h.worker_channel_index(worker.process) != null) break;
            } else @panic("connect_workers: the worker process was not made ready");
        }
    }

    /// Connect the worker process `index` and send its READY, and no
    /// more: whether the server makes it ready is the caller's to see.
    pub fn worker_connect_ready_sent(h: *TestHarness, index: usize) void {
        h.worker_connect_accepted(index);
        h.workers[index].inject_ready();
    }

    /// Connect the worker process `index`, and wait until the server
    /// has accepted the connection: no READY.
    pub fn worker_connect_accepted(h: *TestHarness, index: usize) void {
        const worker = &h.workers[index];
        worker.connect();
        for (0..max_wait_ticks) |_| {
            h.tick_all();
            if (h.io.clients[worker.client].accepted) break;
        } else @panic("worker_connect_accepted: the worker process was not accepted");
    }

    /// A READY on the socket of the worker process `index` that says
    /// what the caller says: an id and a role that need not be its own.
    pub fn worker_ready_inject(
        h: *TestHarness,
        index: usize,
        process: u64,
        role: protocol.ProcessRole,
    ) void {
        const worker = &h.workers[index];
        assert(worker.connected());
        var ready_payload: [protocol.ready_frame_size]u8 = undefined;
        protocol.build_ready_frame(
            &ready_payload,
            registry_checksum_compiled,
            process,
            SimWorkerProcess.handlers_fingerprint,
            build_digest_compiled,
            role,
        );
        var wire_buf: [8 + protocol.ready_frame_size]u8 = undefined;
        h.io.inject_bytes(worker.client, build_wire_frame(&wire_buf, &ready_payload));
    }

    /// The worker process `index`, not connected, starts a process of
    /// its own (`npx` starts `node`), in its group, which is the worker
    /// process the harness plays from now on: what connects, and runs
    /// the runs. Its parent, the supervisor's child, stays.
    pub fn worker_descendant_become(h: *TestHarness, index: usize) void {
        const worker = &h.workers[index];
        assert(!worker.connected());
        const parent = h.os.running(worker.os_serial).?;
        const pid = h.os.descendant_start(parent.pid);
        worker.os_serial = h.os.process_of_pid(pid).?.serial;
    }

    /// The worker process `index` is the supervisor's child again: what
    /// it started has ended, and it connects next.
    pub fn worker_leader_become(h: *TestHarness, index: usize) void {
        const worker = &h.workers[index];
        assert(!worker.connected());
        const place = &h.supervision.supervisor.processes[worker.place];
        if (place.state != .running or place.id != worker.process) return;
        worker.os_serial = h.os.process_of_pid(place.child.?).?.serial;
    }

    /// The worker process `index`'s socket closes: its process stays.
    pub fn worker_disconnect(h: *TestHarness, index: usize) void {
        if (h.workers[index].connected()) h.workers[index].disconnect();
    }

    /// Whether the worker process `index` is connected.
    pub fn worker_connected(h: *const TestHarness, index: usize) bool {
        return h.workers[index].connected();
    }

    /// The simulated process the worker process `index` is, while it
    /// runs.
    pub fn worker_os_process(h: *const TestHarness, index: usize) ?*const SimOS.Process {
        const worker = &h.workers[index];
        if (worker.os_serial == 0) return null;
        return h.os.running(worker.os_serial);
    }

    /// The worker process `process` sends `payload` as a frame on its
    /// socket, where after its READY it has nothing to say.
    pub fn worker_socket_frame(h: *TestHarness, process: u64, payload: []const u8) void {
        assert(payload.len > 0);
        const worker = for (&h.workers) |*worker| {
            if (worker.process == process) break worker;
        } else unreachable;
        assert(worker.connected());
        var wire_buf: [8 + 64]u8 = undefined;
        h.io.inject_bytes(worker.client, build_wire_frame(&wire_buf, payload));
    }

    /// How a worker process's socket is broken so that the bus closes
    /// the connection on its own, the server asking nothing
    /// (`Connection.CloseReason`): a frame whose checksum is wrong, or
    /// one longer than any frame.
    pub const SocketBreak = enum { crc_error, oversized };

    /// The worker process `process` writes on its socket bytes the bus
    /// refuses as it reads them: it closes the connection itself, and
    /// the process, which wrote them, runs on until it is killed.
    pub fn worker_socket_break(h: *TestHarness, process: u64, how: SocketBreak) void {
        const worker = for (&h.workers) |*worker| {
            if (worker.process == process) break worker;
        } else unreachable;
        assert(worker.connected());
        var wire_buf: [8 + 64]u8 = undefined;
        const wire: []const u8 = switch (how) {
            .crc_error => wire: {
                const total = @import("sim_io.zig").build_wire_frame_into(
                    &wire_buf,
                    "\x01not a frame of this checksum",
                );
                // The checksum is the second word of the header.
                wire_buf[4] ^= 0xff;
                break :wire wire_buf[0..total];
            },
            .oversized => wire: {
                std.mem.writeInt(u32, wire_buf[0..4], protocol.frame_max + 1, .big);
                std.mem.writeInt(u32, wire_buf[4..8], 0, .little);
                break :wire wire_buf[0..8];
            },
        };
        h.io.inject_bytes(worker.client, wire);
    }

    /// The index of the ready channel of the worker process `process`.
    pub fn worker_channel_index(h: *const TestHarness, process: u64) ?usize {
        assert(process != 0);
        for (&h.server.sidecar_channels, 0..) |*channel, index| {
            if (!channel.ready or channel.process != process) continue;
            assert(channel.role == .worker);
            return index;
        }
        return null;
    }

    /// The worker process `process` ends, and the server sees it end.
    /// Its supervisor starts another, with a new id: connected by the
    /// next `connect_workers`. One the server had killed has ended
    /// already (`kills_take`): no worker has its id, and the server is
    /// only waited for.
    /// The worker process `process` closes its connection and ends, and
    /// the server reads the close before its next tick: the IO alone is
    /// run (as it runs after a tick), so nothing the process stored is
    /// polled first.
    pub fn worker_process_close_read(h: *TestHarness, process: u64) void {
        assert(process != 0);
        const worker: *SimWorkerProcess = for (&h.workers) |*worker| {
            if (worker.process == process) break worker;
        } else unreachable;
        assert(worker.connected());
        worker.disconnect();
        if (h.os.running(worker.os_serial)) |os_process| h.os.exit(os_process.pid);
        for (0..max_wait_ticks) |_| {
            if (h.worker_channel_index(process) == null) break;
            h.io.run_for_ns(10 * std.time.ns_per_ms);
            h.kills_take();
        } else @panic("worker_process_close_read: the server did not read the close");
    }

    pub fn worker_process_close(h: *TestHarness, process: u64) void {
        assert(process != 0);
        const live: ?*SimWorkerProcess = for (&h.workers) |*worker| {
            if (worker.process == process) break worker;
        } else null;
        if (live) |worker| {
            if (worker.connected()) worker.disconnect();
            // The process ends with its socket (the server asks its
            // kill at the close too, which finds it gone).
            if (h.os.running(worker.os_serial)) |os_process| h.os.exit(os_process.pid);
        }
        for (0..max_wait_ticks) |_| {
            if (h.worker_channel_index(process) == null and
                h.server.worker_dispatch.entry_of(process) == null) break;
            h.tick_server();
        } else @panic("worker_process_close: the server did not see the process end");
        if (live) |worker| {
            if (h.supervised) h.place_restarted_wait(worker.place, process);
        }
    }

    /// Connect primary sidecar and complete READY handshake: the crons
    /// that are due have not run yet.
    pub fn connect_sidecar_unsettled(h: *TestHarness) void {
        h.sidecar_process_follow(&h.sidecar);
        h.sidecar.connect();
        h.run_until(sidecar_accepted);
        h.sidecar.inject_ready();
        h.run_until(sidecar_connected);
    }

    /// No cron runs and none is due.
    pub fn crons_settled(h: *TestHarness) bool {
        const schedule = &h.server.cron_schedule;
        if (schedule.running != null) return false;
        for (schedule.entries[0..schedule.count]) |*entry| {
            if (entry.state == .due) return false;
        }
        return true;
    }

    /// Connect standby sidecar and complete READY handshake.
    pub fn connect_standby(h: *TestHarness) void {
        h.sidecar_process_follow(&h.sidecar_b);
        h.sidecar_b.connect();
        h.run_until(standby_accepted);
        h.sidecar_b.inject_ready();
        h.run_until(standby_ready);
    }

    pub fn sidecar_accepted(h: *TestHarness) bool {
        return h.io.clients[sidecar_slot].accepted;
    }

    /// The standby's connection is accepted, and which of the bus's it
    /// is known (`standby_connection`): the first free when it
    /// connected, after the primary's and the worker processes'.
    pub fn standby_accepted(h: *TestHarness) bool {
        const client = &h.io.clients[sidecar_slot_b];
        if (!client.accepted) return false;
        for (&h.server.sidecar_bus.connections, 0..) |*connection, index| {
            if (connection.state == .closed or connection.fd != client.fd) continue;
            h.standby_connection = index;
            return true;
        }
        return false;
    }

    fn standby_ready(h: *TestHarness) bool {
        // Standby is ready when its slot has completed READY.
        // It won't be active (primary was first).
        return h.server.sidecar_channels[h.standby_connection.?].ready;
    }

    pub fn standby_closed(h: *TestHarness) bool {
        return h.server.sidecar_bus.connections[h.standby_connection.?].state == .closed;
    }

    pub fn primary_closed(h: *TestHarness) bool {
        return h.server.sidecar_bus.connections[0].state == .closed;
    }

    pub fn sidecar_connected(h: *TestHarness) bool {
        return h.server.sidecar_any_ready();
    }

    pub fn sidecar_disconnected(h: *TestHarness) bool {
        return !h.server.sidecar_any_ready();
    }

    pub fn handler_pending(h: *TestHarness) bool {
        // Check if any pipeline slot is awaiting a sidecar response.
        for (h.server.pipeline_slots) |*slot| {
            if (slot.stage == .handle_pending or
                slot.stage == .route_prefetch_pending) return true;
        }
        return false;
    }

    /// 1-RT: a combined CALL has been processed by the sidecar.
    pub fn call_done(h: *TestHarness) bool {
        return h.sidecar.calls_processed >= 1;
    }

    /// Connect HTTP client on http_slot.
    pub fn connect_http(h: *TestHarness) void {
        h.io.connect_client(http_slot, http_listen_fd);
        h.run_until(http_accepted);
    }

    fn http_accepted(h: *TestHarness) bool {
        return h.io.clients[http_slot].accepted;
    }

    /// Prepare for next HTTP request. Waits for the server to finish
    /// the current response cycle, then either reuses (keep-alive)
    /// or reconnects (Connection: close).
    pub fn prepare_next_request(h: *TestHarness) void {
        h.io.clear_response(http_slot);
        // Wait for the server to settle — explicit condition, not timing.
        h.run_until(http_slot_idle);
        if (h.io.clients[http_slot].server_closed) {
            h.io.connect_client(http_slot, http_listen_fd);
            h.run_until(http_accepted);
        }
    }

    /// HTTP connection is idle: server closed it (Connection: close)
    /// or returned to .receiving (keep-alive). Checks actual server
    /// connection state — no heuristics.
    fn http_slot_idle(h: *TestHarness) bool {
        const client = &h.io.clients[http_slot];
        if (client.server_closed) return true;
        // Keep-alive: find the server connection by fd, check .receiving.
        for (h.server.connections) |*conn| {
            if (conn.fd == client.fd and conn.state == .receiving) return true;
        }
        return false;
    }

    /// Inject a POST to /products with a unique UUID.
    /// Each call uses a different ID to avoid duplicate key errors.
    pub fn inject_post(h: *TestHarness) void {
        var body_buf: [128]u8 = undefined;
        h.io.inject_post(http_slot, "/products", h.post_body(&body_buf));
    }

    /// The same POST, made by the browser engine: a call, answered with
    /// one event.
    pub fn inject_post_call(h: *TestHarness) void {
        var body_buf: [128]u8 = undefined;
        h.io.inject_post_call(
            http_slot,
            "/products",
            h.post_body(&body_buf),
            App.engine_build,
        );
    }

    pub fn post_body(h: *TestHarness, body_buf: *[128]u8) []const u8 {
        h.post_count += 1;
        var id_buf: [32]u8 = "aabbccdd11223344aabbccdd11223300".*;
        // Vary the last two hex chars by post_count.
        const hex = "0123456789abcdef";
        id_buf[30] = hex[h.post_count / 16];
        id_buf[31] = hex[h.post_count % 16];

        return std.fmt.bufPrint(
            body_buf,
            "{{\"id\":\"{s}\",\"name\":\"Widget\",\"price_cents\":100}}",
            .{id_buf},
        ) catch unreachable;
    }

    /// Tick server + sidecar + IO until predicate is true.
    /// Panics if max_ticks exceeded — the condition should always
    /// be reachable. No magic tick counts, no hope.
    pub fn run_until(h: *TestHarness, comptime predicate: fn (*TestHarness) bool) void {
        for (0..max_wait_ticks) |_| {
            h.tick_all();
            if (predicate(h)) return;
        }
        @panic("run_until: condition not reached");
    }

    /// Tick server + IO only (sidecar not ticked). For simulating
    /// stuck sidecar or advancing server state without sidecar
    /// processing.
    pub fn run_server_until(h: *TestHarness, comptime predicate: fn (*TestHarness) bool) void {
        for (0..max_wait_ticks) |_| {
            h.tick_server();
            if (predicate(h)) return;
        }
        @panic("run_server_until: condition not reached");
    }

    /// One tick of the server and its IO: the sidecars do nothing.
    pub fn tick_server(h: *TestHarness) void {
        // Pair with main.zig's `server_stop_check`: a server that
        // stopped is not run again.
        assert(h.server.stop == null);
        h.server.tick();
        h.worker_calls_take();
        h.kills_take();
        h.supervision_tick();
        // After the server's tick and again after the IO: work the
        // tick sent can end in the IO of the same tick (its process's
        // close read there), and an observer that looked only at the
        // end would never see it.
        if (h.tick_observer) |observe| observe(h);
        h.io.run_for_ns(10 * std.time.ns_per_ms);
        h.kills_take();
        if (h.tick_observer) |observe| observe(h);
    }

    /// One tick of everything.
    pub fn tick_all(h: *TestHarness) void {
        assert(h.server.stop == null);
        h.server.tick();
        h.worker_calls_take();
        h.kills_take();
        h.supervision_tick();
        if (h.tick_observer) |observe| observe(h);
        h.sidecar.tick();
        h.sidecar_b.tick();
        h.workers_take();
        h.io.run_for_ns(10 * std.time.ns_per_ms);
        h.kills_take();
        if (h.tick_observer) |observe| observe(h);
    }

    /// The worker processes take the runs out to them, as a worker host
    /// does at its next poll (`worker_take`): a run the test then stops
    /// was taken, and its process holds the slot until the test finishes
    /// it. A run out to a process that is gone is taken all the same:
    /// a take stores nothing.
    pub fn workers_take(h: *TestHarness) void {
        const dispatch = &h.server.worker_dispatch;
        for (&dispatch.entries, 0..) |*entry, index| {
            if (entry.state != .in_flight) continue;
            if (h.worker_taken[index] == entry.assignment) continue;
            const header = &dispatch.region.?.slots[index].header;
            if (@atomicLoad(u64, &header.assignment, .seq_cst) != entry.assignment) continue;
            _ = h.worker_take(@intCast(index));
        }
    }

    /// Keep, of the worker CALLs recorded (`worker_calls_take`), only
    /// those of runs not over, of this server: for a fuzzer or a test
    /// that runs more than `worker_calls_max` and counts runs itself.
    /// The record then no longer shows I2 across a restart.
    pub fn worker_calls_forget(h: *TestHarness) void {
        var kept: u32 = 0;
        for (h.worker_calls[0..h.worker_calls_count]) |call| {
            if (call.server_generation != h.server_generation) continue;
            const live = for (&h.server.worker_dispatch.entries) |*entry| {
                if (entry.state != .free and entry.request_id == call.request_id) break true;
            } else false;
            if (!live) continue;
            h.worker_calls[kept] = call;
            kept += 1;
        }
        h.worker_calls_count = kept;
    }

    /// Record the worker CALLs the server sent since the last look:
    /// one is sent only in a tick (`dispatch_pending_workers`), and its
    /// entry stays until the test answers it or the server ends it, so
    /// a look after each tick sees every one.
    pub fn worker_calls_take(h: *TestHarness) void {
        for (&h.server.worker_dispatch.entries) |*entry| {
            if (entry.state == .free) continue;
            const seen = for (h.worker_calls[0..h.worker_calls_count]) |*call| {
                if (call.server_generation == h.server_generation and
                    call.request_id == entry.request_id) break true;
            } else false;
            if (seen) continue;
            assert(h.worker_calls_count < worker_calls_max);
            h.worker_calls[h.worker_calls_count] = .{
                .server_generation = h.server_generation,
                .request_id = entry.request_id,
                .dispatch = entry.dispatch_id(),
            };
            h.worker_calls_count += 1;
        }
    }

    /// How many worker CALLs were sent for the dispatch `id`, by any
    /// server of the harness: a worker's function is started at most
    /// once per dispatch (I2).
    pub fn worker_calls_of(h: *const TestHarness, id: pd.DispatchId) u8 {
        var count: u8 = 0;
        for (h.worker_calls[0..h.worker_calls_count]) |*call| {
            if (call.dispatch.eql(id)) count += 1;
        }
        return count;
    }

    /// Take the kills the server asked for and carry them out, as
    /// main.zig does after each call into the server
    /// (`Supervision.kills_carry_out`: the supervisor kills each
    /// process's group, against the simulated OS), and record them. A
    /// process killed ends: its socket closes with it, and its place is
    /// started again (`actors_follow`).
    pub fn kills_take(h: *TestHarness) void {
        for (h.server.sidecar_kills) |kill| {
            const id = kill orelse continue;
            assert(h.killed_count < killed_max);
            h.killed[h.killed_count] = id;
            h.killed_count += 1;
        }
        if (!h.supervised) {
            // A server that started no process asks no kill.
            assert(h.server.sidecar_kill_take() == null);
            return;
        }
        if (h.kills_observer) |observe| observe(h, true);
        const count = h.supervision.kills_carry_out(&h.server, .server_asked);
        assert(count <= killed_max);
        if (h.kills_observer) |observe| observe(h, false);
        h.actors_follow();
    }

    /// The admin socket's `sidecars-restart`, as main.zig carries it out
    /// (`Supervision.restart`): every process replaced. How many
    /// connections were given up on.
    pub fn sidecars_restart(h: *TestHarness) u8 {
        const connections = h.supervision.restart(&h.server, h.supervisor_ticks);
        h.actors_follow();
        return connections;
    }

    /// The supervisor's tick, as main.zig runs it after the server's
    /// (`Supervision.tick`): what paired is told to it, what exited is
    /// reaped (its group killed first) and started again after its
    /// backoff, and the server is told of each.
    pub fn supervision_tick(h: *TestHarness) void {
        if (!h.supervised) return;
        h.supervisor_ticks += 1;
        h.supervision.tick(&h.server, h.supervisor_ticks);
        h.actors_follow();
    }

    /// What the simulated processes did, seen by the harness's sidecars:
    /// one whose process runs no more has its socket closed (the kernel
    /// closes it as the last process holding it ends), and a place the
    /// supervisor started again is a new process, with the id it was
    /// started with. A place's new process is taken only once the
    /// sidecar's socket is closed: a socket still open is the old
    /// process's.
    pub fn actors_follow(h: *TestHarness) void {
        if (!h.supervised) return;
        const processes = h.supervision.supervisor.processes;
        for ([_]*SimSidecar{ &h.sidecar, &h.sidecar_b }) |sidecar| {
            const connected = &h.io.clients[sidecar.slot].connected;
            if (sidecar.os_serial != 0 and h.os.running(sidecar.os_serial) == null) {
                if (connected.*) h.io.disconnect_client(sidecar.slot);
                sidecar.enabled = false;
            }
            const process = &processes[sidecar.place];
            if (process.state != .running or process.id == sidecar.process) continue;
            if (connected.*) continue;
            sidecar.enabled = false;
            sidecar.process_new(process.id, h.os.process_of_pid(process.child.?).?.serial);
        }
        for (&h.workers) |*worker| {
            const process = &processes[worker.place];
            if (worker.os_serial != 0 and h.os.running(worker.os_serial) == null) {
                if (worker.connected()) worker.disconnect();
                // What the supervisor's child started has ended: the
                // child ends with it, as npx does when node exits.
                if (process.state == .running and process.id == worker.process) {
                    const leader = h.os.process_of_pid(process.child.?).?;
                    if (leader.state == .running and leader.serial != worker.os_serial) {
                        h.os.exit(leader.pid);
                    }
                }
            }
            if (process.state != .running or process.id == worker.process) continue;
            if (worker.connected()) continue;
            worker.process_new(process.id, h.os.process_of_pid(process.child.?).?.serial);
        }
    }

    /// The group, now, of the pid that connected `client_index`'s socket:
    /// what the kernel answers at accept (`SimIO.peer_groups`). Null for
    /// a client that is none of the sidecars', and when no process has
    /// that pid any more.
    fn peer_group_of_client(context: *anyopaque, client_index: usize) ?std.posix.pid_t {
        const h: *TestHarness = @ptrCast(@alignCast(context));
        const pid = peer_pid_of_client(context, client_index) orelse return null;
        return h.os.group_of(pid);
    }

    /// The pid that connected `client_index`'s socket, as the kernel
    /// recorded it (`SimIO.peer_groups`): the supervisor's child, or
    /// what it started (`actor_descendant`). Null for a client that is
    /// none of the sidecars'.
    fn peer_pid_of_client(context: *anyopaque, client_index: usize) ?std.posix.pid_t {
        const h: *TestHarness = @ptrCast(@alignCast(context));
        const pid: std.posix.pid_t = pid: {
            if (client_index == h.sidecar.slot) break :pid h.sidecar.connected_pid;
            if (client_index == h.sidecar_b.slot) break :pid h.sidecar_b.connected_pid;
            for (&h.workers) |*worker| {
                if (client_index == worker.client) break :pid worker.connected_pid;
            }
            return null;
        };
        assert(pid > 0);
        return pid;
    }

    /// Wait, ticking the supervisor alone, until its `place` runs a
    /// process other than `id_before`: it was reaped, and started again
    /// after its backoff, which is at most `max_backoff_ticks`.
    /// A sidecar whose process ended connects as the process its place
    /// is started as next: the server asks the kill of every process
    /// whose connection closed (`Processes.sidecar_process_closed`), so
    /// one that closed its socket, and would have come back on another,
    /// is killed, and its supervisor starts another.
    fn sidecar_process_follow(h: *TestHarness, sidecar: *SimSidecar) void {
        assert(!h.io.clients[sidecar.slot].connected);
        if (!h.supervised or sidecar.os_serial == 0) return;
        if (h.os.running(sidecar.os_serial) != null) return;
        h.place_restarted_wait(sidecar.place, sidecar.process);
        assert(h.os.running(sidecar.os_serial) != null);
    }

    fn place_restarted_wait(h: *TestHarness, place: u8, id_before: u64) void {
        const process = &h.supervision.supervisor.processes[place];
        for (0..Supervisor.Process.max_backoff_ticks + 2) |_| {
            if (process.state == .running and process.id != id_before) return;
            h.supervision_tick();
        }
        @panic("place_restarted_wait: the supervisor did not start the place again");
    }

    /// The process of `sidecar` ends, and its supervisor starts another
    /// in its place, which `sidecar` is from now on: a new id, and no
    /// CALL seen. Its socket is closed already.
    pub fn sidecar_restart_as_new_process(h: *TestHarness, sidecar: *SimSidecar) void {
        assert(!h.io.clients[sidecar.slot].connected);
        assert(!sidecar.enabled);
        const id_before = sidecar.process;
        if (h.os.running(sidecar.os_serial)) |process| h.os.exit(process.pid);
        if (!h.supervised) {
            // Whoever runs it starts another.
            sidecar.process = 0;
            h.unsupervised_start(sidecar);
            return;
        }
        h.place_restarted_wait(sidecar.place, id_before);
        assert(sidecar.process != id_before);
    }

    /// No sidecar of the harness with id `process` runs: its process
    /// ended (a kill reached it), whether or not its place was started
    /// again since.
    pub fn process_gone(h: *const TestHarness, process: u64) bool {
        assert(process != 0);
        for ([_]*const SimSidecar{ &h.sidecar, &h.sidecar_b }) |sidecar| {
            if (sidecar.process != process) continue;
            if (h.os.running(sidecar.os_serial) != null) return false;
        }
        for (&h.workers) |*worker| {
            if (worker.process != process) continue;
            if (h.os.running(worker.os_serial) != null) return false;
        }
        return true;
    }

    /// A sidecar of a server that supervises none: a process of its own,
    /// started by someone else, with an id it drew.
    fn unsupervised_start(h: *TestHarness, sidecar: *SimSidecar) void {
        assert(!h.supervised);
        const pid = h.os.stranger_start();
        sidecar.enabled = false;
        sidecar.process_new(h.os.id_draw() | 1, h.os.process_of_pid(pid).?.serial);
    }

    /// The ids the server asked to kill, in order.
    pub fn kills(h: *const TestHarness) []const u64 {
        return h.killed[0..h.killed_count];
    }

    /// Run until HTTP response arrives. Tries both a response with a
    /// length and one ended by the close (an event stream's answer).
    pub fn wait_response(h: *TestHarness) ?SimIO.HttpResponse {
        for (0..max_wait_ticks) |_| {
            h.tick_all();
            if (h.io.read_response(http_slot)) |resp| return resp;
            if (h.io.read_close_response(http_slot)) |resp| return resp;
        }
        return null;
    }

    // --- Worker helpers ---

    /// Index of the worker SHM slot holding an in-flight worker CALL.
    pub fn worker_in_flight_index(h: *TestHarness) ?u8 {
        for (&h.server.worker_dispatch.entries, 0..) |*entry, index| {
            if (entry.state == .in_flight) return @intCast(index);
        }
        return null;
    }

    pub fn worker_in_flight(h: *TestHarness) bool {
        return h.worker_in_flight_index() != null;
    }

    /// Index of the worker slot whose run is being stopped: past its
    /// deadline, its process not yet free (`WorkerDispatch.stop`).
    pub fn worker_stopping_index(h: *TestHarness) ?u8 {
        for (&h.server.worker_dispatch.entries, 0..) |*entry, index| {
            if (entry.state == .stopping) return @intCast(index);
        }
        return null;
    }

    pub fn worker_stopping(h: *TestHarness) bool {
        return h.worker_stopping_index() != null;
    }

    /// A worker CALL that is out, whose process the test has not
    /// finished (`done = g`), and whose turn is the process's: no QUERY
    /// of it stands unanswered. A finished one stays in flight until the
    /// server next looks.
    pub fn worker_unanswered_index(h: *TestHarness) ?u8 {
        const dispatch = &h.server.worker_dispatch;
        for (&dispatch.entries, 0..) |*entry, index| {
            if (entry.state != .in_flight) continue;
            const header = &dispatch.region.?.slots[index].header;
            const g = entry.assignment;
            if (@atomicLoad(u64, &header.done, .seq_cst) == g) continue;
            const turn = @atomicLoad(u64, &header.turn, .seq_cst);
            const reply = @atomicLoad(u64, &header.reply, .seq_cst);
            // A QUERY of this run stands, the server's turn.
            if (turn > g and turn < g + shm_layout.assignment_step and reply != turn) continue;
            return @intCast(index);
        }
        return null;
    }

    /// The test plays the process that the worker slot `index` names:
    /// it takes the slot's assignment (`shm_process.call_take`), once,
    /// and holds it until it finishes. The assignment, or null when the
    /// take finished it with nothing (it was stopped before it ran).
    pub fn worker_take(h: *TestHarness, index: u8) ?u64 {
        const dispatch = &h.server.worker_dispatch;
        const taken = h.worker_taken[index];
        if (taken != 0 and taken == dispatch.entries[index].assignment) return taken;
        h.worker_taken[index] = 0;
        const slot = &dispatch.region.?.slots[index];
        const owner = @atomicLoad(u64, &slot.header.owner, .seq_cst);
        // The slot names the process the server's entry gave the run to,
        // and that is a ready worker process: taken as that process, the
        // test plays it, so a server that published to another (or to a
        // request process, or to none ready) fails here, not by luck.
        const entry_owner = dispatch.entries[index].owner;
        assert(dispatch.entries[index].state != .free);
        assert(owner == entry_owner);
        assert(h.worker_process_ready(owner));
        const static = struct {
            var buf: [protocol.frame_max]u8 = undefined;
        };
        switch (shm_process.call_take(slot, &h.worker_holders[index], owner, &static.buf)) {
            .call => |call| {
                // The worker is given what the handler dispatched: id
                // and body.
                assert(App.Operation.from_string(call.name).?.is_worker());
                const entry = &dispatch.entries[index];
                if (entry.state != .free and entry.assignment == call.assignment) {
                    assert(entry.request_id == call.request_id);
                    if (h.server.pending_index.find(entry.dispatch_id())) |pending| {
                        assert(std.mem.eql(u8, call.args, pending.args_slice()));
                    }
                }
                h.worker_taken[index] = call.assignment;
                return call.assignment;
            },
            .finished => |why| {
                assert(why == .cancelled);
                return null;
            },
            .none, .other => unreachable,
        }
    }

    /// `process` is the process of a ready worker connection: one the
    /// server paired with the role `worker`.
    fn worker_process_ready(h: *const TestHarness, process: u64) bool {
        assert(process != 0);
        for (&h.server.sidecar_channels) |*channel| {
            if (channel.process != process) continue;
            return channel.ready and channel.role == .worker;
        }
        return false;
    }

    /// Play the worker process the unanswered run was given to: its
    /// RESULT, and the run finished.
    pub fn worker_answer(h: *TestHarness, answer: WorkerAnswer) void {
        const index = h.worker_unanswered_index().?;
        const request_id = h.server.worker_dispatch.entries[index].request_id;
        h.worker_answer_call(index, request_id, answer);
    }

    /// The RESULT of the CALL `request_id`, which the test's process took
    /// (or takes now) in the worker slot `index`, and `done = g`: the
    /// server may have stopped the run since, and then reads none of it
    /// (I8). A run stopped before its process took it is finished with
    /// nothing at the take, and no RESULT is written.
    pub fn worker_answer_call(
        h: *TestHarness,
        index: u8,
        request_id: u64,
        answer: WorkerAnswer,
    ) void {
        const dispatch = &h.server.worker_dispatch;
        const shm_slot = &dispatch.region.?.slots[index];
        const assignment = h.worker_take(index) orelse return;
        const owner = @atomicLoad(u64, &shm_slot.header.owner, .seq_cst);

        var payload_buf: [protocol.worker_result_payload_max]u8 = undefined;
        const payload: []const u8 = switch (answer) {
            .none => payload_buf[0..protocol.build_worker_result(&payload_buf, .none)],
            .named => |named| payload_buf[0..protocol.build_worker_result(&payload_buf, .{
                .named = .{
                    .operation = @intFromEnum(named.operation),
                    .id = named.id,
                    .data = named.data,
                },
            })],
            .threw => |text| payload_buf[0..protocol.build_worker_result(
                &payload_buf,
                .{ .failed = .{ .class = .threw, .text = text } },
            )],
            .failed => |failed| payload_buf[0..protocol.build_worker_result(
                &payload_buf,
                .{ .failed = .{ .class = failed.class, .text = failed.text } },
            )],
            .raw => |bytes| bytes,
        };
        // RESULT: [tag][request_id: u64 BE][payload: flag and after].
        const result = @intFromEnum(protocol.CallTag.result);
        shm_process.worker_finish(shm_slot, assignment, owner, result, request_id, payload);
        h.worker_taken[index] = 0;
    }

    /// Play a worker process whose run was stopped (`cancel = g`): its
    /// function has returned, and it finishes with nothing
    /// (`shm_process.call_finish_nothing`), or at its take if it had not
    /// taken the CALL.
    pub fn worker_stopped_answer(h: *TestHarness, index: u8) void {
        const shm_slot = &h.server.worker_dispatch.region.?.slots[index];
        const assignment = h.worker_take(index) orelse return;
        assert(shm_process.call_cancelled(shm_slot, assignment));
        const owner = @atomicLoad(u64, &shm_slot.header.owner, .seq_cst);
        shm_process.call_finish_nothing(shm_slot, assignment, owner);
        h.worker_taken[index] = 0;
    }

    /// The dispatch is resolved and nothing of it is left behind: no
    /// pending entry, no worker slot, no pipeline slot.
    pub fn worker_lifecycle_settled(h: *TestHarness) bool {
        if (h.server.pending_index.len != 0) return false;
        for (&h.server.worker_dispatch.entries) |*entry| {
            if (entry.state != .free) return false;
        }
        for (h.server.pipeline_slots) |*slot| {
            if (slot.stage != .idle) return false;
        }
        return true;
    }

    /// The request whose handler dispatches the worker, up to the
    /// worker's CALL being out. Returns the log's next op.
    pub fn dispatch_worker(h: *TestHarness) !u64 {
        // Those killed since are started again (`actors_follow`).
        h.connect_workers();
        h.sidecar.dispatch_worker_name = worker_name;
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp.expect_ok();
        h.sidecar.dispatch_worker_name = null;
        h.run_until(worker_in_flight);
        try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
        return h.wal.?.op;
    }

    /// The server process has died at a COMMIT (`Storage.commit`,
    /// `test_die_at_commit`): its transaction was rolled back, as
    /// SQLite does for one that was open when its process ended. The
    /// code after that COMMIT has run all the same, in a process that
    /// in truth no longer exists; nothing it does may reach the log,
    /// and nothing does. Another process starts on the same database
    /// and log.
    pub fn restart_after_death(h: *TestHarness) !void {
        assert(h.wal != null);
        assert(h.storage.test_died);
        const size_at_death = (try std.fs.cwd().statFile(h.wal_path)).size;
        h.server_stop();
        try std.testing.expectEqual(size_at_death, (try std.fs.cwd().statFile(h.wal_path)).size);
        h.storage.test_died = false;
        try h.server_start(true);
    }

    /// The header of the log's last entry, read from the file as the
    /// next start would find it: entry after entry, by their lengths.
    pub fn wal_entry_last(h: *TestHarness) !EntryHeader {
        return (try h.wal_last()).header;
    }

    /// The revocation the log's last entry records, or null.
    pub fn wal_revocation_last(h: *TestHarness) !?revocations.Cutoff {
        return (try h.wal_last()).revocation;
    }

    fn wal_last(h: *TestHarness) !struct {
        header: EntryHeader,
        revocation: ?revocations.Cutoff,
    } {
        assert(h.wal != null);
        // A test's log holds a few dozen entries of at most `entry_max`
        // bytes; one that holds more than this has gone wrong.
        const log_size_max = 64 * wal_framework.entry_max;
        const bytes = try std.fs.cwd().readFileAlloc(h.allocator, h.wal_path, log_size_max);
        defer h.allocator.free(bytes);

        var header: EntryHeader = undefined;
        var offset: usize = 0;
        var offset_last: usize = 0;
        var entries: u32 = 0;
        while (offset < bytes.len) : (entries += 1) {
            assert(offset + @sizeOf(EntryHeader) <= bytes.len);
            header = std.mem.bytesToValue(EntryHeader, bytes[offset..][0..@sizeOf(EntryHeader)]);
            assert(header.entry_len >= @sizeOf(EntryHeader));
            assert(header.entry_len <= wal_framework.entry_max);
            offset_last = offset;
            offset += header.entry_len;
        }
        assert(offset == bytes.len);
        // The root, and an entry after it.
        assert(entries >= 2);
        assert(header.op > 0);
        return .{
            .header = header,
            .revocation = header.revocation(bytes[offset_last..][0..header.entry_len]),
        };
    }

    pub fn server_died(h: *TestHarness) bool {
        return h.storage.test_died;
    }

    /// From here on every write to the log fails, as on a full disk:
    /// its descriptor is made to name `/dev/full`.
    pub fn wal_break(h: *TestHarness) !void {
        const full = try std.posix.open("/dev/full", .{ .ACCMODE = .WRONLY }, 0);
        defer std.posix.close(full);

        try std.posix.dup2(full, h.wal.?.fd);
    }

    /// The sidecar process the worker slot `index` names (`owner`): what
    /// a sidecar process reads, with `assignment`, to know whether a CALL
    /// is its own. It stays after the run until the next publish.
    pub fn worker_slot_owner(h: *TestHarness, index: u8) u64 {
        return h.server.worker_dispatch.region.?.slots[index].header.owner;
    }

    /// No request slot names any process: nothing for one to run.
    /// No request slot is assigned: every one free, in shared memory
    /// (`assignment` 0, rule H) and in the server's.
    pub fn request_slots_unowned(h: *TestHarness) bool {
        for (&h.server.shm_bus.region.?.slots, 0..) |*slot, index| {
            if (slot.header.assignment != 0) return false;
            if (!h.server.shm_bus.slot_available(@intCast(index))) return false;
        }
        return true;
    }

    /// No worker slot is assigned (rule H: `assignment` 0): nothing for a
    /// process to take.
    pub fn worker_slots_free(h: *TestHarness) bool {
        for (&h.server.worker_dispatch.region.?.slots) |*slot| {
            if (@atomicLoad(u64, &slot.header.assignment, .seq_cst) != 0) return false;
        }
        return true;
    }

    /// The run in worker slot `index` is stopped: `cancel = g`, its
    /// slot still assigned to its process (rule H).
    pub fn worker_slot_cancelled(h: *TestHarness, index: u8) bool {
        const entry = &h.server.worker_dispatch.entries[index];
        const header = &h.server.worker_dispatch.region.?.slots[index].header;
        return entry.assignment != 0 and
            @atomicLoad(u64, &header.cancel, .seq_cst) == entry.assignment and
            @atomicLoad(u64, &header.assignment, .seq_cst) == entry.assignment;
    }

    /// The server gave up on the primary sidecar for an answer that
    /// broke the protocol: it closed the connection and asked for the
    /// process to be killed (`kills`), and its supervisor starts
    /// another.
    pub fn sidecar_replace_closed(h: *TestHarness) void {
        assert(!h.server.sidecar_channels[0].ready);
        if (h.io.clients[sidecar_slot].connected) h.io.disconnect_client(sidecar_slot);
        h.sidecar.enabled = false;
        h.run_server_until(TestHarness.primary_closed);
        h.sidecar_restart_as_new_process(&h.sidecar);
        h.connect_sidecar();
    }

    /// The primary sidecar process ends and another takes its place.
    pub fn sidecar_replace(h: *TestHarness) void {
        h.sidecar.disconnect();
        h.run_server_until(TestHarness.sidecar_disconnected);
        h.sidecar_restart_as_new_process(&h.sidecar);
        h.connect_sidecar();
    }

    pub fn workers_in_flight_count(h: *TestHarness) u8 {
        var count: u8 = 0;
        for (&h.server.worker_dispatch.entries) |*entry| {
            if (entry.state == .in_flight) count += 1;
        }
        return count;
    }

    pub fn three_workers_in_flight(h: *TestHarness) bool {
        return h.workers_in_flight_count() == 3;
    }

    pub fn two_workers_in_flight(h: *TestHarness) bool {
        var count: u8 = 0;
        for (&h.server.worker_dispatch.entries) |*entry| {
            if (entry.state == .in_flight) count += 1;
        }
        return count == 2;
    }

    /// One submitted operation's handle has run, and nothing is in a
    /// pipeline slot.
    pub fn one_submitted_handled(h: *TestHarness) bool {
        return h.sidecar.submitted_handle_calls == 1 and h.pipeline_idle();
    }

    /// The operation the first worker's end submitted has run, and the
    /// worker its handle dispatched is out.
    pub fn first_submitted_second_in_flight(h: *TestHarness) bool {
        return h.sidecar.submitted_handle_calls == 1 and
            h.server.pending_index.len == 1 and
            h.worker_in_flight() and
            h.pipeline_idle();
    }

    /// A submitted operation's handle CALL is out and not yet answered.
    pub fn submitted_handle_pending(h: *TestHarness) bool {
        for (h.server.pipeline_slots) |*slot| {
            if (slot.stage == .handle_pending and slot.kind == .submitted) return true;
        }
        return false;
    }

    /// A pipeline slot serves a submitted operation, at any stage.
    pub fn submitted_in_slot(h: *TestHarness) bool {
        for (h.server.pipeline_slots) |*slot| {
            if (slot.stage != .idle and slot.kind == .submitted) return true;
        }
        return false;
    }

    pub fn pipeline_idle(h: *TestHarness) bool {
        for (h.server.pipeline_slots) |*slot| {
            if (slot.stage != .idle) return false;
        }
        return true;
    }

    /// `worker_lifecycle_settled` within the usual wait, as a result
    /// and not a panic: these tests are about lifecycles that hang.
    pub fn worker_lifecycle_settles(h: *TestHarness) bool {
        for (0..max_wait_ticks) |_| {
            h.tick_all();
            if (h.worker_lifecycle_settled()) return true;
        }
        return false;
    }

    /// One full lifecycle: a request whose handler dispatches the
    /// worker, the run's answer, then what its end submits: the named
    /// operation or the failure operation, whose commit resolves the
    /// dispatch; for a run that named none, entry 3 and no operation.
    pub fn run_worker_lifecycle(h: *TestHarness, answer: WorkerAnswer) !void {
        const submitted_before = h.sidecar.submitted_prefetch_calls;
        const handled_before = h.sidecar.submitted_handle_calls;

        // Those killed since are started again (`actors_follow`).
        h.connect_workers();
        h.sidecar.dispatch_worker_name = worker_name;
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp.expect_ok();
        h.sidecar.dispatch_worker_name = null;

        // The dispatch is recorded and the worker CALL goes out.
        // Nothing is submitted before the run ends.
        h.run_until(worker_in_flight);
        try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
        try std.testing.expectEqual(submitted_before, h.sidecar.submitted_prefetch_calls);
        const wal_op_dispatched = h.wal.?.op;

        h.worker_answer(answer);
        h.run_until(worker_lifecycle_settled);

        // One terminal entry resolved it: the submitted operation's
        // commit, or entry 3 for a run that named none; a run that named
        // one or failed has its end recorded before (entry 5).
        const submitted: u32 = if (answer == .none) 0 else 1;
        try std.testing.expectEqual(
            submitted_before + submitted,
            h.sidecar.submitted_prefetch_calls,
        );
        try std.testing.expectEqual(handled_before + submitted, h.sidecar.submitted_handle_calls);
        try std.testing.expectEqual(wal_op_dispatched + 1 + submitted, h.wal.?.op);
        h.prepare_next_request();
    }

    // --- Concurrent dispatch helpers ---

    /// Connect second HTTP client.
    pub fn connect_http_b(h: *TestHarness) void {
        h.io.connect_client(http_slot_b, http_listen_fd);
        h.run_until(http_b_accepted);
    }

    pub fn http_b_accepted(h: *TestHarness) bool {
        return h.io.clients[http_slot_b].accepted;
    }

    /// Inject POST on second HTTP client.
    pub fn inject_post_b(h: *TestHarness) void {
        h.post_count += 1;
        var id_buf: [32]u8 = "bbccddee22334455bbccddee22334400".*;
        const hex = "0123456789abcdef";
        id_buf[30] = hex[h.post_count / 16];
        id_buf[31] = hex[h.post_count % 16];

        var body_buf: [128]u8 = undefined;
        const body = std.fmt.bufPrint(
            &body_buf,
            "{{\"id\":\"{s}\",\"name\":\"Gadget\",\"price_cents\":200}}",
            .{id_buf},
        ) catch unreachable;
        h.io.inject_post(http_slot_b, "/products", body);
    }

    /// Wait until BOTH HTTP clients have responses.
    pub fn wait_both_responses(
        h: *TestHarness,
    ) ?struct { a: SimIO.HttpResponse, b: SimIO.HttpResponse } {
        var resp_a: ?SimIO.HttpResponse = null;
        var resp_b: ?SimIO.HttpResponse = null;
        for (0..max_wait_ticks) |_| {
            h.tick_all();
            if (resp_a == null) {
                resp_a = h.io.read_response(http_slot) orelse h.io.read_close_response(http_slot);
            }
            if (resp_b == null) {
                resp_b = h.io.read_response(http_slot_b) orelse
                    h.io.read_close_response(http_slot_b);
            }
            if (resp_a != null and resp_b != null) return .{ .a = resp_a.?, .b = resp_b.? };
        }
        return null;
    }
};

/// What the test, playing a worker process, answers a run with.
pub const WorkerAnswer = union(enum) {
    /// It returned having named no operation.
    none,
    /// It returned after `operation.<operation>(id, data)`.
    named: struct { operation: App.Operation, id: u128, data: []const u8 },
    /// It threw: its text (class `threw`).
    threw: []const u8,
    /// It failed, of any class (protocol 26): an assertion, a limit, a
    /// CALL it could not read, or a throw.
    failed: struct { class: protocol.FailureClass, text: []const u8 },
    /// A RESULT's payload, from its flag on, as it is: an answer no
    /// correct worker host gives (`protocol.parse_worker_result`
    /// refuses it, or it names what the worker may not).
    raw: []const u8,
};

pub fn two_slots_handle_pending(h: *TestHarness) bool {
    comptime assert(@import("build_options").pipeline_slots == 2);
    assert(h.server.pipeline_slots.len == 2);
    for (h.server.pipeline_slots) |*slot| {
        if (slot.stage != .handle_pending) return false;
    }
    return true;
}

pub fn slots_in_stage(h: *TestHarness, stage: anytype) u32 {
    var count: u32 = 0;
    for (h.server.pipeline_slots) |*slot| {
        if (slot.stage == stage) count += 1;
    }
    return count;
}

pub fn one_slot_handle_pending(h: *TestHarness) bool {
    return slots_in_stage(h, .handle_pending) == 1;
}

/// Play the running worker asking the database `sql`, with no
/// parameters: hand the turn over with its QUERY, run the server until
/// it answers (`reply`), and return whether the answer holds a row set
/// (a query that ran).
pub fn worker_query(h: *TestHarness, query_id: u16, sql: []const u8) bool {
    const index = h.worker_unanswered_index().?;
    const shm_slot = &h.server.worker_dispatch.region.?.slots[index];
    const exchange = worker_query_frame(h, index, query_id, sql);
    const assignment = h.worker_taken[index];
    const request_id = h.server.worker_dispatch.entries[index].request_id;

    // QUERY_RESULT: [tag][request_id][query_id][row set, if it ran].
    const static = struct {
        var buf: [protocol.frame_max]u8 = undefined;
    };
    const answer = for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        switch (shm_process.worker_reply(
            shm_slot,
            assignment,
            exchange,
            request_id,
            query_id,
            &static.buf,
        )) {
            .waiting => {},
            .answer => |answer| break answer,
            // The server answered and stopped the run in one poll (its
            // query past the most): the process looks at cancel first,
            // and its query is refused.
            .stopped => return false,
            .broken => @panic("worker_query: the server's answer is not this query's"),
        }
    } else @panic("worker_query: the server did not answer");
    assert(answer[0] == @intFromEnum(protocol.CallTag.query_result));
    assert(std.mem.readInt(u16, answer[9..11], .big) == query_id);
    return answer.len > 1 + 8 + 2;
}

/// Play the process of the run in worker slot `index` handing the turn
/// over with a QUERY of `sql`, with no parameters, and nothing more:
/// whether and when the server answers is the test's to look at. A
/// stopped run's process may hand one over that it began before the
/// stop: the steps of `shm_process.worker_query` but its look at
/// `cancel`.
pub fn worker_query_write(h: *TestHarness, index: u8, query_id: u16, sql: []const u8) void {
    _ = worker_query_frame(h, index, query_id, sql);
}

/// The k of the QUERY handed over: the next exchange of the run, by the
/// turns the slot has seen (`turn`, which only the process stores).
fn worker_query_frame(h: *TestHarness, index: u8, query_id: u16, sql: []const u8) u64 {
    const dispatch = &h.server.worker_dispatch;
    assert(dispatch.entries[index].state != .free);
    const shm_slot = &dispatch.region.?.slots[index];
    const assignment = h.worker_take(index).?;
    const turn = @atomicLoad(u64, &shm_slot.header.turn, .seq_cst);
    const k: u64 = if (turn > assignment and turn < assignment + shm_layout.assignment_step)
        turn - assignment + 1
    else
        1;

    // QUERY: [tag][request_id: u64 BE][query_id: u16 BE][sql_len: u16 BE]
    //   [sql][mode][param_count]
    // Room for SQL past the limit too: a test sends some, for the
    // server to refuse.
    const static = struct {
        var frame: [15 + 2 * protocol.sql_max]u8 = undefined;
    };
    assert(sql.len <= 2 * protocol.sql_max);
    const frame = &static.frame;
    frame[0] = @intFromEnum(protocol.CallTag.query);
    std.mem.writeInt(u64, frame[1..9], dispatch.entries[index].request_id, .big);
    std.mem.writeInt(u16, frame[9..11], query_id, .big);
    std.mem.writeInt(u16, frame[11..13], @intCast(sql.len), .big);
    stdx.copy_disjoint(.exact, u8, frame[13..][0..sql.len], sql);
    frame[13 + sql.len] = 0x01; // mode = query_all
    frame[14 + sql.len] = 0; // param_count
    const len = 15 + sql.len;
    // The steps of `worker_query` after its look at `cancel`: a process
    // that looked before the stop hands the turn over all the same.
    stdx.copy_disjoint(.exact, u8, shm_slot.response[0..len], frame[0..len]);
    shm_slot.header.response_len = @intCast(len);
    shm_slot.header.response_crc = shm_layout.crc_frame(@intCast(len), &shm_slot.response);
    @atomicStore(u64, &shm_slot.header.turn, shm_layout.exchange(assignment, k), .seq_cst);
    return k;
}

/// Tick the server alone: the sidecar answers nothing meanwhile.
pub fn run_server_ticks(h: *TestHarness, ticks: u32) void {
    for (0..ticks) |_| h.tick_server();
}

pub fn one_slot_waits_for_the_turn(h: *TestHarness) bool {
    return slots_in_stage(h, .handle_pending) == 1 and
        slots_in_stage(h, .execute_route_prefetch) == 1;
}

/// A two-trip prefetch's declarations, as a test writes them for the
/// sim sidecar to send (`route_declarations`):
///   [query_count][queries: [mode][sql_len][sql][param_count][params]]
///   [key_count][keys: [key_len][key][mode]]
/// Correct or not, as the test says.
pub const Declarations = struct {
    buf: []u8,
    len: usize,

    /// A query of all rows the test's database can run, with one
    /// text parameter.
    pub const sql = "SELECT email FROM login_codes WHERE email = ?1";
    /// The bytes `query(sql, text)` adds, the text aside.
    pub const query_size = 1 + 2 + sql.len + 1 + 1 + 2;
    /// The bytes `key` adds for a one-byte name.
    pub const key_size = 1 + 1 + 1;

    pub fn init(query_count: u8) !Declarations {
        var declarations: Declarations = .{
            .buf = try std.testing.allocator.alloc(u8, protocol.frame_max),
            .len = 0,
        };
        declarations.int(u8, query_count);
        return declarations;
    }

    pub fn deinit(declarations: *Declarations) void {
        std.testing.allocator.free(declarations.buf);
    }

    pub fn data(declarations: *const Declarations) []const u8 {
        return declarations.buf[0..declarations.len];
    }

    pub fn int(declarations: *Declarations, comptime T: type, value: T) void {
        std.mem.writeInt(T, declarations.buf[declarations.len..][0..@sizeOf(T)], value, .big);
        declarations.len += @sizeOf(T);
    }

    pub fn bytes(declarations: *Declarations, value: []const u8) void {
        const target = declarations.buf[declarations.len..][0..value.len];
        stdx.copy_disjoint(.exact, u8, target, value);
        declarations.len += value.len;
    }

    /// One query of all rows, `query_sql` with this one text parameter.
    pub fn query(declarations: *Declarations, query_sql: []const u8, text: []const u8) void {
        declarations.int(u8, @intFromEnum(protocol.QueryMode.query_all));
        declarations.int(u16, @intCast(query_sql.len));
        declarations.bytes(query_sql);
        declarations.int(u8, 1);
        declarations.int(u8, @intFromEnum(protocol.TypeTag.text));
        declarations.int(u16, @intCast(text.len));
        declarations.bytes(text);
    }

    /// The key count, then `count` keys of one query of all rows each.
    pub fn keys(declarations: *Declarations, count: u8) void {
        declarations.int(u8, count);
        for (0..count) |_| {
            declarations.int(u8, 1);
            declarations.bytes("k");
            declarations.int(u8, @intFromEnum(protocol.QueryMode.query_all));
        }
    }
};

/// The sim sidecar answers the next route_prefetch CALL with
/// `declarations`: refused at the RESULT (the failure page, `.failed`:
/// declarations over a limit or that do not parse) with the warning that
/// names `mark_text`, the one CALL was route_prefetch. It broke the
/// protocol: the sidecar's connection is closed, and the next request
/// is served by the process that replaces it.
pub fn expect_declarations_refused(
    h: *TestHarness,
    declarations: []const u8,
    mark_text: []const u8,
) !void {
    const calls_before = h.sidecar.calls_processed;
    h.sidecar.route_declarations = declarations;
    const mark = marks.check(mark_text);
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expectEqual(calls_before + 1, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    try std.testing.expect(!h.server.sidecar_any_ready());

    h.sidecar.route_declarations = null;
    h.sidecar_replace_closed();
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
    h.prepare_next_request();
}
/// A handle answer built by a test, byte by byte, for the simulated
/// sidecar to send as its RESULT's data (`handle_result_data`).
pub const Answer = struct {
    buf: []u8,
    len: usize,

    /// The status "ok", no session change, no keep, and the write count.
    pub const header_size = 2 + "ok".len + 1 + 1 + 1;

    /// The header of an answer of `write_count` writes: the rows each
    /// expects follow the write count.
    pub fn header_len(write_count: u8) usize {
        return header_size + @as(usize, write_count) * protocol.rows_expectation_size;
    }
    /// The write each test makes: one row of `login_codes`.
    pub const insert_sql = "INSERT INTO login_codes (email, code, expires_at) VALUES (?1, ?2, 1);";

    pub fn init(write_count: u8) !Answer {
        const answer = try init_status("ok", 0, write_count);
        assert(answer.len == header_len(write_count));
        return answer;
    }

    /// The status `status`, no session change, the keep byte `keep`
    /// (any byte, for the tests of the ones refused), the write count,
    /// and the rows of each write unstated (`rows_set` states them).
    pub fn init_status(status: []const u8, keep: u8, write_count: u8) !Answer {
        var answer: Answer = .{
            .buf = try std.testing.allocator.alloc(u8, Server.handle_answer_max),
            .len = 0,
        };
        answer.int(u16, @intCast(status.len));
        answer.bytes(status);
        answer.int(u8, @intFromEnum(protocol.SessionByte.none));
        answer.int(u8, keep);
        answer.int(u8, write_count);
        for (0..write_count) |_| {
            answer.int(u8, @intFromEnum(protocol.RowsKind.unstated));
            answer.int(u32, 0);
        }
        return answer;
    }

    /// State the rows write `index` (from 0) expects: any byte of kind
    /// and count, for the tests of the ones refused.
    pub fn rows_set(answer: *Answer, index: u8, kind: u8, rows: u32) void {
        const status_len = std.mem.readInt(u16, answer.buf[0..2], .big);
        const write_count_at = 2 + @as(usize, status_len) + 1 + 1;
        assert(index < answer.buf[write_count_at]);
        const at = write_count_at + 1 + @as(usize, index) * protocol.rows_expectation_size;
        answer.buf[at] = kind;
        std.mem.writeInt(u32, answer.buf[at + 1 ..][0..4], rows, .big);
    }

    pub fn deinit(answer: *Answer) void {
        std.testing.allocator.free(answer.buf);
    }

    pub fn data(answer: *const Answer) []const u8 {
        return answer.buf[0..answer.len];
    }

    pub fn int(answer: *Answer, comptime T: type, value: T) void {
        std.mem.writeInt(T, answer.buf[answer.len..][0..@sizeOf(T)], value, .big);
        answer.len += @sizeOf(T);
    }

    pub fn bytes(answer: *Answer, value: []const u8) void {
        stdx.copy_disjoint(.exact, u8, answer.buf[answer.len..][0..value.len], value);
        answer.len += value.len;
    }

    /// `[sql_len][sql][param_count][params]`, every parameter text.
    pub fn write(answer: *Answer, sql: []const u8, texts: []const []const u8) void {
        answer.int(u16, @intCast(sql.len));
        answer.bytes(sql);
        answer.int(u8, @intCast(texts.len));
        for (texts) |text| {
            answer.int(u8, @intFromEnum(protocol.TypeTag.text));
            answer.int(u16, @intCast(text.len));
            answer.bytes(text);
        }
    }

    /// The bytes `write` adds for `insert_sql` with these parameters.
    pub fn insert_size(email_len: usize, code_len: usize) usize {
        return 2 + insert_sql.len + 1 + (1 + 2 + email_len) + (1 + 2 + code_len);
    }

    /// The render's list (protocol 19): one html item, a page of
    /// `page_len` bytes. `items_size` bytes more than the page.
    pub fn page(answer: *Answer, page_len: usize) void {
        answer.items_html_header(page_len);
        fill(answer.buf[answer.len..][0..page_len], 'p');
        answer.len += page_len;
    }

    /// A page of exactly `content`, as the list's one html item: one
    /// with line breaks, each a data line of an engine's event.
    pub fn page_bytes(answer: *Answer, content: []const u8) void {
        answer.items_html_header(content.len);
        stdx.copy_disjoint(.exact, u8, answer.buf[answer.len..][0..content.len], content);
        answer.len += content.len;
    }

    /// The bytes a list of one html item takes beside its page: the
    /// count and the item's header.
    pub const items_size = 1 + protocol.item_header_size;

    fn items_html_header(answer: *Answer, page_len: usize) void {
        answer.int(u8, 1);
        answer.int(u8, @intFromEnum(protocol.ItemKind.html));
        answer.int(u32, @intCast(page_len));
    }
};

/// An answer to the browser engine carries `page` whole: its one event,
/// of one html item, is `page` with each line a data line of its own.
pub fn expect_call_page(body: []const u8, page: []const u8) !void {
    const items = [_]kissly.Item{.{ .kind = .html, .bytes = page }};
    const event_buf = try std.testing.allocator.alloc(u8, kissly.event_size(&items));
    defer std.testing.allocator.free(event_buf);

    try std.testing.expectEqualStrings(page_event(event_buf, page), body);
}

/// The event of an answer of one html item, `page`, by the build of the
/// server under test, written into `buf`.
pub fn page_event(buf: []u8, page: []const u8) []const u8 {
    return @import("sim_io.zig").page_event(buf, App.engine_build, page);
}

/// What the server gave up on, as its metrics count it
/// (`trace_event.zig`, `requests_by_failure` and its two siblings).
pub const FailureCounter = enum { requests, submitted, cron_runs };
pub const CancelOutcome = @import("framework/server.zig").CancelOutcome;
const outcome_count = std.meta.fields(CancelOutcome).len;

/// Every failure counter's value now, to compare with after.
pub const Failures = [std.meta.fields(FailureCounter).len][outcome_count]i65;

pub fn failures_counted(h: *const TestHarness) Failures {
    var counted: Failures = undefined;
    for (std.enums.values(FailureCounter), 0..) |counter, counter_index| {
        for (std.enums.values(CancelOutcome), 0..) |outcome, outcome_index| {
            const event: Trace.EventMetric = switch (counter) {
                .requests => .{ .requests_by_failure = .{ .outcome = outcome } },
                .submitted => .{ .submitted_by_failure = .{ .outcome = outcome } },
                .cron_runs => .{ .cron_runs_by_failure = .{ .outcome = outcome } },
            };
            const aggregate = h.tracer.events_metric[event.slot()];
            counted[counter_index][outcome_index] = if (aggregate) |a| a.value else 0;
        }
    }
    return counted;
}

/// Since `before`, `counter` counted `outcome` exactly `count` times,
/// and no other failure counter moved. `count` 0: none moved.
pub fn expect_failures_counted(
    h: *const TestHarness,
    before: Failures,
    counter: FailureCounter,
    outcome: CancelOutcome,
    count: i65,
) !void {
    const after = failures_counted(h);
    for (0..after.len) |counter_index| {
        for (0..outcome_count) |outcome_index| {
            const expected = before[counter_index][outcome_index] +
                @as(i65, if (counter_index == @intFromEnum(counter) and
                    outcome_index == @intFromEnum(outcome)) count else 0);
            try std.testing.expectEqual(expected, after[counter_index][outcome_index]);
        }
    }
}

/// Since `before`, no failure counter moved.
pub fn expect_no_failures_counted(h: *const TestHarness, before: Failures) !void {
    try std.testing.expectEqualDeep(before, failures_counted(h));
}

/// Bytes a test can tell apart: letters that run on from `seed`.
pub fn fill(target: []u8, seed: u8) void {
    for (target, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast((seed + index) % 26));
}

/// The email of the test's `index`th row.
pub fn row_email(buf: *[8]u8, index: usize) []const u8 {
    return std.fmt.bufPrint(buf, "w{d:0>3}", .{index}) catch unreachable;
}

/// How many rows of `login_codes` hold this email and code, every byte.
pub fn rows_holding(h: *TestHarness, email: []const u8, code: []const u8) i64 {
    const Count = struct { n: i64 };
    const sql = "SELECT count(*) AS n FROM login_codes WHERE email = ?1 AND code = ?2;";
    return (h.storage.query(Count, sql, .{ email, code }) orelse unreachable).n;
}

pub fn rows_count(h: *TestHarness) i64 {
    const Count = struct { n: i64 };
    return (h.storage.query(Count, "SELECT count(*) AS n FROM login_codes;", .{}) orelse
        unreachable).n;
}

/// A product of one in stock, for the tests of the example's CHECK
/// constraints (`examples/ecommerce-ts/schema.sql`): a write that sells
/// more than it holds breaks `product_inventory_not_negative`.
pub const lamp_insert = "INSERT INTO products (id, name, inventory) VALUES ('lamp', 'Lamp', 1);";
/// A write the schema allows, made before the one it refuses.
pub const lamp_version_bump = "UPDATE products SET version = version + 1 WHERE id = 'lamp';";
pub const lamp_oversell = "UPDATE products SET inventory = inventory - 5 WHERE id = 'lamp';";
/// SQLite's message for it, as a failure's record keeps it.
pub const lamp_oversell_refused = "CHECK constraint failed: product_inventory_not_negative";

pub const Lamp = struct { inventory: i64, version: i64 };

pub fn lamp_read(h: *TestHarness) Lamp {
    const sql = "SELECT inventory, version FROM products WHERE id = 'lamp';";
    return h.storage.query(Lamp, sql, .{}) orelse unreachable;
}

/// `count` inserts of `login_codes`, row `index` with a code of
/// `code_len(index)` bytes.
pub fn answer_with_inserts(count: u8, code_lens: []const usize) !Answer {
    assert(code_lens.len == count);
    var answer = try Answer.init(count);
    var code_buf: [65_535]u8 = undefined;
    for (code_lens, 0..) |code_len, index| {
        var email_buf: [8]u8 = undefined;
        const code = code_buf[0..code_len];
        fill(code, @intCast(index));
        answer.write(Answer.insert_sql, &.{ row_email(&email_buf, index), code });
    }
    return answer;
}

/// Every row `answer_with_inserts` wrote, every byte of it.
pub fn expect_rows_inserted(h: *TestHarness, code_lens: []const usize) !void {
    var code_buf: [65_535]u8 = undefined;
    for (code_lens, 0..) |code_len, index| {
        var email_buf: [8]u8 = undefined;
        const code = code_buf[0..code_len];
        fill(code, @intCast(index));
        const email = row_email(&email_buf, index);
        try std.testing.expectEqual(@as(i64, 1), rows_holding(h, email, code));
    }
    try std.testing.expectEqual(@as(i64, @intCast(code_lens.len)), rows_count(h));
}

/// Requests whose handlers dispatch two workers each, until the table
/// of pending dispatches is full.
pub fn fill_pending_index(h: *TestHarness) !void {
    // The places dispatches in flight share; the rest are held ones'.
    const pending_max = constants.in_flight_workers_max;
    comptime assert(constants.in_flight_workers_max % 2 == 0);
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.dispatch_worker_name_second = worker_name_second;
    for (0..pending_max / 2) |_| {
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp.expect_ok();
        h.prepare_next_request();
    }
    h.sidecar.dispatch_worker_name = null;
    h.sidecar.dispatch_worker_name_second = null;
    try std.testing.expectEqual(pending_max, @as(usize, h.server.pending_index.len));
}
