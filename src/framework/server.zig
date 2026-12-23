const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const http = @import("http.zig");
const failure_page = @import("failure_page.zig");
const cross_site = @import("cross_site.zig");
const http_response = @import("http_response.zig");
const ConnectionType = @import("connection.zig").ConnectionType;
const ResponsePool = @import("response_pool.zig").ResponsePool;
const Time = @import("time.zig").Time;
const constants = @import("constants.zig");
const marks = @import("marks.zig");
const fw_worker = @import("worker.zig");
const cron = @import("cron.zig");
const revocations = @import("revocations.zig");
const ServerStreamsType = @import("server_streams.zig").ServerStreamsType;
const ServerWorkersType = @import("server_workers.zig").ServerWorkersType;
const ServerFailuresType = @import("server_failures.zig").ServerFailuresType;
const FailureWriter = @import("failure_record.zig").Writer;
const FailureCause = @import("failure_record.zig").Cause;
const TableSet = @import("storage.zig").TableSet;
const checksum = @import("checksum.zig").checksum;
const log = marks.wrap_log(std.log.scoped(.server));
const Trace = @import("../trace.zig");

/// Per-sidecar-connection transport state. One channel per sidecar
/// Unix-socket connection; lives in `Server.sidecar_channels` (a
/// plain fixed-size array). Sidecar dispatch records its binding on
/// `slot.channel`; native dispatch leaves `slot.channel` null.
///
/// `ready` reflects READY-handshake state: set true on a valid READY
/// frame, cleared on close. Sidecar dispatch refuses channels with
/// `ready == false`.
///
/// A channel is not an exclusive resource. One sidecar process polls
/// every SHM slot, so it has as many requests in flight as there are
/// pipeline slots; each of those slots names the same channel. What
/// `slot.channel` records is whose death cancels the request
/// (`sidecar_on_close`), not a lock.
///
/// Design history (recorded so we don't relitigate):
///
/// The slot/channel split (57c5b82) first modelled the channel as a
/// pool resource held by one slot at a time, with an invariant that
/// at most one slot held any channel. With `sidecar_count = 1` that
/// put one request in flight to the sidecar whatever the slot count:
/// 35k req/s became 6k at 64 connections, found only on 2026-12-04
/// because no gate measures the sidecar path. Before the split, slot
/// `i` was pinned to connection `i % sidecar_count`, several slots to
/// a connection; the split kept the pinning out and lost the
/// cardinality with it.
///
/// A parallel busy bitset (`IOPSType`, then the `ClientSessions`
/// shape) was tried and dropped: `slot.channel` already says which
/// slots a channel serves. The slot pool is the single source of
/// truth; the channel array carries only persistent connection state.
///
/// Spreading requests over several sidecar processes needs each
/// process to know which SHM slots are its own, which the protocol
/// does not say yet (`protocol.zig`, READY). Until then the first
/// ready channel carries everything and any other is a standby.
pub const SidecarChannel = struct {
    ready: bool = false,
    /// The sidecar process on this connection, by the id it gave in
    /// READY; 0 while not ready. A worker is given to a process by
    /// this id, and the id is what tells the server which workers a
    /// connection that closed took with it.
    process: u64 = 0,
    /// The code that process answers with, as its READY said; 0 for
    /// unknown. Copied into each record of a CALL it answered
    /// (`server_failures.zig`); kept past the close until the slots
    /// that held the channel are recorded (`sidecar_on_close`).
    handlers_fingerprint: u128 = 0,
    /// What the process runs, as its READY said: requests (handlers,
    /// in a pipeline slot: `ready_channel`), or one worker's run at a
    /// time (`Workers.worker_channel_idle`). Never both: killing a
    /// worker process to stop its run must stop nothing else.
    role: @import("protocol.zig").ProcessRole = .requests,
    /// A worker process's pid, as the kernel gave it for its connection
    /// (`Connection.peer_pid`), kept from its READY to its close; 0 for
    /// a request process and before READY. The bus forgets the pid as
    /// the connection closes, and every close of a worker process's
    /// connection asks its kill (`sidecar_on_close`): the close frees
    /// its run's entry, which is right only for a process that is gone
    /// (I7, I8).
    worker_pid: std.posix.pid_t = 0,
    /// This connection's process was asked killed (`sidecar_kill_record`),
    /// once, whoever ended the connection: the server, which asks as it
    /// gives up on it (`terminate_sidecar_connection`), or the bus on its
    /// own (`sidecar_on_close`). Never while ready.
    kill_asked: bool = false,
};

/// The server orchestrator, parameterized on the App, IO, and Storage types.
/// In production, IO is the real epoll-based implementation and Storage is SqliteStorage.
/// In simulation, IO is SimIO and Storage is SqliteStorage(:memory:).
///
/// App provides the domain types and functions:
///   Types: Message, Operation, Status
///   Functions: translate, encode_response, HandlersType
///   Type constructors: StateMachineType(Storage), Wal
///
/// This is the equivalent of TigerBeetle's Replica — it owns all connections,
/// drives the tick loop, and mediates between network IO and the state machine.
// Batching investigation 2026-05-05: counters that fire only when the
// TIGER_BATCH_PROFILE env var is set. Used to characterize pipeline
// saturation under load (X1 experiment) before specing the auto-batcher
// geometry. These can be removed once the batching plan lands.
var _batch_profile_enabled: bool = false;
var _batch_profile_total: u64 = 0;
var _batch_profile_suspended: u64 = 0;

pub fn batch_profile_init() void {
    _batch_profile_enabled = std.posix.getenv("TIGER_BATCH_PROFILE") != null;
}

/// Pipeline stage for each slot. Single source of truth for both the
/// dispatch state machine (server.zig commit_dispatch loop) and the
/// tracer (trace_event.zig imports `.Tag` directly). At file scope so
/// trace_event.zig can import without depending on `ServerType`'s
/// generic parameters. Mirrors TB's `CommitStage` at
/// `vsr/replica.zig:84`.
///
/// Stages progress forward: idle → route → prefetch → handle → render →
/// idle. Sidecar additions (`docs/internal/decision-runtime-topology.md`):
/// - `route_prefetch_pending`: 2-RT slot awaiting sidecar's
///   route+prefetch RESULT
/// - `handle_pending`: slot awaiting sidecar's handle RESULT
/// - `execute_route_prefetch`: framework runs declared prefetch SQL,
///   sends handle_render CALL → transitions to `.handle_pending`
/// - `execute_writes`: framework applies parsed handle writes
///   (sidecar-only stage between handle_pending and render)
/// For native ops, all stages complete in one tick. For sidecar ops,
/// `route_prefetch_pending`/`handle_pending` span ticks until
/// `on_frame` fires `commit_dispatch_resume`.
pub const CommitStage = enum {
    idle,
    route,
    prefetch,
    handle,
    handle_pending,
    route_prefetch_pending,
    execute_route_prefetch,
    execute_writes,
    render,
};

/// What is known about a request whose slot is cancelled, and
/// so what its client is told. Every answer is 200; the page
/// says what happened. Public, and outside `ServerType`, for the
/// tracer: the server counts the requests, submitted operations and
/// cron runs that end in each (`trace_event.zig`, `requests_by_failure`,
/// `submitted_by_failure`, `cron_runs_by_failure`).
pub const CancelOutcome = enum {
    /// The app does not accept this request. Same response as a
    /// request no route pattern matches.
    unmapped,
    /// The failure page: nothing was applied, and asking again
    /// can work (`failure_page.Outcome.nothing_applied`).
    nothing_applied,
    /// As `nothing_applied`, for an answer refused for room the
    /// server lacks now (the pending index, the large response
    /// buffers): the client is told the same. Its own name for
    /// a cron, whose run refused for room is not a failure and
    /// does not back off (`cron.Outcome.no_room`).
    no_room,
    /// The failure page: nothing was applied, and the request
    /// as it is cannot succeed (`failure_page.Outcome.failed`).
    failed,
    /// As `failed`, for a handle that dispatches a worker while
    /// the server has no log to record it in
    /// (`dispatches_have_log`): asking again will not help
    /// until the server is restarted. Its own name for a cron,
    /// whose run is not at fault and does not back off (it ends
    /// `cron.Outcome.no_room`), and for a worker completion,
    /// whose dispatch ends dead at once, as for `failed`.
    no_log,
    /// As `failed`, for a sidecar's answer that breaks the
    /// protocol: it does not parse, or is over a limit the SDK
    /// refuses at the call, so no correct sidecar sends it,
    /// whatever its handlers or the client do. The connection
    /// of its process is closed after the request is answered
    /// (`docs/internal/decision-sidecar-fault-model.md`).
    violation,
    /// The failure page: the writes committed and the page could
    /// not be produced (`failure_page.Outcome.saved_not_shown`).
    saved_not_shown,
};

pub fn ServerType(comptime App: type, comptime IO: type, comptime Storage: type) type {
    comptime {
        // Validate App declarations — good errors at the boundary, not inside the guts.
        assert(@hasDecl(App, "Message"));
        assert(@hasDecl(App, "HandlersForType"));
        assert(@hasDecl(App, "StateMachineWithType"));
        assert(@hasDecl(App, "Wal"));
        assert(@hasDecl(App, "translate"));
        assert(@hasDecl(App, "encode_response"));

        // Framework contracts on App types.
        // Status must have .ok — framework uses it for control flow (render vs close).
        assert(@hasField(App.Status, "ok"));
        // Message must have .operation field.
        assert(@hasField(App.Message, "operation"));
        // Operation must have .is_mutation() — framework uses it for WAL decisions.
        assert(@hasDecl(App.Operation, "is_mutation"));
    }

    const Connection = ConnectionType(IO, App.request_body_max);
    const ServerStreams = ServerStreamsType(Connection, App.live_operations.len);
    const Streams = ServerStreams.Streams;
    const HandleRender = @import("sidecar_dispatch.zig").HandleRenderType(App.body_max);
    // Resolved Handlers — native or sidecar, selected at comptime.
    // Handlers are per-slot on the server. The SM doesn't see handlers.
    const Handlers = App.HandlersForType(Storage, IO);
    const Wal = App.Wal;
    // What a sidecar answered, read from bytes into a slot's sidecar state.
    const SidecarAnswer = @import("sidecar_answer.zig").SidecarAnswerType(App);

    // A connection for each request process, and one for each worker
    // process (`SidecarChannel.role`).
    const sidecar_connections_max: u8 = App.sidecar_count + constants.worker_processes_max;

    // Socket bus — control plane for sidecar READY handshake and
    // lifecycle detection. No data frames — all traffic is SHM.
    //
    // The server sends nothing on it, so each connection's send queue
    // is the bus's least. It was sized for a CALL and its queries per
    // slot, from when CALLs went over the socket: a pool message of
    // `frame_max` for each, which, for every worker process's
    // connection as well, would hold hundreds of megabytes that are
    // never used.
    const SidecarBus = blk: {
        const mbus = @import("message_bus.zig");
        const proto = @import("protocol.zig");
        break :blk mbus.MessageBusType(IO, .{
            .send_queue_max = 2,
            .frame_max = proto.frame_max,
            .connections_max = sidecar_connections_max,
        });
    };

    // SHM dispatch — 1-RT and 2-RT protocol over shared memory.
    const ShmBus = @import("shm_bus.zig").SharedMemoryBusType(.{
        .slot_count = @import("constants.zig").pipeline_slots_max,
    });

    // Worker dispatch — concurrent CALL/RESULT over a separate SHM region.
    const WorkerDispatch = @import("worker_dispatch.zig").WorkerDispatchType(
        @import("constants.zig").in_flight_workers_max,
    );

    // Pipeline slot count. Slots and channels are independent pools:
    // `constants.pipeline_slots_max` sizes the slot pool;
    // `sidecar_count` sizes the channel array. Sidecar dispatch records
    // its channel binding on `slot.channel`; native dispatch leaves it
    // null. Every slot can be in flight to the same channel at once.
    const slots_max: u8 = constants.pipeline_slots_max;
    const StateMachine = App.StateMachineWithType(Storage);

    comptime {
        // Validate StateMachine interface — framework services.
        assert(@hasDecl(StateMachine, "set_time"));
        assert(@hasDecl(StateMachine, "begin_batch"));
        assert(@hasDecl(StateMachine, "commit_batch"));
        assert(@hasDecl(StateMachine, "resolve_identity"));
        assert(@hasField(StateMachine, "secret_key"));
        assert(@hasField(StateMachine, "now_ms"));
    }

    return struct {
        const Server = @This();
        /// Its workers and crons (`server_workers.zig`).
        const Workers = ServerWorkersType(App, Server);
        /// Its failures' references, lines and records (`server_failures.zig`).
        pub const Failures = ServerFailuresType(App, Server);

        pub const connections_max = constants.connections_max;

        /// Number of pipeline slots — one per sidecar connection.
        /// Native handlers (no sidecar) use 1 slot (synchronous).
        /// Sidecar handlers use N slots (one per bus connection).
        pub const pipeline_slots_max: u8 = slots_max;

        comptime {
            assert(connections_max <= std.math.maxInt(u32));
            assert(pipeline_slots_max >= 1);
        }

        /// The most bytes of a handle answer, and why
        /// (`SidecarAnswer.handle_answer_max`).
        pub const handle_answer_max = SidecarAnswer.handle_answer_max;
        const proto_limits = @import("protocol.zig");

        comptime {
            // Whatever a bus delivers fits: a shared-memory slot holds
            // at most `frame_max` bytes of RESULT, and so does a frame
            // of the control socket (`sidecar_on_frame`).
            const shm_response = @FieldType(ShmBus.SlotPair, "response");
            assert(@sizeOf(shm_response) - proto_limits.result_prefix_size <= handle_answer_max);
            const socket_frame_max = SidecarBus.Connection.buf_max -
                SidecarBus.Connection.frame_header_size;
            assert(socket_frame_max - proto_limits.result_prefix_size <= handle_answer_max);
        }

        // CommitStage lives at file scope (above `pub fn ServerType`)
        // so trace_event.zig imports it directly. See top of this file.

        const PipelineResponse = App.PipelineResponse;

        /// Per-slot sidecar state (`SidecarAnswer.Slot`).
        const SidecarSlot = SidecarAnswer.Slot;

        /// Pipeline slot — owns all per-request state for one in-flight pipeline.
        /// A sidecar serves any number of slots at once (see
        /// `SidecarChannel`). A native operation finishes within the
        /// dispatch that started it, so it never holds a slot across ticks.
        pub const PipelineSlot = struct {
            stage: CommitStage = .idle,
            /// What the slot runs, set where it is taken, `.none` when
            /// it is idle: a request (`connection`), an operation
            /// submitted for a worker's ended run
            /// (`sidecar.worker_completes_op`: the dispatch it
            /// resolves), or a run of a cron (`cron_index`), or a
            /// stream's re-render (`stream`: its connection's request,
            /// dispatched again). Only a request has a client to
            /// answer; a re-render's page is an event of its stream,
            /// and a submitted operation and a cron run have no page
            /// sent; none of the three changes a session (`invariants`
            /// pairs each kind with its field).
            kind: Kind = .none,
            /// Which connection is currently in the pipeline.
            connection: ?*Connection = null,
            /// With `.cron`: the cron's index in the schedule
            /// (`App.crons`, `cron_schedule`).
            cron_index: ?u8 = null,
            /// The message being processed — stored across ticks for async.
            msg: ?App.Message = null,
            /// Pipeline response from handle stage — persists to render stage.
            pipeline_resp: ?PipelineResponse = null,
            /// Prefetch cache — persists from prefetch to render. Set by
            /// native ops; sidecar ops use `slot.sidecar` instead.
            cache: ?Handlers.Cache = null,
            /// Who is asking, for a request: its connection's identity
            /// (`Connection.identity`), resolved from the cookie once per
            /// request and the same on every slot the request takes.
            /// Null for a worker's completion and a cron's run, which
            /// have no browser.
            identity: ?App.Identity = null,
            /// The operation's time: the server's clock
            /// (`StateMachine.now_ms`) when the operation took this slot,
            /// in milliseconds since the Unix epoch. Fixed for the
            /// operation's life: every phase sees it, every CALL of the
            /// operation carries it (`protocol.operation_context_size`),
            /// and its log entry and the dispatches it records are
            /// stamped with it (in seconds, the log's unit). A worker's
            /// completion is an operation of its own and takes its own.
            /// Stable within an operation; not an ordering between
            /// operations, as the wall clock may step back. Zero when
            /// the slot is idle.
            now_ms: i64 = 0,
            /// The operation's reference, taken with its time and as
            /// fixed: on its failure page, in every log line about it,
            /// and in its record (`server_failures.zig`). Random,
            /// never zero; zero when the slot is idle.
            reference: u128 = 0,
            /// The seed of its handlers' randomness, taken with the
            /// reference (`Failures.slot_reference_take`); zeros when idle.
            random: @import("handler_random.zig").HandlerRandom = .{ .seed = @splat(0) },
            /// The sidecar did not answer this slot's CALL in time: its
            /// connection is being closed for it, and the close cancels
            /// the slot as a time limit, not a death.
            time_limit_passed: bool = false,
            /// Tick the CALL the slot waits on was sent. The response
            /// timeout closes the connection of a sidecar that takes
            /// longer than that to answer it (`timeout_sidecar_response`):
            /// it counts from each CALL, not from the request, so the
            /// first of two round trips, or a wait for the mutation
            /// turn, is not taken for a slow sidecar.
            pending_since: u32 = 0,
            /// Sidecar per-slot state. Populated when stage is in the
            /// sidecar set (route_prefetch_pending, handle_pending,
            /// execute_writes, plus sidecar-side handle/render).
            sidecar: SidecarSlot = .{},
            /// Channel acquired for this dispatch, or null for native
            /// dispatch. Acquired in `try_dispatch`'s `.sidecar` arm,
            /// released in `pipeline_reset`. The channel pins this
            /// slot to one sidecar Unix-socket connection for the
            /// dispatch's lifetime; on channel close, slots whose
            /// `.channel` matches are recovered.
            channel: ?*SidecarChannel = null,
            /// The large response buffer this request's page needs, held
            /// from the handle RESULT that was accepted until the render
            /// hands it to the connection (`response_pool.zig`). Null for
            /// a page that fits the connection's own buffer. The whole
            /// interval is one dispatch: between dispatches no slot
            /// holds one (`invariants`).
            response_large: ?*ResponsePool.Buffer = null,
            /// A native handle's commit kept at least one write or
            /// dispatched at least one worker: set where the commit
            /// succeeds (`commit_handle`), read by the render, which
            /// may say the changes were saved only when this is true.
            /// A mutation's handle can return an outcome and write
            /// nothing (a refusal, a not-found). False again at
            /// `pipeline_reset` (`reset` takes the defaults).
            native_applied: bool = false,
            /// The stream this slot renders: its first render (a
            /// request that opened it, `.request`) or a re-render
            /// (`.stream`), from the dispatch that started the render
            /// (`stream_render_start`) until it ends (`stream_page`'s
            /// callers, or `pipeline_reset`).
            stream: ?u8 = null,
            /// The tables the statements run for this slot read
            /// (`slot_reads_begin`, `slot_reads_end`): what a stream's
            /// render read, kept to know when it is due.
            reads: TableSet = 0,
            /// The commit counter when this slot's statements first ran
            /// (`slot_reads_begin`): a stream keeps a counter no later
            /// than it (`stream_page`), or a write its render missed
            /// would not make it due.
            reads_counter: ?u64 = null,
            /// A stream's render cancelled after the sidecar answered it
            /// (the answer was refused, or failed): `.failed` to the
            /// streams, whose wait after a re-render counts its time.
            /// False for one cut short with no answer (`.cut`): its
            /// sidecar was killed or its connection closed
            /// (`cancel_slot`, `stream_release`).
            stream_answered: bool = false,
            /// The CALLs sent for its operation so far, and the stage the
            /// last waits in (`Failures.call_sent`): which CALL a record
            /// holds.
            call_number: u8 = 0,
            call_stage: CommitStage = .idle,

            /// Reset pipeline state to idle. Uses struct default init —
            /// total by construction, can't miss a field when new ones are added.
            /// A buffer the slot holds is given back first (`pipeline_reset`).
            fn reset(slot: *PipelineSlot) void {
                assert(slot.response_large == null);
                assert(slot.stream == null);
                slot.* = .{};
            }

            const Kind = enum { none, request, submitted, cron, stream };
        };

        /// Log metrics every 10,000 ticks (~100s at 10ms/tick).
        const metrics_interval_ticks = constants.metrics_interval_ticks;

        /// If a slot has waited for the sidecar's RESULT for this many
        /// ticks, the sidecar's connection is terminated: a stuck
        /// handler (infinite loop, deadlocked await, long GC) would
        /// otherwise hold its slot for good.
        const sidecar_response_timeout_ticks = constants.sidecar_response_timeout_ticks;

        // --- Fields ---

        io: *IO,
        state_machine: *StateMachine,
        tracer: *Trace.Tracer,
        time: Time,

        listen_fd: IO.fd_t,

        connections: []Connection,
        connections_used: u32,
        /// The limit is a bound, not a fault: clients beyond it wait in
        /// the kernel's listen queue until a connection closes. It is
        /// said once so that an operator can know the limit was met.
        connections_limit_logged: bool = false,

        /// TB pattern: suspended connections queue. Connections with
        /// a complete request that couldn't be dispatched (no free
        /// pipeline slot). Drained when a slot frees up.
        suspended_head: ?*Connection = null,
        suspended_tail: ?*Connection = null,

        wal: ?*Wal,
        /// The failure record (`failure_record.zig`), when the server
        /// keeps one: set after `init` by whoever opened it, as
        /// `wire_sidecar` is called after it (main.zig, `--failures`).
        failures: ?*FailureWriter = null,
        /// Failure pages show their record (`--failures-on-page`).
        failure_development: ?*failure_page.Development = null,
        /// Cross-site writes refused: their warnings (`cross_site.zig`).
        cross_site_refusals: cross_site.Refusals = .{},
        /// Since the log stopped taking writes (`Wal.disabled`): the
        /// dispatches made, which exist in memory only, and the
        /// dispatches of before that ended, which the log still holds
        /// as unfinished. Reported by `log_off_report`.
        log_off_dispatches: u64,
        log_off_completions: u64,
        /// Assembly scratch — used by wal.append_writes to build the entry
        /// (header + writes) before writing to disk.
        wal_scratch: [@import("wal.zig").entry_max]u8 = undefined,
        /// Recording scratch — WriteView records SQL writes here during commit.
        /// Separate from wal_scratch to avoid aliasing in append_writes.
        /// It holds only writes, a part of a body: `wal.body_max`.
        wal_record_scratch: [@import("wal.zig").body_max]u8 = undefined,
        /// What the native handle that is running dispatches
        /// (`worker.zig`). One buffer: a native handle runs to its end
        /// and is committed before the next begins.
        native_dispatches_buf: [fw_worker.section_max]u8 = undefined,

        /// Worker pending dispatch index — tracks unresolved worker dispatches.
        /// Rebuilt from WAL on startup, updated on dispatch/completion/dead.
        pending_index: Wal.PendingIndex = .{},
        /// The crons' schedule: which is due, which runs (`cron.zig`).
        /// Built at init from `App.cron_intervals_ticks`, every cron
        /// due; nothing of it is kept across a restart. A run is started
        /// where a worker's completion is (`cron_try_start`), and only
        /// with a sidecar ready.
        cron_schedule: cron.Schedule,
        /// The streams of live updates and the connections that carry
        /// them (`server_streams.zig`).
        live: ServerStreams,

        tick_count: u32,
        /// The pipeline slots, `pipeline_slots_max` of them: the state
        /// of each request in flight. A slot's index is its place in
        /// this slice (`slot_index`), and its index in the shared
        /// memory region.
        ///
        /// On the heap, allocated once in `init` and freed in `deinit`:
        /// held by value, the slots would sit on the stack `init`
        /// returns the Server on (and on every test's). A slot is
        /// about 400 KB, nearly all of it the sidecar's two buffers:
        /// `handle_buf` (`handle_answer_max`, 262,134 bytes) and
        /// `declarations_buf` (`protocol.declarations_max`, 131,072).
        /// The rest follows the project's `body_max`. That is about
        /// 1.6 MB at the default 4 slots and about 12.7 MB at the
        /// largest build's 32, past an 8 MiB stack.
        /// The slice never moves: a slot's address is stable for the
        /// life of the Server.
        pipeline_slots: []PipelineSlot,
        /// The large response buffers a sidecar's page over a
        /// connection's own send buffer borrows (`response_pool.zig`,
        /// which says who holds one when). Allocated in `init`.
        response_pool: ResponsePool,
        /// Which slot holds the exclusive write lock (null = free).
        /// SQLite WAL mode allows concurrent reads but one writer.
        /// Acquire/release are bracketed within commit_handle (native)
        /// and commit_execute_writes (sidecar); the lock is always free
        /// between dispatches because commit_dispatch_entered blocks
        /// re-entry. Reachability audit 2026-05-09.
        handle_lock: ?u8 = null,
        /// Re-entrancy guard for commit_dispatch (TB pattern at
        /// `vsr/replica.zig:448, 4371-4544`). Server-level (one per
        /// process) rather than per-slot — prevents cross-slot
        /// recursion when a callback fires
        /// `commit_dispatch_resume(slot_b)` mid-`commit_dispatch(slot_a)`.
        /// Per Decision A in
        /// `docs/internal/decision-runtime-topology.md`.
        ///
        /// Stack-frame guard ONLY: set on dispatch entry, cleared on
        /// every exit (including early return into a callback-pending
        /// stage). Holding it across the async wait would block other
        /// concurrent slots from dispatching. TB's invariant is wider
        /// (matches its serial commit chain) but doesn't fit our N-slot
        /// model. See substep 2.3b-2 commit message for the audit.
        commit_dispatch_entered: bool = false,
        /// True if this dispatch finished a request (rendered response
        /// or unmapped error). Set by completion paths; cleared in
        /// `commit_dispatch`'s defer after the eager-drain decision
        /// is made. Busy/error resets must NOT set this — the just-
        /// suspended connection would be drained back in and recurse
        /// under sustained-fault tests.
        ///
        /// Symmetric with `commit_dispatch_entered`: set at the
        /// completion site, cleared in defer. The defer asserts the
        /// slot reached idle when it was set, providing the pair
        /// invariant against the set sites.
        ///
        /// One server-level flag for N slots is safe because
        /// `commit_dispatch_entered` guarantees non-re-entrancy — at
        /// most one slot's completion is in flight at a time.
        commit_dispatch_completed: bool = false,

        // --- Sidecar dispatch state (substep 2.3b migration) ---
        // Server-owned identifiers + the mutation turn for
        // the unified pipeline. Currently coexist with sidecar_dispatch's
        // copies during the migration window; the deletion checklist
        // removes the dispatcher's copies once on_frame is fully rewired.

        /// Monotonic SHM CALL request_id counter. Was on
        /// `sidecar_dispatch.next_request_id` — moves to server so
        /// `on_frame` can look up by request_id directly against
        /// `pipeline_slots`. Substep 2.3c widens to u64.
        sidecar_next_request_id: u64 = 1,

        /// Monotonic sequence counter: the order in which requests
        /// reached the sidecar. Orders the slots that wait for the
        /// mutation turn.
        sidecar_next_sequence: u32 = 1,

        /// The mutation turn: the slot whose mutation is between
        /// reading its rows and committing its writes (null = free).
        ///
        /// A handler computes its writes from the rows prefetched for
        /// it. A second mutation that read its rows before the first
        /// one's writes were committed would overwrite them with
        /// values computed from the old rows (measured 2026-12-04:
        /// 2,000 concurrent transfers of 1, all answered ok, 500
        /// applied, four slots). So one mutation at a time, as
        /// TigerBeetle commits one prepare at a time. Reads take no
        /// turn and use every free slot.
        ///
        /// Taken before the rows are read, given back when the slot is
        /// reset or its guess at the operation is dropped. A mutation
        /// that finds the turn taken waits its turn: a connection in
        /// `mutation_waiting`, or, once it holds a slot and the route
        /// result, the slot in `.execute_route_prefetch`.
        mutation_turn: ?u8 = null,
        mutation_waiting_head: ?*Connection = null,
        mutation_waiting_tail: ?*Connection = null,

        /// Per-slot handlers — domain dispatch (native or sidecar).
        /// Each handler instance owns its per-request state and, for
        /// sidecar, its paired client pointer. Zero-size for native
        /// handlers (comptime-eliminated).
        ///
        /// Handlers MUST be per-slot, not shared. A shared handler
        /// requires pointer-swapping per dispatch (setting the client
        /// pointer before each call). With concurrent slots, a missed
        /// swap sends a CALL to the wrong sidecar. Per-slot handlers
        /// are permanently wired — no swap, no bug.
        handlers: [pipeline_slots_max]Handlers = .{@as(Handlers, .{})} ** pipeline_slots_max,

        // Sidecar infrastructure — embedded in the Server (TB pattern:
        // Replica embeds MessageBus). The SHM-backed fields stay
        // `undefined` until `wire_sidecar` initializes them; tick-side
        // SHM operations gate on `sidecar_bus_wired` so pure-native
        // binaries (no `--sidecar` paired) never read the undefined
        // state.
        shm_bus: ShmBus = .{},
        worker_dispatch: WorkerDispatch = .{},
        sidecar_bus: SidecarBus = undefined,

        /// Runtime flag: has `wire_sidecar` (or `wire_sidecar_test`)
        /// been called? `shm_bus`, `sidecar_bus`, and
        /// `worker_dispatch` are `undefined` until then. Tick-side SHM
        /// operations and readiness probes gate on this flag to stay
        /// safe when a binary is started without `--sidecar` (no
        /// sidecar paired, no listener, SHM region never allocated).
        /// Functions that read SHM state behind structurally-unreachable
        /// paths instead `assert(server.sidecar_bus_wired)` to document
        /// the invariant.
        sidecar_bus_wired: bool = false,

        /// Per-sidecar-connection transport state. Plain fixed-size
        /// array; `sidecar_channels[i]` corresponds to
        /// `sidecar_bus.connections[i]`. The slots a channel serves
        /// are those whose `slot.channel` points at it. Freshness
        /// invariants are enforced in `server.invariants()` under
        /// `constants.verify`. See the `SidecarChannel` declaration
        /// for the design-journey notes.
        sidecar_channels: [sidecar_connections_max]SidecarChannel =
            .{@as(SidecarChannel, .{})} ** sidecar_connections_max,

        /// The sidecar processes the server gave up on for cause (no
        /// answer in time, an answer that breaks the protocol, a worker
        /// process that did not stop a run: `sidecar_kill_ask`), by the
        /// pid the kernel gave at accept, indexed by connection. The
        /// server only records them (`terminate_sidecar_connection`):
        /// it makes no syscall to kill, and the simulation has no
        /// processes. Whoever runs the server takes them
        /// (`sidecar_kill_take`) and kills (main.zig).
        ///
        /// At most one per connection (`SidecarChannel.kill_asked`): the
        /// server asks as it gives up on one, and a worker process's
        /// close asks if the server had not. Its index is accepted
        /// again only in `tick`, which asserts that every kill was
        /// taken since the last. No worker run is sent while one waits
        /// (`Workers.dispatch_pending_workers`).
        sidecar_kills: [sidecar_connections_max]?std.posix.pid_t =
            .{@as(?std.posix.pid_t, null)} ** sidecar_connections_max,

        /// Whether any sidecar connection is ready.
        ///
        /// Two independent channels must both be up:
        /// - Data channel (SHM): shm_bus.ready — set once at init,
        ///   indicates the SHM region exists and is mapped.
        /// - Control channel (Unix socket): `sidecar_channels[i].ready` —
        ///   set after the READY handshake, cleared on disconnect.
        ///
        /// The control channel gates dispatch because it's the only way
        /// to detect sidecar liveness. A process that opens SHM but
        /// never sends READY is treated as not connected (its requests
        /// get the failure page, nothing applied).
        /// The supervisor enforces the startup sequence: sidecar connects
        /// via Unix socket, sends READY, then starts polling SHM.
        ///
        /// Read by main.zig for supervisor wiring and by
        /// `dispatch_sidecar` to gate dispatch.
        pub fn sidecar_any_ready(server: *const Server) bool {
            comptime assert(App.sidecar_count > 0);
            if (!server.sidecar_bus_wired) return false;
            if (!server.shm_bus.ready) return false;
            for (&server.sidecar_channels) |*channel| {
                // A worker process takes no request.
                if (channel.ready and channel.role == .requests) return true;
            }
            return false;
        }

        /// True iff some sidecar is in the handshake window: the Unix
        /// socket has been accepted (`Connection.state == .connected`)
        /// but the READY frame hasn't been processed yet
        /// (`!sidecar_channels[i].ready`).
        ///
        /// Distinguishes transient startup races from permanent
        /// unavailability. A request arriving during this window
        /// should **suspend**, not get the failure page — the next tick's
        /// `tick_connections` drains any pending READY, then
        /// `resume_suspended` re-dispatches. Reproducibly exercised
        /// by `sim_sidecar_lifecycle.zig`'s "HTTP before READY → suspend then
        /// succeed" and "startup race" tests.
        pub fn sidecar_any_connection_in_handshake(server: *const Server) bool {
            comptime assert(App.sidecar_count > 0);
            if (!server.sidecar_bus_wired) return false;
            // Any connection: which role a process has is known from
            // its READY, and a connection takes the first free index.
            for (0..sidecar_connections_max) |i| {
                if (server.sidecar_channels[i].ready) continue;
                if (server.sidecar_bus.connections[i].state == .connected) return true;
            }
            return false;
        }

        /// What the event loop does next, between two ticks.
        pub const Wait = union(enum) {
            /// The tick period is over: call `tick`.
            tick,
            /// A request is with the sidecar. Its answer arrives in
            /// shared memory, which wakes nothing: run the IO that is
            /// ready and call `poll`, without waiting.
            poll,
            /// Nothing is in flight: wait for IO, for at most this long.
            /// The wait must end at the first completion, because that
            /// completion may have sent the sidecar a request.
            block_ns: u64,
        };

        /// Decide what the event loop does next, `elapsed_ns` after the
        /// last tick began.
        ///
        /// A tick is a unit of time: `tick_count` is what the sidecar
        /// response timeout, the overload check and the worker deadline
        /// count in. The loop polls for the sidecar's answers between
        /// ticks and never ticks early. It used to tick on every pass
        /// while a request was in flight, so a 5 s timeout ran out
        /// within a millisecond of polling (measured 2026-12-04: a
        /// 17 ms request cut off by "response timeout (500 ticks)").
        ///
        /// Polling only while a request is in flight is the mechanism
        /// of 98c0b88 (362 to 45k req/s). Keeping the decision here
        /// keeps `main.zig` from reasoning about pipeline state.
        pub fn wait_next(server: *const Server, tick_ns: u64, elapsed_ns: u64) Wait {
            assert(tick_ns > 0);
            if (elapsed_ns >= tick_ns) return .tick;
            if (server.any_slot_active()) return .poll;
            return .{ .block_ns = tick_ns - elapsed_ns };
        }

        /// Initialize the server. Allocates the connection pool on the heap.
        /// `wire_sidecar` is a separate two-phase step (after Server is at
        /// its final address) — it initializes the SHM bus + worker
        /// dispatch and starts the Unix listener.
        /// TB pattern: Replica.init creates the MessageBus last, after all
        /// other state is ready.
        pub fn init(
            allocator: std.mem.Allocator,
            io: *IO,
            state_machine: *StateMachine,
            tracer: *Trace.Tracer,
            listen_fd: IO.fd_t,
            time: Time,
            wal: ?*Wal,
            pending_index: Wal.PendingIndex,
        ) !Server {
            assert(listen_fd > 0);
            comptime assert(connections_max > 0);
            comptime assert(pipeline_slots_max > 0);
            const connections = try allocator.alloc(Connection, connections_max);
            errdefer allocator.free(connections);

            // Connections are initialized with zeroed state. They're
            // wired with callbacks below after the server is at its
            // final address. TB pattern: init connections after the
            // containing struct is constructed.
            // Connections are placeholder-initialized. wire_connections()
            // must be called after the server is at its final address.
            for (connections) |*conn| {
                conn.* = undefined;
                conn.state = .free;
                conn.fd = 0;
                conn.recv_completion = .{};
                conn.send_completion = .{};
            }

            const pipeline_slots = try allocator.alloc(PipelineSlot, pipeline_slots_max);
            errdefer allocator.free(pipeline_slots);
            for (pipeline_slots) |*slot| slot.* = .{};
            assert(pipeline_slots.len == pipeline_slots_max);

            var response_pool = try ResponsePool.init(allocator);
            errdefer response_pool.deinit(allocator);
            assert(response_pool.free_count() == ResponsePool.count);

            var server: Server = .{
                .io = io,
                .state_machine = state_machine,
                .tracer = tracer,
                .time = time,
                .listen_fd = listen_fd,
                .connections = connections,
                .connections_used = 0,
                .pipeline_slots = pipeline_slots,
                .response_pool = response_pool,
                .wal = wal,
                .log_off_dispatches = 0,
                .log_off_completions = 0,
                .pending_index = pending_index,
                .tick_count = 0,
                .cron_schedule = cron.Schedule.init(&App.cron_intervals_ticks, 0),
                .live = undefined,
            };
            server.live.init(server.tick_count);
            return server;
        }

        /// Wire connection callbacks after server is at its final address.
        /// Must be called before the first tick. TB pattern: connections
        /// hold a context pointer to the server for callback dispatch.
        pub fn wire_connections(server: *Server) void {
            assert(server.connections.len == connections_max);
            assert(server.connections_used == 0);
            for (server.connections) |*conn| {
                conn.* = Connection.init(
                    server.io,
                    @ptrCast(server),
                    on_connection_ready,
                    on_connection_close,
                    on_connection_stream_sent,
                    &server.response_pool,
                );
            }
        }

        /// Callback: connection has a complete HTTP request. Dispatch
        /// to the pipeline immediately — don't wait for tick.
        /// Callback: connection has a complete HTTP request.
        /// TB pattern: dispatch immediately, or suspend if no slot.
        fn on_connection_ready(ctx: *anyopaque, conn: *Connection) void {
            const server: *Server = @ptrCast(@alignCast(ctx));
            assert(conn.state == .ready);
            server.try_dispatch(conn);
        }

        /// Try to dispatch a ready connection. If no slot available,
        /// push to suspended queue. TB pattern: message stays in recv
        /// buffer, retried when resources free up.
        fn try_dispatch(server: *Server, conn: *Connection) void {
            assert(conn.state == .ready);
            defer if (constants.verify) server.invariants();

            // Experiment: pipeline-saturation counters. Gated by env var
            // TIGER_BATCH_PROFILE=1. Logs every 10K requests to stderr.
            // Used 2026-05-05 to inform batching auto-batcher geometry.
            if (_batch_profile_enabled) {
                _batch_profile_total +%= 1;
                if (_batch_profile_total % 10000 == 0) {
                    std.debug.print(
                        "[batch-profile] reqs={d} suspended_no_slot={d} ratio={d:.3}\n",
                        .{
                            _batch_profile_total,
                            _batch_profile_suspended,
                            @as(f64, @floatFromInt(_batch_profile_suspended)) /
                                @as(f64, @floatFromInt(_batch_profile_total)),
                        },
                    );
                }
            }

            // Already dispatched to a slot — don't double-dispatch.
            if (server.connection_dispatched(conn)) return;

            // Per-op routing: parse HTTP + native_route to determine the
            // op, then fork on whether the op has a Zig handler (native)
            // or routes to a sidecar runtime.
            //
            // Per-kind dispatch: native and sidecar each have their own
            // helper function with explicit resource acquisition.
            // Sidecar dispatch acquires a channel from the channel pool;
            // native dispatch acquires only a slot. The readiness gate
            // lives inside `dispatch_sidecar` — native dispatch is
            // unaffected by sidecar-pairing state.
            assert(conn.recv_pos > 0);
            const request = conn.recv_buf[0..conn.recv_pos];
            const parsed = switch (http.parse_request(request, App.request_body_max)) {
                .complete => |p| p,
                .incomplete, .invalid => unreachable,
            };
            // Set before anything can answer the request: a failure page
            // is a whole document for a navigation and a Datastar event
            // for a Datastar request (`failure_page.zig`), and some are
            // given before a slot exists (`dispatch_sidecar`).
            conn.is_datastar_request = parsed.is_datastar_request;
            // Who is asking, once per request: a request dispatched
            // again after a wait (for a slot, a sidecar, the mutation
            // turn) keeps the visitor it was given, which is the one
            // its cookie will name.
            const dispatch_first = conn.identity == null;
            if (dispatch_first) {
                // Before it is anyone's: no visitor minted, no slot.
                const decision = cross_site.decide(parsed.method, &parsed.cross_site);
                if (decision != .pass) {
                    return Failures.cross_site_refuse(server, conn, decision, &parsed.cross_site);
                }
                conn.identity = server.state_machine.resolve_identity(parsed.identity_cookie);
            }

            if (native_route(parsed.method, parsed.path)) |route_result| {
                const handlers_gen = App.handler_dispatch;
                const op = route_result.operation;
                const is_sidecar_op = switch (op) {
                    inline else => |comptime_op| handlers_gen.is_sidecar_operation(comptime_op),
                };
                if (is_sidecar_op) {
                    if (dispatch_first and
                        server.stream_open(conn, op, parsed.http_1_0) == .refused) return;
                    if (server.live.ended_take(server.connections, conn)) {
                        // Its stream was ended (a session change, its
                        // lifetime) while it waited for a slot.
                        server.tracer.count(
                            .{ .requests_by_failure = .{ .outcome = .nothing_applied } },
                            1,
                        );
                        server.stream_first_render_failed(conn);
                        return;
                    }
                    server.dispatch_sidecar(conn, &route_result);
                    return;
                }
                server.dispatch_native(conn);
                return;
            }

            // The project's route table is the source of truth and
            // didn't match. The URL is genuinely unmapped.
            log.mark.warn(
                "unmapped request: {s} {s} fd={d}",
                .{ @tagName(parsed.method), parsed.path, conn.fd },
            );
            const resp = unmapped_response(conn);
            conn.keep_alive = false;
            conn.set_response(resp.offset, resp.len);
        }

        /// Native dispatch: acquire an idle pipeline slot, set
        /// `.route` stage, hand off to `commit_dispatch`. No channel
        /// acquisition — native ops don't touch SHM transport.
        fn dispatch_native(server: *Server, conn: *Connection) void {
            const slot = server.acquire_idle_slot() orelse {
                if (_batch_profile_enabled) _batch_profile_suspended +%= 1;
                server.suspend_connection(conn);
                return;
            };
            slot.stage = .route;
            slot.pending_since = server.tick_count;
            slot.kind = .request;
            slot.connection = conn;
            assert(slot.identity == null);
            slot.identity = conn.identity.?;
            assert(slot.now_ms == 0);
            slot.now_ms = server.state_machine.now_ms;
            Failures.slot_reference_take(server, slot);
            server.commit_dispatch(slot);
        }

        // =============================================================
        // SHM dispatch — 1-RT/2-RT pipelined protocol (slot-based)
        // =============================================================

        const project_shapes = @import("project.zig");
        const prefetch_params = @import("prefetch_params.zig");

        /// Acquire a free pipeline slot, parse HTTP, attempt 1-RT
        /// dispatch (native route + prefetch SQL + combined CALL).
        /// On 1-RT success: slot.stage = .handle_pending, awaiting RESULT.
        /// On 1-RT miss: send route_prefetch CALL, slot.stage =
        /// .route_prefetch_pending. On overload: the failure page
        /// (`.nothing_applied`) immediately.
        /// Replaces try_shm_dispatch + try_dispatch_1rt + all_slots_stuck.
        /// Sidecar dispatch: acquire an idle slot AND a ready channel,
        /// attempt 1-RT, fall back to 2-RT. The readiness gate that
        /// used to live at the top of `try_dispatch` moved here so
        /// native dispatch isn't blocked by sidecar-pairing state.
        ///
        /// On slot+channel acquisition failure, suspends or answers the
        /// failure page per the `all_sidecar_slots_stuck` heuristic. The channel is held
        /// in `slot.channel` until `pipeline_reset` releases it.
        ///
        /// `route` is the entry of the project's route table the
        /// request matched: `try_dispatch` matched it to learn that
        /// the operation is the sidecar's, and it is not matched again.
        fn dispatch_sidecar(server: *Server, conn: *Connection, route: *const RouteMatch) void {
            assert(conn.state == .ready);

            // Sidecar-readiness gate. Three cases:
            //   a) At least one channel is READY → proceed to acquire.
            //   b) No channel READY but a Unix socket is mid-handshake
            //      → suspend. Next tick's `tick_connections` may
            //      complete the handshake, then `resume_suspended`
            //      re-dispatches. (sim_sidecar_lifecycle's "HTTP before READY"
            //      tests exercise this.)
            //   c) No channel READY and none mid-handshake → the failure
            //      page, nothing applied, immediately. Asking again can
            //      work once the supervisor has restarted the sidecar.
            //
            // Both answers here are given before a slot exists:
            // `try_dispatch` set `conn.is_datastar_request` from the
            // parsed request, so the page is the one for its kind.
            if (!server.sidecar_any_ready()) {
                if (server.sidecar_any_connection_in_handshake()) {
                    server.suspend_connection(conn);
                    return;
                }
                // Counted here, with no slot to cancel (`failure_count`).
                server.tracer.count(
                    .{ .requests_by_failure = .{ .outcome = .nothing_applied } },
                    1,
                );
                server.request_failure_respond(conn, .nothing_applied, .none, null);
                return;
            }

            const slot = server.acquire_idle_slot() orelse {
                if (server.all_sidecar_slots_stuck()) {
                    server.tracer.count(
                        .{ .requests_by_failure = .{ .outcome = .nothing_applied } },
                        1,
                    );
                    server.request_failure_respond(conn, .nothing_applied, .none, null);
                    return;
                }
                if (_batch_profile_enabled) _batch_profile_suspended +%= 1;
                server.suspend_connection(conn);
                return;
            };

            // `sidecar_any_ready` above, and nothing since could have
            // closed a channel.
            const channel = server.ready_channel().?;

            assert(conn.recv_pos > 0);
            const request = conn.recv_buf[0..conn.recv_pos];
            const parsed = switch (http.parse_request(request, App.request_body_max)) {
                .complete => |p| p,
                .incomplete, .invalid => unreachable,
            };
            // Pair: `try_dispatch` set it from the same request.
            assert(conn.is_datastar_request == parsed.is_datastar_request);

            // No route names a cron (`project.cron_intervals_check`).
            assert(!App.is_cron(route.operation));
            slot.kind = .request;
            slot.connection = conn;
            assert(slot.identity == null);
            slot.identity = conn.identity.?;
            slot.channel = channel;
            slot.pending_since = server.tick_count;
            // Time, reference and seed are fixed here, for both round
            // trips and any wait for the mutation turn in between. A
            // request that waits for the turn before it holds a slot
            // (`mutation_wait`) has run no phase yet, and takes new
            // ones when it is dispatched again.
            assert(slot.now_ms == 0);
            slot.now_ms = server.state_machine.now_ms;
            Failures.slot_reference_take(server, slot);

            switch (server.dispatch_sidecar_slot(slot, route, &parsed)) {
                .sent => server.stream_render_start(slot, conn),
                .mutation_turn_taken => {
                    // Nothing was read or sent. Give the slot to a
                    // read; this request is re-dispatched when the
                    // turn is free.
                    slot.reset();
                    server.mutation_wait(conn);
                },
                .not_sent => {
                    // slot.reset() clears slot.channel, which is the
                    // implicit release — no explicit channel-release call.
                    slot.reset();
                    server.suspend_connection(conn);
                },
            }
        }

        const SidecarSend = enum { sent, mutation_turn_taken, not_sent };
        /// A request the parser read whole.
        const ParsedRequest = @FieldType(http.ParseResult, "complete");

        /// Send the first CALL of the request on `slot`, a request's
        /// or a stream's re-render: one trip when the server can run
        /// the route's prefetch (native route + prefetch SQL + combined
        /// CALL), else the route_prefetch CALL of two.
        fn dispatch_sidecar_slot(
            server: *Server,
            slot: *PipelineSlot,
            route: *const RouteMatch,
            parsed: *const ParsedRequest,
        ) SidecarSend {
            assert(slot.stage == .idle);
            assert(slot.channel != null);
            switch (server.try_dispatch_1rt_slot(
                slot,
                route,
                parsed.method,
                parsed.path,
                parsed.body,
            )) {
                .sent => return .sent,
                .mutation_turn_taken => return .mutation_turn_taken,
                .two_trips => {},
            }
            // 2-RT fallback: send route_prefetch CALL to sidecar.
            if (!server.send_route_prefetch_for_slot(
                slot,
                parsed.method,
                parsed.path,
                parsed.body,
            )) return .not_sent;
            slot.stage = .route_prefetch_pending;
            server.tracer.start(.{ .pipeline_stage = .{
                .stage = .route_prefetch_pending,
                .slot = server.slot_index(slot),
                .op = null,
            } });
            return .sent;
        }

        /// True iff every pipeline slot has been pending longer than
        /// half the response timeout. Signals overload — new requests
        /// get the failure page immediately rather than queueing.
        fn all_sidecar_slots_stuck(server: *Server) bool {
            comptime assert(sidecar_response_timeout_ticks > 1);
            const half_timeout = sidecar_response_timeout_ticks / 2;
            assert(half_timeout > 0);
            for (server.pipeline_slots) |*slot| {
                if (slot.stage == .idle) return false;
                const elapsed = server.tick_count -% slot.pending_since;
                if (elapsed < half_timeout) return false;
            }
            return true;
        }

        const OneTrip = enum {
            /// The CALL went out; slot.stage is .handle_pending.
            sent,
            /// The operation is a mutation and another mutation has
            /// the turn. The slot is untouched.
            mutation_turn_taken,
            /// Not predictable (no query table entry, parameters too
            /// long, a query that failed on predicted parameters): the
            /// caller falls back to 2-RT.
            two_trips,
        };

        /// 1-RT slot dispatch: execute the matched route's prefetch
        /// SQL, send combined handle_render CALL.
        fn try_dispatch_1rt_slot(
            server: *Server,
            slot: *PipelineSlot,
            route_result: *const RouteMatch,
            method: http.Method,
            path: []const u8,
            body: []const u8,
        ) OneTrip {
            // Reachability invariant: only called from `dispatch_sidecar`
            // after `ready_channel` returned one, which requires
            // `sidecar_bus_wired`. Documents the structural gate.
            assert(server.sidecar_bus_wired);
            assert(path.len > 0);
            assert(slot.stage == .idle);

            const op_idx = @intFromEnum(route_result.operation);
            if (op_idx >= App.prefetch_specs.len) return .two_trips;
            const spec = &(App.prefetch_specs[op_idx] orelse return .two_trips);

            // The queries below read the rows this mutation's writes
            // will be computed from: not while another mutation's
            // writes are still to come.
            if (route_result.operation.is_mutation() and server.mutation_turn != null) {
                return .mutation_turn_taken;
            }

            var msg = std.mem.zeroes(App.Message);
            msg.operation = route_result.operation;
            msg.id = route_result.id;
            // The request's body goes to `route` whole, in the message.
            // Pair: the parser refused a body over `App.request_body_max`
            // (`http.parse_request`), and the binding refuses to compile
            // a project that routes requests to a sidecar handler with a
            // message body shorter than that (`src/app.zig`).
            assert(body.len <= App.request_body_max);
            assert(body.len <= App.body_max);
            if (body.len > 0) {
                stdx.copy_disjoint(.exact, u8, msg.body[0..body.len], body);
                slot.sidecar.body_len = @intCast(body.len);
            }

            const sd = @import("sidecar_dispatch.zig");
            var rows_buf: [HandleRender.rows_max]u8 = undefined;
            var params_buf: [sd.handle_render_params_max]u8 = undefined;
            server.slot_reads_begin(slot);
            const prefetched = execute_prefetch_queries(
                server.state_machine.storage,
                spec,
                &msg,
                &operation_context(slot),
                &route_result.path_params,
                body,
                &rows_buf,
                &params_buf,
                slot.reference,
            );
            server.slot_reads_end(slot);
            const prefetch_result = prefetched orelse {
                // Too many parameters to send along, or a query
                // failed: two round trips. Rows of a failed query are
                // never sent. The failure is not final here because
                // this run was a guess: the parameters are predicted,
                // the handler's `route` has not run, and a query can
                // fail on a wrong guess (a parameter that is not the
                // JSON it parses) and succeed on the real one. Over
                // two trips the handler's own declaration is run with
                // what `route` gave, and a failure there fails the
                // request (`commit_execute_route_prefetch`).
                slot.sidecar.body_len = 0;
                return .two_trips;
            };

            // The server matched the pattern; the handler's `route`
            // has not run. Send the request along so the sidecar runs
            // it before `handle`, in this same round trip, with the
            // parameters the queries above were given: `route` decides
            // the id and body, and the sidecar refuses these rows if
            // the queries would have been given anything else.
            if (!server.send_combined_for_slot(
                slot,
                msg,
                .{
                    .method = method,
                    .path = path,
                    .params = params_buf[0..prefetch_result.params_len],
                },
                rows_buf[0..prefetch_result.rows_len],
                prefetch_result.row_set_count,
            )) {
                slot.sidecar.body_len = 0;
                return .two_trips;
            }
            return .sent;
        }

        /// Build a combined handle_render CALL directly into the SHM
        /// slot buffer (zero-copy fast path) and finalize. Sets
        /// slot.sidecar.{request_id, sequence, operation, is_mutation}
        /// and slot.msg, transitions to .handle_pending. Updates
        /// Takes the mutation turn for a mutation: the caller has
        /// checked that it is free.
        pub fn send_combined_for_slot(
            server: *Server,
            slot: *PipelineSlot,
            msg: App.Message,
            route: ?@import("sidecar_dispatch.zig").Route,
            rows_data: []const u8,
            row_set_count: u8,
        ) bool {
            assert(slot.stage == .idle);
            assert(msg.operation != .root);
            assert(!slot.sidecar.route_requested);
            // A request's CALL, or a cron's run: the CALL of a request
            // whose route has run, with no body. A submitted operation
            // never takes the one-trip road: its first CALL is
            // `submitted_prefetch` (`Workers.submitted_start`).
            assert(slot.sidecar.worker_completes_op == 0);
            switch (slot.kind) {
                .request, .stream => assert(slot.connection != null),
                .cron => {
                    assert(slot.connection == null);
                    assert(route == null);
                    assert(slot.sidecar.body_len == 0);
                },
                .none, .submitted => unreachable,
            }
            assert(App.is_cron(msg.operation) == (slot.kind == .cron));
            // Whatever rows the caller read for a mutation, it read
            // them with the turn free.
            if (msg.operation.is_mutation()) assert(server.mutation_turn == null);

            if (!server.shm_bus.ready) return false;
            const bus = &server.shm_bus;
            const slot_idx = server.slot_index(slot);
            const slot_buf = bus.get_slot_request_buf(slot_idx) orelse return false;

            const request_id = server.sidecar_next_request_id;
            server.sidecar_next_request_id +%= 1;

            const body = msg.body[0..slot.sidecar.body_len];
            const frame_len = HandleRender.build_frame(slot_buf, request_id, &.{
                .context = operation_context(slot),
                .operation = @intFromEnum(msg.operation),
                .id = msg.id,
                .route = route,
                .body = body,
                .rows_data = rows_data,
                .row_set_count = row_set_count,
            });
            bus.finalize_slot_send(slot_idx, @intCast(frame_len), slot.channel.?.process);

            slot.msg = msg;
            slot.sidecar.route_requested = route != null;
            slot.sidecar.request_id = request_id;
            Failures.call_sent(slot, .handle_pending);
            slot.sidecar.operation = msg.operation;
            slot.sidecar.sequence = server.sidecar_next_sequence;
            server.sidecar_next_sequence +%= 1;
            slot.sidecar.is_mutation = msg.operation.is_mutation();
            if (slot.sidecar.is_mutation) server.mutation_turn = slot_idx;
            slot.stage = .handle_pending;
            server.tracer.start(.{ .pipeline_stage = .{
                .stage = .handle_pending,
                .slot = server.slot_index(slot),
                .op = @intFromEnum(msg.operation),
            } });
            return true;
        }

        /// Build a 2-RT route_prefetch CALL and send via send_call.
        /// On success, the caller transitions slot.stage to
        /// .route_prefetch_pending. Sets slot.sidecar.request_id;
        /// other slot.sidecar fields populate when the RESULT arrives.
        fn send_route_prefetch_for_slot(
            server: *Server,
            slot: *PipelineSlot,
            method: http.Method,
            path: []const u8,
            body: []const u8,
        ) bool {
            // Reachability: 2-RT fallback in `dispatch_sidecar`.
            assert(server.sidecar_bus_wired);
            assert(path.len > 0);
            assert(path.len <= http.max_header_size);
            assert(body.len <= App.request_body_max);

            if (!server.shm_bus.ready) return false;
            const bus = &server.shm_bus;
            const sd = @import("sidecar_dispatch.zig");
            var args_buf: [sd.route_prefetch_args_max(App.request_body_max)]u8 = undefined;
            assert(slot.kind == .request or slot.kind == .stream);
            const pos = sd.build_route_prefetch_args(&args_buf, &.{
                .context = operation_context(slot),
                .method = method,
                .path = path,
                .body = body,
            });

            const request_id = server.sidecar_next_request_id;
            server.sidecar_next_request_id +%= 1;
            const slot_idx = server.slot_index(slot);

            if (!sd.send_call(
                @TypeOf(bus.*),
                bus,
                slot_idx,
                slot.channel.?.process,
                "route_prefetch",
                args_buf[0..pos],
                request_id,
            )) {
                return false;
            }
            slot.sidecar.request_id = request_id;
            Failures.call_sent(slot, .route_prefetch_pending);
            return true;
        }

        /// What a request matched in the project's route table.
        const RouteMatch = struct {
            operation: App.Operation,
            id: u128,
            /// Slices of the request's path.
            path_params: @import("parse.zig").RouteParams,
        };

        /// Match HTTP method + path → operation using the compiled route
        /// table. Pure pattern matching — no handler logic. A path whose
        /// `:id` is not an id (`parse.route_params_id`) does not match
        /// its pattern: the client's id names nothing, and is never
        /// read as another id, so the request is unmapped unless a
        /// later route matches it. A pattern with no `:id` gives the
        /// zero id.
        fn native_route(method: http.Method, path: []const u8) ?RouteMatch {
            assert(path.len > 0);
            assert(path[0] == '/');
            const parse = @import("parse.zig");
            const query_sep = std.mem.indexOfScalar(u8, path, '?');
            const clean_path = if (query_sep) |q| path[0..q] else path;

            inline for (App.routes) |route| {
                if (method == route.method) {
                    if (parse.match_route(clean_path, route.pattern)) |path_params| {
                        if (parse.route_params_id(&path_params)) |matched_id| {
                            return .{
                                .operation = route.operation,
                                .id = matched_id,
                                .path_params = path_params,
                            };
                        }
                    }
                }
            }
            return null;
        }

        // Routes may share a method and pattern (GET /products: list
        // or search, told apart by the handlers' `route` functions).
        // `native_route` returns the first, and `try_dispatch` picks
        // native or sidecar dispatch from it, so all of them must run
        // in the same place.
        comptime {
            const handlers_gen = App.handler_dispatch;
            @setEvalBranchQuota(1_000 + App.routes.len * App.routes.len * 200);
            for (App.routes, 0..) |route, route_index| {
                // Pair with the scanner, which refuses a [route] on a
                // worker: a request never runs a worker's completion
                // handler, whose input is the worker's result.
                if (route.operation.is_worker()) {
                    @compileError("route " ++ route.pattern ++ " names ." ++
                        @tagName(route.operation) ++ ", a worker operation");
                }
                for (App.routes[route_index + 1 ..]) |other| {
                    if (other.method != route.method) continue;
                    if (!std.mem.eql(u8, other.pattern, route.pattern)) continue;
                    if (handlers_gen.is_sidecar_operation(other.operation) !=
                        handlers_gen.is_sidecar_operation(route.operation))
                    {
                        @compileError("routes for ." ++ @tagName(route.operation) ++
                            " and ." ++ @tagName(other.operation) ++ " share " ++
                            route.pattern ++ " but one is a Zig handler and the other" ++
                            " runs in the sidecar");
                    }
                }
            }
        }

        /// Execute prefetch SQL queries and serialize row sets into
        /// rows_buf, and the parameters each query was given into
        /// params_buf (layout: `sidecar_dispatch.Route.params`). Null
        /// if the parameters do not fit or a query fails (bad SQL, rows
        /// that do not fit); nothing has been changed, the queries only
        /// read. A failed query is never passed on as an empty row set:
        /// a handler cannot tell that from an empty table.
        pub fn execute_prefetch_queries(
            storage: *Storage,
            spec: *const project_shapes.PrefetchSpec,
            msg: *const App.Message,
            context: *const proto_limits.OperationContext,
            path_params: *const @import("parse.zig").RouteParams,
            body: []const u8,
            rows_buf: *[HandleRender.rows_max]u8,
            params_buf: *[@import("sidecar_dispatch.zig").handle_render_params_max]u8,
            reference: u128,
        ) ?struct { rows_len: usize, row_set_count: u8, params_len: usize } {
            assert(reference != 0);
            assert(spec.queries.len <= std.math.maxInt(u8));
            var rows_pos: usize = 0;
            const row_set_count: u8 = @intCast(spec.queries.len);
            params_buf[0] = row_set_count;
            var params_pos: usize = 1;

            for (spec.queries) |query| {
                var param_buf: [4096]u8 = undefined;
                const params = prefetch_params.assemble_query_params(
                    App.Message,
                    query.params,
                    msg,
                    context,
                    path_params,
                    body,
                    &param_buf,
                ) orelse return null;
                if (params_pos + 1 + params.len > params_buf.len) return null;
                params_buf[params_pos] = params.count;
                params_pos += 1;
                stdx.copy_disjoint(
                    .exact,
                    u8,
                    params_buf[params_pos..][0..params.len],
                    param_buf[0..params.len],
                );
                params_pos += params.len;

                const result = storage.query_raw(
                    query.sql,
                    param_buf[0..params.len],
                    params.count,
                    query.mode,
                    rows_buf[rows_pos..],
                );

                const rows = result orelse {
                    log.mark.warn("ref={x:0>32}: 1-RT: prefetch query failed: .{s}: " ++
                        "\"{s}\" (params={d}), its rows given {d} of the CALL's {d} bytes. " ++
                        "A request takes two round trips; a cron's run fails.", .{
                        reference,
                        @tagName(msg.operation),
                        query.sql,
                        params.count,
                        rows_buf.len - rows_pos,
                        rows_buf.len,
                    });
                    return null;
                };
                rows_pos += rows.len;
            }

            assert(rows_pos <= rows_buf.len);
            assert(params_pos <= params_buf.len);
            return .{
                .rows_len = rows_pos,
                .row_set_count = row_set_count,
                .params_len = params_pos,
            };
        }

        /// Run the query declared at `pos` against storage, and append
        /// its row set to `rows_buf`. Advances `pos` past the
        /// declaration and `rows_pos` past the appended rows. The
        /// declarations were checked whole when the RESULT was read
        /// (`declarations_check`): this reads them as given. Returns
        /// false if the query fails (SQL the database refuses, a value
        /// over `protocol.cell_value_max`, rows that do not fit what is
        /// left of the CALL's `HandleRender.rows_max`): the caller
        /// fails the request. A failed query is never passed on as an
        /// empty row set, nor a row set cut short: a handler cannot
        /// tell those from the database's answer.
        /// Params are already in wire format (matches storage.bind_raw_params).
        fn execute_prefetch_query(
            server: *Server,
            reference: u128,
            operation: App.Operation,
            data: []const u8,
            pos: *usize,
            rows_buf: []u8,
            rows_pos: *usize,
        ) bool {
            assert(pos.* < data.len);
            assert(rows_pos.* <= rows_buf.len);
            assert(operation != .root);

            // Pair assertion: `declarations_check` read these bytes.
            const declaration = SidecarAnswer.parse_prefetch_declaration(data, pos) catch
                unreachable;
            const result = server.state_machine.storage.query_raw(
                declaration.sql,
                declaration.params,
                declaration.param_count,
                declaration.mode,
                rows_buf[rows_pos.*..],
            );
            const rows = result orelse {
                log.mark.warn("ref={x:0>32}: prefetch query failed: .{s}: \"{s}\" " ++
                    "(params={d}), its rows given {d} of the CALL's {d} bytes. The request " ++
                    "fails; the warning before this one says why.", .{
                    reference,
                    @tagName(operation),
                    declaration.sql,
                    declaration.param_count,
                    rows_buf.len - rows_pos.*,
                    rows_buf.len,
                });
                return false;
            };
            rows_pos.* += rows.len;
            return true;
        }

        /// Execute parsed write statements from sidecar RESULT data.
        /// Standalone with primitive args for hot-loop extraction (TB pattern).
        ///
        /// False when a statement fails or the list does not hold the
        /// count it declares. It stops there: the caller rolls back
        /// what ran, so running the rest would be work thrown away.
        fn execute_parsed_writes(
            write_view: *Storage.WriteView,
            data: []const u8,
            write_count: u8,
            reference: u128,
        ) bool {
            assert(reference != 0);
            const proto = @import("protocol.zig");
            // Pair: `parse_writes_section_into_slot` refused an answer
            // over these limits or with a write cut short.
            assert(write_count <= proto.writes_max);
            assert(data.len <= @import("wal.zig").body_max);
            if (write_count > 0) assert(data.len > 0);
            var dpos: usize = 0;
            for (0..write_count) |_| {
                const sql_len = std.mem.readInt(u16, data[dpos..][0..2], .big);
                dpos += 2;
                assert(sql_len > 0);
                assert(sql_len <= proto.sql_max);
                const sql = data[dpos..][0..sql_len];
                dpos += sql_len;
                const param_count = data[dpos];
                dpos += 1;
                const params_start = dpos;
                dpos = proto.skip_params(data, dpos, param_count).?;
                const params = data[params_start..dpos];
                if (!write_view.execute_raw(sql, params, param_count)) {
                    log.mark.warn("ref={x:0>32}: handler write failed: {s} " ++
                        "(params={d}). The request is rolled back. Check table names, " ++
                        "column types and constraints.", .{
                        reference,
                        write_view.storage.write_failure(),
                        param_count,
                    });
                    return false;
                }
            }
            assert(dpos == data.len);
            return true;
        }

        /// Poll SHM for new sidecar responses and worker completions.
        /// Called on every pass of the event loop while a request is
        /// in flight — cost is slot_count atomic loads + worker
        /// slot_count atomic loads. Bounded, no syscalls.
        fn poll_shm(server: *Server) void {
            if (!server.sidecar_bus_wired) return;
            server.shm_bus.poll_responses();
            const storage = server.state_machine.storage;
            server.worker_dispatch.poll_completions(storage, server.tick_count);
            // At once: the end of a run that answered frees its process
            // for the next (`Workers.dispatch_pending_workers`).
            Workers.runs_take(server);
        }

        /// Shared memory frame callback — slot-based RESULT routing.
        /// Called by ShmBus.check_response when a new sidecar_seq is
        /// detected, and by sidecar_on_frame (Unix socket control channel).
        ///
        /// Parses the RESULT, finds the slot by request_id, populates
        /// slot.sidecar.* via the migrated parsers, transitions the
        /// stage, and re-enters commit_dispatch to drive the next
        /// stage helper.
        fn shm_on_frame(ctx: *anyopaque, _: u8, frame: []const u8) void {
            const server: *Server = @ptrCast(@alignCast(ctx));
            // Reachability: callback fired by `shm_bus.poll_responses`,
            // which only runs after `wire_sidecar` set the flag.
            assert(server.sidecar_bus_wired);
            assert(frame.len > 0);
            if (frame.len < 5) {
                log.warn("dispatch: frame too short ({d} bytes)", .{frame.len});
                return;
            }

            const proto = @import("protocol.zig");
            const parsed = proto.parse_sidecar_frame(frame) orelse {
                log.warn("dispatch: invalid frame", .{});
                return;
            };
            if (parsed.tag != .result) {
                log.warn("dispatch: unexpected tag {s}", .{@tagName(parsed.tag)});
                return;
            }
            const result = proto.parse_result_payload(parsed.payload) orelse {
                log.warn("dispatch: invalid RESULT payload", .{});
                return;
            };
            const slot = server.find_slot_by_request_id(parsed.request_id) orelse {
                log.mark.warn(
                    "dispatch: no slot for request_id {d}",
                    .{parsed.request_id},
                );
                return;
            };
            Failures.call_answered(server, slot);

            switch (result.flag) {
                .success => server.shm_on_success(slot, result.data),
                .failure => {
                    const text = result.data[0..@min(
                        result.data.len,
                        proto.failure_text_max,
                    )];
                    Failures.sidecar_failed_log(slot, text);
                    // A sidecar that sends this is alive, read the CALL,
                    // ran it and refused: a handler threw, the SDK
                    // refused a limit at the call, or the CALL made no
                    // sense to it. The same request fails the same way.
                    // The failures asking again can mend (no sidecar,
                    // one that died, no answer in time) never come as
                    // a flag: the server sees them itself.
                    server.cancel_slot(slot, .out_of_dispatch, .failed, .{
                        .cause = .sidecar_failed,
                        .text = text,
                    });
                },
                .route_declined => server.shm_on_route_declined(slot),
                .rerouted => server.shm_on_rerouted(slot, result.data),
            }
        }

        /// A successful RESULT: the next stage for the slot.
        fn shm_on_success(server: *Server, slot: *PipelineSlot, data: []const u8) void {
            const slot_idx = server.slot_index(slot);
            switch (slot.stage) {
                .handle_pending => {
                    server.tracer.stop(.{ .pipeline_stage = .{
                        .stage = .handle_pending,
                        .slot = slot_idx,
                        .op = @intFromEnum(slot.sidecar.operation),
                    } });
                    if (server.parse_combined_result_into_slot(slot, data)) |refused| {
                        server.cancel_slot(slot, .out_of_dispatch, refused, .{
                            .cause = Failures.refused_cause(slot, refused),
                        });
                        return;
                    }
                    slot.stage = .execute_writes;
                    server.tracer.start(.{ .pipeline_stage = .{
                        .stage = .execute_writes,
                        .slot = slot_idx,
                        .op = @intFromEnum(slot.sidecar.operation),
                    } });
                    server.commit_dispatch_resume(slot);
                },
                .route_prefetch_pending => {
                    server.tracer.stop(.{ .pipeline_stage = .{
                        .stage = .route_prefetch_pending,
                        .slot = slot_idx,
                        .op = null,
                    } });
                    server.shm_route_result(slot, data);
                },
                else => unreachable, // find_slot_by_request_id only returns those two
            }
        }

        /// A route result arrived: the operation whose `route` accepted
        /// the request, its id and body, and the queries its prefetch
        /// declared. Or, for a submitted operation, its prefetch's
        /// declarations alone: the server chose the operation, id and
        /// body (`Workers.submitted_start`). Run them and send the
        /// handle_render CALL.
        fn shm_route_result(server: *Server, slot: *PipelineSlot, data: []const u8) void {
            assert(slot.stage == .route_prefetch_pending);
            assert(!slot.sidecar.route_requested);
            // A submitted operation writes, and is known to from the
            // start; a request's operation is known from its route.
            assert(slot.sidecar.is_mutation == (slot.kind == .submitted));
            const refused = if (slot.kind == .submitted)
                Workers.submitted_prefetch_result(server, slot, data)
            else
                server.parse_route_prefetch_result_into_slot(slot, data);
            if (refused) |refused_outcome| {
                server.cancel_slot(slot, .out_of_dispatch, refused_outcome, .{
                    .cause = Failures.refused_cause(slot, refused_outcome),
                });
                return;
            }
            slot.stage = .execute_route_prefetch;
            server.tracer.start(.{ .pipeline_stage = .{
                .stage = .execute_route_prefetch,
                .slot = server.slot_index(slot),
                .op = @intFromEnum(slot.sidecar.operation),
            } });
            server.commit_dispatch_resume(slot);
        }

        /// The server guessed the operation from the route pattern and
        /// sent a 1-RT CALL; that operation's `route` declined and
        /// another's accepted (two routes can share a pattern). The
        /// rows the server prefetched were for the wrong operation:
        /// drop them and carry on as after a route_prefetch CALL.
        fn shm_on_rerouted(server: *Server, slot: *PipelineSlot, data: []const u8) void {
            const route_requested = switch (slot.stage) {
                .handle_pending => slot.sidecar.route_requested,
                // The sidecar was asked for a route result; the plain
                // success flag carries it. This is not that.
                .route_prefetch_pending => false,
                else => unreachable, // find_slot_by_request_id only returns those two
            };
            if (!route_requested) {
                log.warn(
                    "ref={x:0>32}: sidecar: rerouted a CALL that carried no route, " ++
                        "slot={d} stage={s}",
                    .{ slot.reference, server.slot_index(slot), @tagName(slot.stage) },
                );
                // An answer the CALL did not allow: the SDK sends one
                // only for a CALL that carried a route.
                server.cancel_slot(slot, .out_of_dispatch, .violation, .{
                    .cause = .answer_violation,
                });
                return;
            }
            assert(slot.connection != null);
            log.mark.debug(
                "sidecar: rerouted from .{s}, slot={d}",
                .{ @tagName(slot.sidecar.operation), server.slot_index(slot) },
            );
            server.tracer.stop(.{ .pipeline_stage = .{
                .stage = .handle_pending,
                .slot = server.slot_index(slot),
                .op = @intFromEnum(slot.sidecar.operation),
            } });
            // Give back what the guessed operation took: its place in
            // the mutation turn, and the request state built for it.
            if (slot.sidecar.is_mutation) {
                assert(server.mutation_turn.? == server.slot_index(slot));
                server.mutation_turn = null;
                slot.sidecar.is_mutation = false;
            }
            slot.sidecar.route_requested = false;
            // The rows read were the guessed operation's.
            slot.reads = 0;
            slot.reads_counter = null;
            slot.sidecar.operation = .root;
            slot.sidecar.body_len = 0;
            slot.msg = null;
            slot.stage = .route_prefetch_pending;
            server.shm_route_result(slot, data);
        }

        /// The sidecar ran the handler's `route` and it returned null.
        /// That is the handler's answer, not a fault: respond as for a
        /// request no pattern matches. A sidecar that declines a route
        /// it was never given breaks the protocol (`.violation`).
        fn shm_on_route_declined(server: *Server, slot: *PipelineSlot) void {
            const route_requested = switch (slot.stage) {
                // A submitted operation's first CALL carries no route.
                .route_prefetch_pending => slot.kind != .submitted,
                .handle_pending => slot.sidecar.route_requested,
                else => unreachable, // find_slot_by_request_id only returns those two
            };
            if (!route_requested) {
                log.warn(
                    "ref={x:0>32}: sidecar: declined a route it was not given, .{s}",
                    .{ slot.reference, @tagName(slot.sidecar.operation) },
                );
                server.cancel_slot(slot, .out_of_dispatch, .violation, .{
                    .cause = .answer_violation,
                });
                return;
            }
            // A submitted operation is never routed.
            assert(slot.connection != null);
            log.mark.warn(
                "sidecar: route declined, slot={d} stage={s}",
                .{ server.slot_index(slot), @tagName(slot.stage) },
            );
            // Not a failure: no cause, no line, no record.
            server.cancel_slot(slot, .out_of_dispatch, .unmapped, null);
        }

        fn suspend_connection(server: *Server, conn: *Connection) void {
            // A ready connection can be suspended for re-dispatch; a
            // closed connection would be a use-after-free.
            assert(conn.state == .ready);
            // Don't add duplicates.
            if (conn.active_next != null) return;
            if (server.suspended_head == conn) return;

            conn.active_next = null;
            if (server.suspended_tail) |tail| {
                tail.active_next = conn;
            } else {
                server.suspended_head = conn;
            }
            server.suspended_tail = conn;
            // Pair: head and tail are either both set or both null.
            assert(server.suspended_head != null);
            assert(server.suspended_tail != null);
        }

        /// Queue a connection whose request is a mutation behind the
        /// mutation in flight. It holds no slot while it waits;
        /// `resume_mutation_waiter` re-dispatches it, oldest first.
        fn mutation_wait(server: *Server, conn: *Connection) void {
            assert(conn.state == .ready);
            assert(server.mutation_turn != null);
            // Dispatched from one queue or the other, or fresh: never
            // while still linked.
            assert(conn.active_next == null);
            assert(server.mutation_waiting_tail != conn);
            assert(server.suspended_tail != conn);
            log.mark.debug("mutation turn: connection waits fd={d}", .{conn.fd});

            if (server.mutation_waiting_tail) |tail| {
                tail.active_next = conn;
            } else {
                server.mutation_waiting_head = conn;
            }
            server.mutation_waiting_tail = conn;
        }

        /// The slot that has waited longest for the mutation turn, if
        /// any. Between dispatches a slot is in `.execute_route_prefetch`
        /// only while it waits: the stage otherwise ends in the
        /// dispatch that began it.
        fn mutation_waiting_slot(server: *Server) ?*PipelineSlot {
            assert(!server.commit_dispatch_entered);
            var oldest: ?*PipelineSlot = null;
            for (server.pipeline_slots) |*slot| {
                if (slot.stage != .execute_route_prefetch) continue;
                assert(slot.sidecar.is_mutation);
                if (oldest == null or slot.sidecar.sequence < oldest.?.sidecar.sequence) {
                    oldest = slot;
                }
            }
            return oldest;
        }

        /// If the mutation turn is free, give it to the next mutation:
        /// a cron that is due, then a slot that already has its
        /// route result or its prefetch's declarations (it reached the
        /// sidecar before any connection still queued), then the
        /// queue, in order. An operation submitted for a worker's run
        /// is started first: it takes no turn yet, but a slot, and its
        /// first CALL goes out (`Workers.submitted_start`); it waits for
        /// the turn as a routed request does, in the order it took its
        /// sequence.
        ///
        /// A submitted operation is only started on a poll, and here
        /// the turn passes from one waiter to the next without ever
        /// being seen free on a poll, so it is started first or it would
        /// wait for a slot for as long as requests keep coming. It
        /// cannot hold requests up for long in turn: each resolves a
        /// dispatch that an earlier committed operation made.
        fn resume_mutation_waiter(server: *Server) void {
            assert(!server.commit_dispatch_entered);
            assert((server.mutation_waiting_head == null) ==
                (server.mutation_waiting_tail == null));
            if (server.mutation_turn != null) return;

            if (server.sidecar_bus_wired) {
                Workers.submitted_start(server);
                assert(server.mutation_turn == null);
                // A cron next: it is due, and like a submitted
                // operation it is looked for only on a poll and here.
                Workers.cron_try_start(server);
                if (server.mutation_turn != null) return;
            }

            if (server.mutation_waiting_slot()) |slot| {
                server.commit_dispatch_resume(slot);
                return;
            }
            // Bounded by the queue: each pass takes one connection
            // off it, and a connection is only put back with the turn
            // taken. A re-dispatched request may leave the turn free
            // (no slot for it, or its route no longer says mutation).
            while (server.mutation_turn == null) {
                const conn = server.mutation_waiting_head orelse return;
                server.mutation_waiting_head = conn.active_next;
                if (server.mutation_waiting_head == null) server.mutation_waiting_tail = null;
                conn.active_next = null;
                // Nothing closes a connection that waits with a
                // complete request: it is neither reading nor sending.
                assert(conn.state == .ready);
                server.try_dispatch(conn);
            }
        }

        /// Drain suspended connections — called when a pipeline slot
        /// frees up. TB pattern: resume_receive re-drains suspended
        /// messages when journal/repair slots become available.
        fn resume_suspended(server: *Server) void {
            // Pair: head/tail are either both set or both null at entry.
            // A ready connection re-dispatched mid-drain may re-suspend
            // itself (no free slot), so we can't assert emptiness on exit.
            assert((server.suspended_head == null) == (server.suspended_tail == null));

            var conn = server.suspended_head;
            server.suspended_head = null;
            server.suspended_tail = null;

            while (conn) |c| {
                const next = c.active_next;
                c.active_next = null;
                conn = next;

                if (c.state == .ready) {
                    server.try_dispatch(c);
                }
            }
        }

        /// Callback: a stream's send ended.
        /// Also a refusal's answer sent: its hold begins.
        fn on_connection_stream_sent(ctx: *anyopaque, conn: *Connection) void {
            const server: *Server = @ptrCast(@alignCast(ctx));
            switch (conn.state) {
                .streaming => server.live.sent(server.connections, conn, server.tick_count),
                .refusing => server.live.refusal_sent(server.connections, conn, server.tick_count),
                .free, .receiving, .ready, .sending, .closing => unreachable,
            }
        }

        // =============================================================
        // Streams (live updates): what the pipeline tells
        // `server_streams.zig`, and what it answers.
        // =============================================================

        /// At the first dispatch of a request routed to `operation`: a
        /// Datastar GET over HTTP/1.1 to a live operation takes a place
        /// before any handler runs (`.stream`), or is refused and
        /// answered (`.refused`): for no place, for its operation's
        /// pause after a time limit, or for a session change its cookie
        /// crossed. Any other request takes none (`.none`) and is
        /// answered once, as any request is: HTTP/1.0 has no chunked
        /// response, and a navigation wants a document.
        fn stream_open(
            server: *Server,
            conn: *Connection,
            operation: App.Operation,
            http_1_0: bool,
        ) enum { none, stream, refused } {
            assert(conn.state == .ready);
            if (!App.is_live(operation)) return .none;
            if (!conn.is_datastar_request) return .none;
            if (http_1_0) return .none;
            const random = server.state_machine.prng.int(u64);
            const opened = server.live.open(
                server.connections,
                conn,
                @intFromEnum(operation),
                server.tick_count,
                random,
            );
            const retry_ms = switch (opened) {
                .stream => return .stream,
                .refused => |retry_ms| retry: {
                    server.tracer.count(.streams_refused, 1);
                    break :retry retry_ms;
                },
                .paused => |retry_ms| retry: {
                    server.tracer.count(.streams_refused_paused, 1);
                    break :retry retry_ms;
                },
                .session => |retry_ms| retry: {
                    server.tracer.count(.streams_refused_session, 1);
                    break :retry retry_ms;
                },
            };
            server.stream_retry_respond(conn, retry_ms);
            return .refused;
        }

        /// A stream request that took a place and is not given its first
        /// page: its first render failed (the handler threw, the sidecar
        /// was killed or is not there, the time limit passed, the page
        /// does not fit a stream, the answer changed the session), or
        /// its stream was ended (a session change, its lifetime) before
        /// that page was sent. It is answered as a refusal is, never
        /// with the failure page: an event appended to a page that is
        /// fine, and a clean end, after which Datastar never asks again,
        /// so that the page would not be live until reloaded. The retry
        /// is the one a refusal now would be told (`Streams.retry_now`),
        /// not counted as a refusal: its own counter, and the place, if
        /// it still holds one, is freed by whoever ends its render or
        /// its connection.
        fn stream_first_render_failed(server: *Server, conn: *Connection) void {
            assert(conn.state == .ready);
            assert(conn.is_datastar_request);
            const random = server.state_machine.prng.int(u64);
            const retry_ms = server.live.streams.retry_now(server.tick_count, random);
            log.mark.debug("stream: first page not given, told to ask again fd={d} retry={d}ms", .{
                conn.fd,
                retry_ms,
            });
            server.tracer.count(.streams_first_render_failed, 1);
            server.live.place_release_unrendered(server.connections, conn, server.tick_count);
            server.stream_retry_respond(conn, retry_ms);
        }

        /// Answer the ready stream request with a stream's headers and
        /// one `retry` of `retry_ms`, with a new visitor's cookie, and
        /// hold the connection until `ServerStreams.periodic` ends it
        /// (`Connection.stream_refuse`, `constants.live_refusal_hold_ms`).
        fn stream_retry_respond(server: *Server, conn: *Connection, retry_ms: u32) void {
            assert(conn.state == .ready);
            assert(retry_ms > 0);
            const cookie_header = http_response.format_cookie_header(
                &conn.identity.?,
                .none,
                server.state_machine.secret_key,
            );
            const cookie = if (cookie_header.len > 0) cookie_header.slice() else null;
            conn.stream_refuse(retry_ms, cookie);
        }

        /// Answer a ready request the server could not carry out: the
        /// failure page (`failure_respond`), or, for a request that
        /// holds a stream's place (or held one the server ended), the
        /// retry (`stream_first_render_failed`). A live operation is a
        /// read, so a stream's request never has writes saved and not
        /// shown, nor a session change to set.
        fn request_failure_respond(
            server: *Server,
            conn: *Connection,
            outcome: failure_page.Outcome,
            session: App.SessionAction,
            reference: ?u128,
        ) void {
            assert(conn.state == .ready);
            switch (server.live.place_of(server.connections, conn)) {
                .none => server.failure_respond(conn, outcome, session, reference),
                .held, .ended => {
                    assert(outcome != .saved_not_shown);
                    assert(session == .none);
                    server.stream_first_render_failed(conn);
                },
            }
        }

        /// The request on `slot` was sent to the sidecar: if it holds a
        /// place, its stream's render starts, the first (`.request`) or
        /// a re-render (`.stream`). The counter the stream will keep is
        /// taken here, and it is no later than the reads of the render:
        /// a one-trip render's queries ran before its CALL was sent, in
        /// this same call from the dispatch, and no commit point
        /// (`commit_execute_writes`, `commit_handle`) is reached between
        /// them; a two-trip render's run when its route answers, later.
        fn stream_render_start(server: *Server, slot: *PipelineSlot, conn: *Connection) void {
            assert(slot.connection.? == conn);
            assert(slot.stream == null);
            const stream = switch (server.live.place_of(server.connections, conn)) {
                .none => {
                    assert(slot.kind == .request);
                    return;
                },
                .held => |stream| stream,
                // Taken in `try_dispatch`, before the dispatch.
                .ended => unreachable,
            };
            switch (slot.kind) {
                .request => assert(conn.state == .ready),
                .stream => assert(conn.state == .streaming),
                .none, .submitted, .cron => unreachable,
            }
            slot.stream = stream;
            const commits = &server.state_machine.storage.commits;
            if (slot.reads_counter) |counter| assert(counter == commits.counter);
            server.live.streams.render_start(
                stream,
                server.tick_count,
                server.monotonic_ns(),
                commits,
            );
        }

        /// The slot's render ends without a page. A first render's
        /// stream ends with it: its request is answered once, or its
        /// connection is gone, by whoever released it. A re-render
        /// sends nothing, and its stream is tried again after its
        /// backoff (or is over, if it ended meanwhile).
        fn stream_release(server: *Server, slot: *PipelineSlot) void {
            const stream = slot.stream.?;
            slot.stream = null;
            const conn = slot.connection.?;
            const tick_now = server.tick_count;
            const rendered: Streams.Rendered = if (slot.stream_answered) .failed else .cut;
            switch (slot.kind) {
                .request => {
                    const ended = server.live.first_render_end(
                        server.connections,
                        conn,
                        stream,
                        tick_now,
                        server.monotonic_ns(),
                        rendered,
                    );
                    assert(ended == .closed);
                },
                .stream => switch (server.live.rerender_end(
                    server.connections,
                    conn,
                    stream,
                    tick_now,
                    server.monotonic_ns(),
                    rendered,
                )) {
                    .failed => {
                        log.mark.debug("ref={x:0>32}: stream: re-render failed stream={d}", .{
                            slot.reference,
                            stream,
                        });
                        server.tracer.count(.stream_rerenders_failed, 1);
                    },
                    .ended => {
                        server.tracer.count(.stream_rerenders_failed, 1);
                        server.tracer.count(.streams_ended_failing, 1);
                    },
                    .closed => {},
                    .send, .unchanged => unreachable,
                },
                .none, .submitted, .cron => unreachable,
            }
        }

        /// Before the statements run for one slot: what was read before
        /// is not this slot's.
        fn slot_reads_begin(server: *Server, slot: *PipelineSlot) void {
            _ = server.state_machine.storage.tables_read_take();
            if (slot.reads_counter == null) {
                slot.reads_counter = server.state_machine.storage.commits.counter;
            }
        }

        /// After them: what they read is this slot's.
        fn slot_reads_end(server: *Server, slot: *PipelineSlot) void {
            // Taken: a one-trip request's queries run before its stage.
            assert(slot.kind != .none);
            assert(slot.reads_counter != null);
            slot.reads |= server.state_machine.storage.tables_read_take();
        }

        /// What a stream's render that ended with a page tells the
        /// streams: the tables its statements read, and the page's
        /// checksum. The counter the stream keeps (taken at
        /// `stream_render_start`) is no later than those reads.
        fn stream_page(server: *const Server, slot: *const PipelineSlot) Streams.Rendered {
            assert(slot.stage == .render);
            assert(slot.response_large == null);
            // Pair: `stream_page_refused` refused a session change and a
            // page a stream does not carry.
            assert(slot.sidecar.handle_session == .none);
            const html = slot.sidecar.html();
            // A walk of the page: `stream_page_refused` checked it.
            if (constants.verify) assert(http_response.stream_page_fits(html));
            const entry = &server.live.streams.entries[slot.stream.?];
            assert(entry.rendering);
            assert(entry.counter_dispatched <= slot.reads_counter.?);
            server.tracer.stop(.{ .pipeline_stage = .{
                .stage = .render,
                .slot = server.slot_index(slot),
                .op = @intFromEnum(slot.msg.?.operation),
            } });
            return .{ .page = .{ .reads = slot.reads, .checksum = checksum(html) } };
        }

        /// A stream's first render ended with a page, accepted: it is
        /// the stream's first event, or, when the stream was ended while
        /// the render ran, the request is told to ask again
        /// (`stream_first_render_failed`).
        fn stream_first_render_end(server: *Server, slot: *PipelineSlot, conn: *Connection) bool {
            assert(slot.kind == .request);
            const page = server.stream_page(slot);
            const stream = slot.stream.?;
            slot.stream = null;
            switch (server.live.first_render_end(
                server.connections,
                conn,
                stream,
                server.tick_count,
                server.monotonic_ns(),
                page,
            )) {
                .send => {
                    const cookie_header = http_response.format_cookie_header(
                        &slot.identity.?,
                        .none,
                        server.state_machine.secret_key,
                    );
                    const cookie = if (cookie_header.len > 0) cookie_header.slice() else null;
                    conn.stream_open(slot.sidecar.html(), cookie);
                },
                .closed => {
                    server.tracer.count(
                        .{ .requests_by_failure = .{ .outcome = .nothing_applied } },
                        1,
                    );
                    server.stream_first_render_failed(conn);
                },
                .unchanged, .failed, .ended => unreachable,
            }
            assert(server.commit_dispatch_entered);
            server.commit_dispatch_completed = true;
            server.pipeline_reset(slot);
            return false;
        }

        /// A re-render ended with a page: sent as the stream's next
        /// event, unless it is the page sent last, or the stream ended
        /// while the render ran. Never a failure page.
        fn stream_rerender_end(server: *Server, slot: *PipelineSlot, conn: *Connection) bool {
            assert(slot.kind == .stream);
            const page = server.stream_page(slot);
            const stream = slot.stream.?;
            slot.stream = null;
            switch (server.live.rerender_end(
                server.connections,
                conn,
                stream,
                server.tick_count,
                server.monotonic_ns(),
                page,
            )) {
                .send => {
                    server.tracer.count(.stream_rerenders_sent, 1);
                    conn.stream_event(slot.sidecar.html());
                },
                .unchanged => server.tracer.count(.stream_rerenders_unchanged, 1),
                .closed => {},
                .failed, .ended => unreachable,
            }
            assert(server.commit_dispatch_entered);
            server.commit_dispatch_completed = true;
            server.pipeline_reset(slot);
            return false;
        }

        /// After worker completions and crons: the stream `Streams.next`
        /// names is rendered again, its request dispatched from its
        /// connection's receive buffer with its identity and a fresh
        /// time, if a sidecar, a slot and a channel are free now;
        /// otherwise it is named again on a later call. Only a
        /// connection waiting for a slot holds re-renders back
        /// (`suspended_head`): one waiting for the mutation turn needs
        /// the turn, not a slot.
        fn stream_rerender_try(server: *Server) void {
            assert(server.sidecar_bus_wired);
            assert(!server.commit_dispatch_entered);
            const commits = &server.state_machine.storage.commits;
            const waiting = server.suspended_head != null;
            const stream = server.live.streams.next(
                server.tick_count,
                server.monotonic_ns(),
                commits,
                waiting,
            ) orelse return;
            if (!server.sidecar_any_ready()) return;
            // Pair: what a CALL's send needs besides `ready`.
            assert(server.shm_bus.region != null);
            const slot = server.acquire_idle_slot() orelse return;
            const channel = server.ready_channel().?;
            const conn = server.live.stream_connection(server.connections, stream);
            // Pair: `next` names no stream whose send is in progress.
            assert(conn.state == .streaming);
            assert(!conn.stream_sending());
            const request = conn.recv_buf[0..conn.recv_pos];
            const parsed = switch (http.parse_request(request, App.request_body_max)) {
                .complete => |parsed| parsed,
                .incomplete, .invalid => unreachable,
            };
            // Pair: the stream was opened for a route to a live operation.
            const route = native_route(parsed.method, parsed.path).?;
            assert(App.is_live(route.operation));
            assert(!route.operation.is_mutation());
            slot.kind = .stream;
            slot.connection = conn;
            slot.identity = conn.identity.?;
            slot.channel = channel;
            slot.pending_since = server.tick_count;
            slot.now_ms = server.state_machine.now_ms;
            Failures.slot_reference_take(server, slot);
            switch (server.dispatch_sidecar_slot(slot, &route, &parsed)) {
                .sent => server.stream_render_start(slot, conn),
                .mutation_turn_taken => unreachable,
                // A CALL is not sent only when the shared memory is not
                // ready (`send_combined_for_slot`, `send_call`), and
                // `sidecar_any_ready` above found it ready: it is set
                // once, after its region, and neither is taken back
                // while the server runs (`shm_bus.zig`).
                .not_sent => unreachable,
            }
        }

        /// The render of `stream` in flight passed the request time
        /// limit: no stream render of its operation starts for its pause
        /// (`constants.live_pause_min_ms`), and a stream request for it
        /// is refused meanwhile. Its end, when the kill lets go of its
        /// slot, is not counted against the stream.
        fn stream_time_limit(server: *Server, stream: u8) void {
            const entry = &server.live.streams.entries[stream];
            assert(entry.rendering);
            const operation: App.Operation = @enumFromInt(entry.operation);
            assert(App.is_live(operation));
            const pause_ticks = server.live.streams.render_time_limit(stream, server.tick_count);
            assert(pause_ticks >= constants.live_pause_min_ticks);
            log.mark.warn("stream: .{s} passed the time limit, its streams paused for {d} ms", .{
                @tagName(operation),
                pause_ticks * constants.tick_ms,
            });
            server.tracer.count(.stream_pauses, 1);
        }

        /// The server's monotonic time, the tracer's clock, in
        /// nanoseconds: what a stream's re-render took is measured on it
        /// (`constants.live_rerender_wait_factor`). A simulation's moves
        /// by the tick.
        fn monotonic_ns(server: *const Server) u64 {
            return server.time.monotonic().ns;
        }

        /// Null when a stream's first page, answered with no session
        /// change, fits a stream's event (`stream_page_fits`: a stream
        /// never borrows a large buffer). Otherwise what its client is
        /// told, with a warning: a session change answered by a live
        /// operation is a violation; a page too long for a stream fails
        /// (a violation past what the SDK lets through, as for any page).
        fn stream_page_refused(slot: *const PipelineSlot) ?CancelOutcome {
            assert(slot.stage == .handle_pending);
            assert(slot.stream != null);
            const operation = @tagName(slot.sidecar.operation);
            if (slot.sidecar.handle_session != .none) {
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: .{s} opened a " ++
                    "stream and answered a session change", .{ slot.reference, operation });
                return .violation;
            }
            const html = slot.sidecar.html();
            if (http_response.stream_page_fits(html)) return null;
            log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: the page of .{s} " ++
                "is {d} bytes, a stream's limit is {d} (each line break takes more)", .{
                slot.reference,
                operation,
                html.len,
                http_response.stream_page_max,
            });
            const sdk_page_max = comptime App.response_body_max(.large, false);
            return if (html.len > sdk_page_max) .violation else .failed;
        }

        /// Callback: connection closed. Free resources and handle
        /// pipeline cleanup.
        fn on_connection_close(ctx: *anyopaque, conn: *Connection) void {
            const server: *Server = @ptrCast(@alignCast(ctx));
            // Pre: close never runs for a connection we never accepted.
            assert(server.connections_used > 0);
            server.connections_used -= 1;

            // Cancel any pipeline slot using this connection.
            for (server.pipeline_slots, 0..) |*slot, si| {
                if (slot.connection == conn and slot.stage != .idle) {
                    server.tracer.cancel_slot(@intCast(si));
                    Failures.call_abandoned(server, slot);
                    server.pipeline_reset(slot);
                    break;
                }
            }
            // After the slot: a first render it ran ended there.
            server.live.connection_closed(server.connections, conn, server.tick_count);
        }

        /// Wire the sidecar Bus and Client into the server and SM.
        /// Called AFTER the server is stored at its final address
        /// (caller's stack or heap). Takes &self — pointers to
        /// embedded fields are stable because self won't move.
        ///
        /// Two-phase init: Server.init returns the struct, then
        /// wire_sidecar takes addresses of the embedded fields.
        /// This avoids dangling pointers from return-by-value.
        ///
        /// sidecar_path: unix socket path for the sidecar listener.
        ///   Non-null: calls start_listener (production — creates socket).
        ///   Null: no listener (sim — test sets listen_fd directly after).
        ///
        /// port: the port the server listens on, which names its shared
        /// memory (`tiger-<port>`, `tiger-<port>-workers`). The server
        /// has no shutdown: it is stopped by a signal or by its own
        /// assertions, and what it mapped stays in the system. Named
        /// for the port, the next server on that port finds the regions
        /// and replaces them (`create` unlinks first), so a machine
        /// holds one pair per port however often a server is
        /// restarted. Named for the process, as they were, every start
        /// left 10 MB behind for good. Holding the port is what makes
        /// replacing safe: no server that still runs can own a region
        /// of that name.
        pub fn wire_sidecar(
            server: *Server,
            allocator: std.mem.Allocator,
            sidecar_path: ?[]const u8,
            port: u16,
        ) !void {
            // Pre: wire runs once, after init, before tick.
            comptime assert(App.sidecar_count > 0);
            assert(port != 0);
            assert(!server.sidecar_bus_wired);
            // The socket first: it is the step an operator's mistake
            // fails (a directory that is not there), and failing it
            // before anything is mapped leaves nothing behind. A server
            // whose sidecar can never reach it would answer every
            // request that nothing was applied: it is not started at
            // all instead. No sidecar
            // is accepted before the first tick, so none can find the
            // socket and not the shared memory.
            try server.sidecar_bus.init_pool(
                allocator,
                server.io,
                @ptrCast(server),
                sidecar_on_frame,
                sidecar_on_close,
            );
            if (sidecar_path) |path| try server.sidecar_bus.start_listener(path);

            // Wire SHM dispatch — shared memory is the sole transport.
            var shm_name_buf: [64]u8 = undefined;
            const shm_name = std.fmt.bufPrint(&shm_name_buf, "tiger-{d}", .{port}) catch
                unreachable;
            try server.shm_bus.create(shm_name, shm_on_frame, @ptrCast(server));
            server.shm_bus.set_ready();
            log.info("shm transport: {s}", .{shm_name});
            // Worker SHM — separate region for background dispatch.
            var worker_shm_buf: [64]u8 = undefined;
            const worker_shm_name = std.fmt.bufPrint(
                &worker_shm_buf,
                "tiger-{d}-workers",
                .{port},
            ) catch unreachable;
            try server.worker_dispatch.create(worker_shm_name);
            log.info("worker shm transport: {s}", .{worker_shm_name});
            server.sidecar_bus_wired = true;
            // What the log left unresolved, now that nothing else can
            // run before it is ended.
            Workers.recovered_end(server);
        }

        /// Test-only: wire sidecar with anonymous mmap (no /dev/shm).
        /// Used by sim_sidecar_harness.zig to avoid filesystem dependencies.
        pub fn wire_sidecar_test(server: *Server, allocator: std.mem.Allocator) !void {
            comptime assert(App.sidecar_count > 0);
            server.shm_bus.create_test(shm_on_frame, @ptrCast(server));
            server.shm_bus.set_ready();
            server.worker_dispatch = WorkerDispatch.init_test();
            try server.sidecar_bus.init_pool(
                allocator,
                server.io,
                @ptrCast(server),
                sidecar_on_frame,
                sidecar_on_close,
            );
            server.sidecar_bus_wired = true;
            Workers.recovered_end(server);
        }

        pub fn deinit(server: *Server, allocator: std.mem.Allocator) void {
            assert(server.connections.len == connections_max);
            assert(server.pipeline_slots.len == pipeline_slots_max);
            if (server.sidecar_bus_wired) {
                server.shm_bus.deinit();
                server.worker_dispatch.deinit();
                server.sidecar_bus.deinit(allocator);
            }
            for (server.connections) |*conn| {
                if (conn.fd > 0) {
                    server.io.close(conn.fd);
                }
            }
            allocator.free(server.connections);
            allocator.free(server.pipeline_slots);
            server.response_pool.deinit(allocator);
            server.* = undefined;
        }

        /// One tick of the server: `constants.tick_ms` of time, however
        /// busy the server is (see `wait_next`). Periodic work only — no
        /// connection scanning. TB pattern: callbacks drive request
        /// processing (recv_callback → dispatch → send). The tick handles:
        ///
        /// 1. Accept new connections (drain pending)
        /// 2. Update wall-clock time; mark the tables changed other
        ///    than by this server's transactions (`changes_check`)
        /// 3. Resume suspended connections (no-slot retry)
        /// 4. Sidecar response timeout (scans pipeline_slots_max only)
        /// 5. What `poll` does
        /// 6. Worker deadlines
        /// 7. Metrics emission
        pub fn tick(server: *Server) void {
            assert(server.listen_fd > 0);
            // Pair with `sidecar_kill_take`: the owner took every kill
            // asked for since the last tick, before `tick_accept` can
            // give a connection's index to another process.
            for (server.sidecar_kills) |kill| assert(kill == null);
            server.tick_count +%= 1;
            server.time.tick();
            defer if (constants.verify) server.invariants();

            server.cron_schedule.advance(server.tick_count);

            if (server.sidecar_bus_wired) {
                server.sidecar_bus.tick_connections();
                server.sidecar_bus.tick_accept();
            }
            server.maybe_accept();
            server.update_time();
            server.state_machine.storage.changes_check();
            // Resume suspended connections when slots are free. Busy faults
            // suspend connections after pipeline_reset, so they need a tick-
            // driven retry. Cost is O(pipeline_slots_max) per tick, not O(N
            // connections) — bounded by the slot array scan in try_dispatch.
            // A slot reset outside a dispatch (its connection closed)
            // gives the mutation turn back with no drain following.
            server.resume_mutation_waiter();
            if (server.suspended_head != null) {
                // An overdue stream first, as after a dispatch.
                if (server.sidecar_bus_wired) server.stream_rerender_try();
                server.resume_suspended();
            }
            if (server.sidecar_bus_wired) {
                server.timeout_sidecar_response();
            }
            server.poll_sidecar();
            if (server.sidecar_bus_wired) {
                Workers.check_worker_deadlines(server);
            }
            const send_overdue = server.live.periodic(server.connections, server.tick_count);
            if (send_overdue > 0) server.tracer.count(.streams_ended_send_overdue, send_overdue);
            Failures.tick(server);
            server.log_metrics();
        }

        /// Take the sidecar's answers and move worker dispatches along.
        /// Everything here is driven by what has arrived, not by time,
        /// so the event loop calls it as often as it likes between
        /// ticks (`Wait.poll`); `tick` calls it once as well. It does
        /// not advance `tick_count`.
        pub fn poll(server: *Server) void {
            defer if (constants.verify) server.invariants();

            server.poll_sidecar();
        }

        fn poll_sidecar(server: *Server) void {
            server.poll_shm();
            if (server.sidecar_bus_wired) {
                Workers.dispatch_pending_workers(server);
                Workers.submitted_start(server);
                Workers.cron_try_start(server);
                server.stream_rerender_try();
            }
        }

        // --- Accept ---

        /// Drain all pending connections per tick. Direct non-blocking
        /// accept — same primitive as the sidecar bus. No epoll
        /// registration, no ONESHOT race, deterministic per-tick.
        fn maybe_accept(server: *Server) void {
            assert(server.connections_used <= server.connections.len);
            while (server.connections_used < server.connections.len) {
                const accepted_fd = server.io.try_accept(server.listen_fd) orelse return;
                assert(accepted_fd > 0);
                IO.set_tcp_options(accepted_fd);

                const conn = for (server.connections) |*conn| {
                    if (conn.state == .free) break conn;
                } else unreachable;

                conn.on_accept(accepted_fd);
                server.connections_used += 1;
                log.debug("accepted connection fd={d}", .{accepted_fd});
            }
            assert(server.connections_used == server.connections.len);
            if (!server.connections_limit_logged) {
                server.connections_limit_logged = true;
                log.warn(
                    "maybe_accept: connection limit reached: {d} open. " ++
                        "Further clients wait until one closes (logged once)",
                    .{server.connections_used},
                );
            }
        }

        // --- Inbox: process ready requests ---

        /// Read the wall clock, every tick. Each operation takes the
        /// value when it takes its slot and keeps it to its end
        /// (`PipelineSlot.now_ms`), so the clock moves on whatever is
        /// in flight. It used to stand still while any slot was active,
        /// so that a request saw one time from start to commit: under
        /// steady load no tick found the pipeline idle and the time
        /// went stale for as long as the load lasted.
        pub fn update_time(server: *Server) void {
            const now_ms = @divFloor(server.time.realtime(), std.time.ns_per_ms);
            assert(now_ms > 0); // The wall clock of a running server is past the epoch.
            server.state_machine.set_time(now_ms);
        }

        /// The operation's context its CALLs begin with
        /// (`protocol.operation_context_size`): its time, who is
        /// asking and its seed. A request's visitor is never zero; a
        /// submitted operation and a cron's run have no browser, and
        /// name no visitor and no user.
        pub fn operation_context(slot: *const PipelineSlot) proto_limits.OperationContext {
            assert(slot.now_ms > 0);
            switch (slot.kind) {
                .none => unreachable,
                .request, .stream => {
                    const identity = slot.identity.?;
                    assert(identity.visitor != 0);
                    // Pair: `dispatch_native`, `dispatch_sidecar` and
                    // `stream_rerender_try` copied it.
                    assert(slot.connection.?.identity.?.visitor == identity.visitor);
                    return .{
                        .now_ms = slot.now_ms,
                        .visitor = identity.visitor,
                        .user = identity.user,
                        .seed = slot.random.seed,
                    };
                },
                .submitted, .cron => {
                    assert(slot.identity == null);
                    assert(slot.connection == null);
                    // I5: what a worker may submit, and nothing else.
                    if (slot.kind == .submitted) {
                        assert(slot.sidecar.worker_completes_op != 0);
                        assert(slot.sidecar.is_mutation);
                        assert(App.is_submitted(slot.sidecar.operation));
                    }
                    const seed = slot.random.seed;
                    return .{ .now_ms = slot.now_ms, .visitor = 0, .user = 0, .seed = seed };
                },
            }
        }

        /// The operation's time, in seconds: the unit of the log's
        /// timestamps, of a dispatch's `dispatched_at` and of a native
        /// handler's `ctx.fw.now`.
        fn operation_time_s(slot: *const PipelineSlot) i64 {
            assert(slot.stage != .idle);
            assert(slot.now_ms > 0);
            return @divFloor(slot.now_ms, std.time.ms_per_s);
        }

        /// Find a free pipeline slot. Round-robin across slots that have
        /// a ready sidecar connection. Native handlers always use slot[0].
        /// Returns null if no slot is free or no connections are ready.
        /// Acquire an idle pipeline slot. First-fit (TB pattern from
        /// `iops.zig`'s `acquire`). Returns null when every slot is
        /// non-idle. Caller transitions the slot out of `.idle` by
        /// setting `slot.stage` before releasing the dispatch lock.
        pub fn acquire_idle_slot(server: *Server) ?*PipelineSlot {
            comptime assert(pipeline_slots_max > 0);
            for (server.pipeline_slots) |*slot| {
                if (slot.stage == .idle) return slot;
            }
            return null;
        }

        /// The channel a new sidecar request goes to: of those whose
        /// Unix-socket connection has completed the READY handshake,
        /// the one with the fewest requests, the first of them on a
        /// tie. Null when no sidecar is paired. How many sidecar
        /// processes there are decides how many handlers run at once,
        /// and nothing else: a request is given to exactly one
        /// (`SlotHeader.owner`).
        ///
        /// Not an acquire: any number of slots may name the same
        /// channel (see `SidecarChannel`). The binding ends when
        /// `slot.reset()` clears the field.
        pub fn ready_channel(server: *Server) ?*SidecarChannel {
            comptime assert(App.sidecar_count > 0);
            var best: ?*SidecarChannel = null;
            var best_count: u32 = std.math.maxInt(u32);
            for (&server.sidecar_channels) |*channel| {
                if (!channel.ready) continue;
                // A worker process runs a worker's run and nothing else.
                if (channel.role != .requests) continue;
                assert(channel.process != 0);
                var count: u32 = 0;
                for (server.pipeline_slots) |*slot| {
                    if (slot.channel == channel) count += 1;
                }
                if (count < best_count) {
                    best = channel;
                    best_count = count;
                }
            }
            return best;
        }

        /// Whether a connection is already assigned to a pipeline slot.
        /// Prevents dispatching the same connection to multiple slots
        /// (the connection stays .ready during async dispatch).
        fn connection_dispatched(server: *const Server, conn: *const Connection) bool {
            // A closed connection should never still appear on a slot —
            // on_connection_close resets the slot.
            assert(conn.state != .free);
            for (server.pipeline_slots) |*slot| {
                if (slot.stage != .idle and slot.connection == conn) return true;
            }
            return false;
        }

        /// Whether any pipeline slot is currently active (non-idle).
        fn any_slot_active(server: *const Server) bool {
            comptime assert(pipeline_slots_max > 0);
            for (server.pipeline_slots) |*slot| {
                if (slot.stage != .idle) return true;
            }
            return false;
        }

        /// The sidecar bus connection a channel belongs to: channel i
        /// is connection i (`sidecar_on_close`, READY). Not the slot's
        /// index: any slot can name any channel.
        fn channel_index(server: *const Server, channel: *const SidecarChannel) u8 {
            const base = @intFromPtr(&server.sidecar_channels[0]);
            const addr = @intFromPtr(channel);
            const offset = addr - base;
            assert(offset % @sizeOf(SidecarChannel) == 0); // aligned to channel boundary
            const idx = offset / @sizeOf(SidecarChannel);
            assert(idx < sidecar_connections_max);
            return @intCast(idx);
        }

        /// Derive slot index from pointer. Slot index = position in
        /// pipeline_slots array = the slot's index in the shared
        /// memory region (`shm_bus`), not a sidecar connection's.
        /// No mapping table. Direct pairing by array position.
        /// Do NOT add a routing table — the index IS the route.
        pub fn slot_index(server: *const Server, slot: *const PipelineSlot) u8 {
            const base = @intFromPtr(server.pipeline_slots.ptr);
            const addr = @intFromPtr(slot);
            const offset = addr - base;
            assert(offset % @sizeOf(PipelineSlot) == 0); // aligned to slot boundary
            const idx = offset / @sizeOf(PipelineSlot);
            assert(idx < pipeline_slots_max);
            return @intCast(idx);
        }

        /// Pipeline state machine — drives route → prefetch → handle → render.
        /// Called from process_inbox (start). When a handler returns .pending,
        /// the async callback calls commit_dispatch to resume.
        /// TB's commit_dispatch pattern.
        ///
        /// Each stage either completes (advance to next) or pends (return).
        /// For native handlers, all stages complete in one call. For async
        /// handlers (Phase 2), a stage may return .pending.
        /// Drive the pipeline state machine for one slot until it either
        /// completes a stage transition that needs IO (and returns), or
        /// finishes the request. Each stage is a helper that either
        /// returns `true` (advanced — loop again) or `false` (suspended /
        /// done — exit). The switch here is the only place control flow
        /// lives; the helpers are leaf logic.
        ///
        /// TB pattern: bounded loop. Forward-advancing stages × 2
        /// iterations for safety:
        ///
        ///   bound = advancing_stages_max × 2
        ///         = 6 × 2
        ///         = 12
        ///
        /// Forward-advancing stages: route, prefetch, handle,
        /// execute_writes, render, plus the `prefetch` re-entry point
        /// that 2-RT uses after route_prefetch RESULT (counted once
        /// since the loop bounds *iterations*, not unique stages).
        /// The `.idle`, `.handle_pending`, and `.route_prefetch_pending`
        /// stages exit immediately and never consume an iteration —
        /// they're cross-tick stalls awaiting `commit_dispatch_resume`.
        /// If the loop exceeds the bound it
        /// means a helper made a backward jump or infinite cycle —
        /// crash (`unreachable`).
        ///
        /// **Server-level re-entrancy guard** per Decision A
        /// (`docs/internal/decision-runtime-topology.md`):
        /// `server.commit_dispatch_entered` is asserted false at
        /// entry, set true for the body, cleared on exit. Mirrors TB
        /// at `vsr/replica.zig:448, 4371-4372`.
        ///
        /// `commit_dispatch_completed` is symmetric with `_entered`:
        /// asserted false at entry (prior dispatch must have consumed
        /// and cleared it), set true at completion sites, cleared in
        /// defer after the eager-drain decision is made. The defer
        /// pair-asserts `slot.stage == .idle` — pair invariant against
        /// the set sites which call `pipeline_reset`.
        fn commit_dispatch(server: *Server, slot: *PipelineSlot) void {
            assert(!server.commit_dispatch_entered);
            assert(!server.commit_dispatch_completed);
            server.commit_dispatch_entered = true;
            defer {
                // _entered is a stack-frame guard, NOT an "awaiting
                // async completion" flag. With N concurrent pipeline
                // slots (default pipeline_slots = 4), holding _entered
                // across a slot's async pending interval would block
                // every other slot's dispatch. That diverges from TB
                // (which has serial commits) but matches our N-slot
                // concurrency model. Always clear on exit.
                server.commit_dispatch_entered = false;
                // Decision A: drain runs after the guard clears so
                // try_dispatch's recursive commit_dispatch call is
                // safe. Drain only on completion — busy/error paths
                // suspend the connection mid-dispatch; draining
                // would pull it straight back and recurse forever
                // under sustained faults.
                if (server.commit_dispatch_completed) {
                    assert(slot.stage == .idle);
                    server.commit_dispatch_completed = false;
                    server.drain_suspended_after_dispatch();
                }
            }

            for (0..12) |_| {
                const advance = switch (slot.stage) {
                    // Cross-tick stall states — exit, await resume.
                    // (`.execute_route_prefetch` stalls too, when it
                    // finds the mutation turn taken: its helper
                    // returns false with the stage unchanged.)
                    .idle,
                    .handle_pending,
                    .route_prefetch_pending,
                    => return,
                    .route => server.commit_route(slot),
                    .prefetch => server.commit_prefetch(slot),
                    .handle => server.commit_handle(slot),
                    // Sidecar-only stages — only reachable when
                    // `dispatch_sidecar` set them, which implies
                    // `slot.channel != null` and `sidecar_bus_wired`.
                    // `commit_execute_*` assert both.
                    .execute_route_prefetch => server.commit_execute_route_prefetch(slot),
                    .execute_writes => server.commit_execute_writes(slot),
                    .render => server.commit_render(slot),
                };
                if (!advance) return;
            }
            unreachable; // loop bound exceeded — pipeline bug
        }

        /// Re-entry into `commit_dispatch` from a callback (after
        /// parsing a sidecar RESULT). Distinct symbol so callers
        /// self-document the re-entry vs fresh-dispatch distinction;
        /// no other load. Diverges from TB's `commit_dispatch_resume`
        /// (vsr/replica.zig:4544-4545) which clears `_entered` (TB
        /// holds it across the async interval because commits are
        /// serial). Tiger-web's `_entered` is per-stack-frame, so
        /// nothing to clear here.
        fn commit_dispatch_resume(server: *Server, slot: *PipelineSlot) void {
            assert(slot.stage != .idle);
            server.commit_dispatch(slot);
        }

        /// Drain one suspended connection onto a freed slot, if any.
        /// Called from `commit_dispatch`'s defer block (where the
        /// re-entrancy guard is already cleared) to preserve the
        /// "no extra tick of latency for the next request" property
        /// that pipeline_reset previously inlined. One drain per
        /// outer dispatch — multiple suspended connections drain
        /// across successive top-level dispatches, not via recursion.
        fn drain_suspended_after_dispatch(server: *Server) void {
            assert(!server.commit_dispatch_entered);
            // The dispatch that just ended may have given the mutation
            // turn back.
            server.resume_mutation_waiter();
            if (server.suspended_head == null) return;
            // A stream due for longer than `live_overdue_ms` goes before
            // a connection waiting for a slot (`Streams.next`).
            if (server.sidecar_bus_wired) server.stream_rerender_try();
            const conn = server.suspended_head.?;
            // The mutation woken above may have taken the freed slot.
            // Popping without one would send this connection to the
            // back of the queue.
            if (server.acquire_idle_slot() == null) return;
            server.suspended_head = conn.active_next;
            if (server.suspended_head == null) server.suspended_tail = null;
            conn.active_next = null;
            if (conn.state == .ready) {
                server.try_dispatch(conn);
            }
        }

        /// Route: parse HTTP and resolve to a typed Message. On unmapped
        /// request, synthesize an error response and close.
        fn commit_route(server: *Server, slot: *PipelineSlot) bool {
            // Per-op fork in `try_dispatch` routes sidecar-runtime ops
            // through `dispatch_sidecar` before they reach this
            // function. Slots that arrive at `.route` are guaranteed
            // native by construction.
            assert(slot.stage == .route);
            assert(slot.msg == null); // route hasn't produced one yet
            const conn = slot.connection orelse return false;
            assert(conn.state == .ready);
            const idx = server.slot_index(slot);
            const handler = &server.handlers[idx];

            const request = conn.recv_buf[0..conn.recv_pos];
            const parsed = switch (http.parse_request(request, App.request_body_max)) {
                .complete => |p| p,
                .incomplete, .invalid => unreachable,
            };
            // Pair: `try_dispatch` set it from the same request.
            assert(conn.is_datastar_request == parsed.is_datastar_request);

            const msg = handler.handler_route(parsed.method, parsed.path, parsed.body) orelse {
                if (handler.is_handler_pending()) return false;
                log.mark.warn(
                    "unmapped request: {s} {s} fd={d}",
                    .{ @tagName(parsed.method), parsed.path, conn.fd },
                );
                const resp = unmapped_response(conn);
                conn.keep_alive = false;
                conn.set_response(resp.offset, resp.len);
                // Pair assertion: completion sites must be inside a
                // dispatch (the defer reads commit_dispatch_completed).
                assert(server.commit_dispatch_entered);
                server.commit_dispatch_completed = true;
                server.pipeline_reset(slot);
                return false;
            };
            // Pair: `dispatch_native` gave the slot its connection's.
            assert(slot.identity != null);

            slot.msg = msg;
            slot.stage = .prefetch;
            server.tracer.start(
                .{ .pipeline_stage = .{
                    .stage = .prefetch,
                    .slot = idx,
                    .op = @intFromEnum(msg.operation),
                } },
            );
            return true;
        }

        /// Prefetch: run the handler's prefetch. Returns to `.handle` on success. On busy
        /// (no slot/cache available), reset and suspend the connection;
        /// resume_suspended will re-dispatch from the tick loop.
        fn commit_prefetch(server: *Server, slot: *PipelineSlot) bool {
            // Per-op fork guarantees sidecar slots never reach .prefetch.
            assert(slot.stage == .prefetch);
            assert(slot.msg != null); // route produced a message
            const sm = server.state_machine;
            const idx = server.slot_index(slot);
            const handler = &server.handlers[idx];
            const msg = slot.msg.?;

            if (msg.operation.is_mutation()) {
                if (server.mutation_turn) |holder| {
                    if (holder != idx) {
                        // A sidecar mutation or a worker completion is
                        // between its rows and its writes. Nothing has
                        // been read for this one yet: give the slot
                        // back and wait.
                        server.tracer.cancel_slot(idx);
                        const waiting_conn = slot.connection.?;
                        server.pipeline_reset(slot);
                        server.mutation_wait(waiting_conn);
                        return false;
                    }
                } else {
                    server.mutation_turn = idx;
                }
            }

            // Pair: `dispatch_native` gave the slot its connection's.
            assert(slot.identity != null);

            slot.cache = handler.handler_prefetch(sm.storage, &msg);
            // Prefetch result is null when the row doesn't exist (404)
            // OR when the handler intentionally returns null to skip
            // the handle phase. Both are normal — non-null is the
            // common case for happy-path requests.
            stdx.maybe(slot.cache == null);
            if (slot.cache != null) {
                server.tracer.stop(
                    .{ .pipeline_stage = .{
                        .stage = .prefetch,
                        .slot = idx,
                        .op = @intFromEnum(msg.operation),
                    } },
                );
                server.tracer.start(
                    .{ .pipeline_stage = .{
                        .stage = .handle,
                        .slot = idx,
                        .op = @intFromEnum(msg.operation),
                    } },
                );
                slot.stage = .handle;
                return true;
            }

            if (handler.is_handler_pending()) return false; // async IO in-flight

            // Busy: reset slot + suspend connection. Tick will re-dispatch.
            server.tracer.cancel_slot(idx);
            const busy_conn = slot.connection;
            server.pipeline_reset(slot);
            if (busy_conn) |bc| {
                if (bc.state == .ready) server.suspend_connection(bc);
            }
            return false;
        }

        /// Handle: run the domain logic inside a transaction, log the
        /// writes, and build the pipeline response. Mutations serialize
        /// through `handle_lock` (SQLite WAL allows concurrent readers
        /// but a single writer); read-only operations skip the lock.
        fn commit_handle(server: *Server, slot: *PipelineSlot) bool {
            // Per-op fork guarantees sidecar slots never reach .handle.
            const sm = server.state_machine;
            const idx = server.slot_index(slot);
            const handler = &server.handlers[idx];
            const msg = slot.msg.?;

            assert(slot.cache != null);
            assert(slot.identity != null);
            assert(slot.pipeline_resp == null);

            const is_mutation = msg.operation.is_mutation();
            // Pair: `commit_prefetch` took the turn before reading.
            if (is_mutation) assert(server.mutation_turn.? == idx);
            if (is_mutation) {
                // Lock is always free here. Acquire/release are
                // bracketed within commit_handle and
                // `commit_dispatch_entered` blocks re-entry, so no
                // other slot can hold the lock when we enter.
                // Reachability audit 2026-05-09 confirmed via
                // assert + full gate run.
                assert(server.handle_lock == null);
                server.handle_lock = idx;
            }

            const identity = slot.identity.?;
            const fw = Handlers.FwCtx{
                .identity = identity,
                .now = operation_time_s(slot),
                .random = slot.random,
            };

            if (is_mutation) sm.begin_batch();
            var write_view = if (is_mutation and server.wal != null)
                Storage.WriteView.init_recording(sm.storage, &server.wal_record_scratch)
            else
                Storage.WriteView.init(sm.storage);

            var dispatches = fw_worker.DispatchScope.init(&server.native_dispatches_buf);
            const handle_result = handler.handler_execute(
                slot.cache.?,
                msg,
                fw,
                &write_view,
                &dispatches,
            );

            // What the handle dispatched is committed with its writes
            // or the request fails with none of them kept: the steps a
            // sidecar's handle goes through in `.handle_pending` and
            // `.execute_writes`, in the same order.
            const wal_op_before = if (server.wal) |wal| wal.op else 0;
            // A native handler is trusted: a revoke from a read is a bug.
            const revoke = sm.revoke_cutoff(handle_result.session, slot.now_ms);
            if (revoke != null) assert(is_mutation);
            var refused = server.native_handle_refused(
                slot.reference,
                msg.operation,
                &write_view,
                &dispatches,
                revoke != null,
            );
            // A refusal is the handle's; past it, a failure is the commit's.
            const cause = if (refused) |outcome| Failures.native_cause(outcome) else .commit_failed;
            if (refused == null and is_mutation) {
                const now_s = operation_time_s(slot);
                if (revoke) |cutoff| {
                    if (!sm.revoke_write(cutoff, now_s)) refused = .failed;
                }
                if (refused == null and !server.append_writes_to_wal(
                    msg.operation,
                    now_s,
                    &write_view,
                    &dispatches,
                    revoke,
                )) refused = .failed;
            }
            if (refused) |outcome| {
                if (is_mutation) {
                    if (server.wal) |wal| assert(wal.op == wal_op_before);
                    if (server.wal) |wal| wal.transaction_rolled_back();
                    sm.rollback_batch();
                    server.handle_lock = null;
                }
                server.cancel_slot(slot, .in_dispatch, outcome, .{ .cause = cause });
                return false;
            }
            if (is_mutation) {
                sm.commit_batch();
                if (server.wal) |wal| wal.transaction_committed();
                assert(!slot.native_applied);
                slot.native_applied = write_view.record_count > 0 or dispatches.count > 0 or
                    revoke != null;
                // After the commit, as for a sidecar's handle: derived
                // state does not run ahead of the transaction.
                if (dispatches.count > 0) {
                    // Pair: a handle that dispatches on a server with no
                    // log was refused (`dispatches_have_log`).
                    assert(wal_op_before > 0);
                    Workers.add_dispatches_to_pending(
                        server,
                        dispatches.bytes(),
                        dispatches.count,
                        wal_op_before,
                        operation_time_s(slot),
                    );
                }
            }

            // A native handler is trusted: a user id of zero is a bug.
            if (handle_result.session.revokes()) |user| assert(user != 0);
            if (handle_result.session.changes_browser()) {
                if (handle_result.session != .sign_out) {
                    assert(handle_result.session.user_after() != 0);
                }
            }
            server.session_committed(slot, handle_result.session);
            slot.pipeline_resp = .{
                .status = handle_result.status,
                .session = handle_result.session,
            };

            server.tracer.stop(
                .{ .pipeline_stage = .{
                    .stage = .handle,
                    .slot = idx,
                    .op = @intFromEnum(msg.operation),
                } },
            );
            server.tracer.count(.{ .requests_by_operation = .{ .operation = msg.operation } }, 1);
            server.tracer.count(.{ .requests_by_status = .{ .status = handle_result.status } }, 1);

            if (is_mutation) {
                assert(server.handle_lock.? == idx);
                server.handle_lock = null;
            }

            slot.stage = .render;
            server.tracer.start(
                .{ .pipeline_stage = .{
                    .stage = .render,
                    .slot = idx,
                    .op = @intFromEnum(msg.operation),
                } },
            );
            return true;
        }

        /// Null when what a native handle wrote and dispatched can be
        /// committed; otherwise what its client is told, with a
        /// warning. Its writes are within the limits (`WriteView`
        /// refused the first that was not, and ran none after it); its
        /// writes and dispatches together fit the body of its one log
        /// entry, as a sidecar's do (`handle_answer_max`); and its
        /// dispatches can be committed. The first two fail the request.
        /// Checked after the handle returns and before anything is
        /// appended, so the transaction is rolled back with nothing
        /// logged.
        fn native_handle_refused(
            server: *const Server,
            reference: u128,
            operation: App.Operation,
            write_view: *const Storage.WriteView,
            dispatches: *const fw_worker.DispatchScope,
            revokes: bool,
        ) ?CancelOutcome {
            const wal_body_max = @import("wal.zig").body_max;
            assert(write_view.record_count <= proto_limits.writes_max);
            assert(write_view.record_pos <= Storage.WriteView.writes_size_max);
            if (write_view.refused) |refusal| {
                native_write_refused_log(reference, operation, write_view, refusal);
                return .failed;
            }
            // A refused dispatch is told as itself: the length below
            // lacks the calls that were not kept.
            const record_size: u32 = if (revokes) revocations.record_size else 0;
            const body_size = write_view.record_pos + dispatches.len + record_size;
            if (dispatches.refused == null and body_size > wal_body_max) {
                log.mark.warn("ref={x:0>32}: handle refused: .{s}: its {d} writes ({d} " ++
                    "bytes), {d} dispatches ({d} bytes) and a revoke ({d} bytes) come to {d} " ++
                    "bytes, the limit is {d}", .{
                    reference,
                    @tagName(operation),
                    write_view.record_count,
                    write_view.record_pos,
                    dispatches.count,
                    dispatches.len,
                    record_size,
                    body_size,
                    wal_body_max,
                });
                return .failed;
            }
            return Workers.native_dispatches_refused(server, reference, operation, dispatches);
        }

        fn native_write_refused_log(
            reference: u128,
            operation: App.Operation,
            write_view: *const Storage.WriteView,
            refusal: Storage.WriteView.Refusal,
        ) void {
            assert(write_view.refused_write >= 1);
            assert(write_view.refused_size > 0);
            switch (refusal) {
                .writes_too_many => log.mark.warn("ref={x:0>32}: handle refused: .{s}: " ++
                    "write {d}: a handle makes at most {d} writes", .{
                    reference,
                    @tagName(operation),
                    write_view.refused_write,
                    proto_limits.writes_max,
                }),
                .value_too_large => log.mark.warn("ref={x:0>32}: handle refused: .{s}: " ++
                    "write {d}: a text or blob parameter of {d} bytes, the limit is {d}", .{
                    reference,
                    @tagName(operation),
                    write_view.refused_write,
                    write_view.refused_size,
                    proto_limits.cell_value_max,
                }),
                .writes_too_large => log.mark.warn("ref={x:0>32}: handle refused: .{s}: " ++
                    "write {d}: the writes come to {d} bytes, the limit is {d}", .{
                    reference,
                    @tagName(operation),
                    write_view.refused_write,
                    write_view.refused_size,
                    Storage.WriteView.writes_size_max,
                }),
            }
        }

        /// Append what a native mutation's handle did to the WAL: its
        /// recorded SQL writes and its dispatches, one entry. True
        /// with no WAL (sim tests). A WAL that has stopped taking
        /// writes still counts the entry.
        ///
        /// False when the entry dispatches a worker and the marker
        /// could not be moved to it: nothing was appended, and the
        /// caller rolls the transaction back.
        fn append_writes_to_wal(
            server: *Server,
            operation: App.Operation,
            now: i64,
            write_view: *const Storage.WriteView,
            dispatches: *const fw_worker.DispatchScope,
            revoke: ?revocations.Cutoff,
        ) bool {
            assert(operation.is_mutation());
            assert(now >= 0);
            assert(dispatches.refused == null);
            // Pair: `native_handle_refused` refused a handle over the
            // limits, so the entry's body fits (`entry_prepare`).
            assert(write_view.refused == null);
            const record_size: u32 = if (revoke == null) 0 else revocations.record_size;
            assert(write_view.record_pos + dispatches.len + record_size <=
                @import("wal.zig").body_max);
            const wal = server.wal orelse return true;
            // A mutation's writes are recorded whenever there is a log.
            const record_buf = write_view.record_buf.?;
            wal.prepare_writes(
                operation,
                now,
                record_buf[0..write_view.record_pos],
                write_view.record_count,
                dispatches.bytes(),
                dispatches.count,
                revoke,
                &server.wal_scratch,
            );
            // Pair: the marker moves for exactly the entries recovery
            // takes to be worker entries (`EntryHeader.worker_related`).
            assert(wal.prepared.?.worker == (dispatches.count > 0));
            const written = wal.commit_prepared(server.state_machine.storage, &server.wal_scratch);
            // An entry without workers does not move the marker, so
            // there is nothing of it that can be refused.
            if (dispatches.count == 0) assert(written);
            return written;
        }

        /// Render: call the handler's render fn to produce HTML, then
        /// encode the response and send. Returns false (terminal stage).
        ///
        /// `render_scratch_buf` is shared across slots — safe because
        /// render completion is driven by sequential frame callbacks:
        /// only one slot writes to the buffer at a time, though many
        /// may be in `.render` pending simultaneously.
        fn commit_render(server: *Server, slot: *PipelineSlot) bool {
            assert(slot.stage == .render);
            // Per-kind dispatch fork: sidecar slots (channel acquired
            // in `dispatch_sidecar`) render via the sidecar handle_buf;
            // native slots run the in-process handler. The per-slot
            // `slot.channel` field discriminates — a build-flag-based
            // fork would misroute native dispatches in mixed binaries.
            if (slot.channel != null) return server.commit_render_sidecar(slot);
            const conn = slot.connection orelse return false;
            const sm = server.state_machine;
            const idx = server.slot_index(slot);
            const handler = &server.handlers[idx];
            const msg = slot.msg.?;

            assert(slot.pipeline_resp != null);
            assert(slot.identity != null);

            const pipeline_resp = slot.pipeline_resp.?;
            const fw = Handlers.FwCtx{
                .identity = slot.identity.?,
                .now = operation_time_s(slot),
                .random = slot.random,
            };

            const ro = Storage.ReadView.init(sm.storage);
            // Full-page path renders directly into `send_buf[header_reserve..]`
            // so encode_response can skip the body copy. SSE path uses
            // the scratch buffer because SSE framing wraps the body.
            // See `App.render_buf_for_response` for the rationale.
            const render_buf = App.render_buf_for_response(
                &conn.send_buf,
                conn.is_datastar_request,
            );
            const html = handler.handler_render(
                slot.cache.?,
                msg.operation,
                pipeline_resp.status,
                fw,
                render_buf,
                ro,
            ) orelse return false; // sidecar render in-flight

            // A Datastar page is rendered into a scratch buffer the size
            // of a connection's send buffer, which holds less once the
            // event's framing is added, and less again for each line
            // break the page holds (each line is a data line of its own,
            // `http_response.page_fits`): a page that fits the one and
            // not the other is made and cannot be sent. (A full page is
            // rendered into the send buffer behind the room for its
            // headers, and fits.) This is after the commit: when it kept
            // a write or a dispatch, they stand, and the client is told
            // so. When it kept nothing (a read, or a mutation whose
            // handle wrote nothing), nothing was changed, and the same
            // request makes the same page.
            if (!App.response_page_fits(.connection, conn.is_datastar_request, html)) {
                log.mark.warn("ref={x:0>32}: render: the page of .{s} is {d} bytes, the " ++
                    "limit is {d}{s}", .{
                    slot.reference,
                    @tagName(msg.operation),
                    html.len,
                    App.response_body_max(.connection, conn.is_datastar_request),
                    if (conn.is_datastar_request)
                        " for a Datastar request of one line (each line break takes 15 more)"
                    else
                        "",
                });
                if (slot.native_applied) assert(msg.operation.is_mutation());
                const outcome: CancelOutcome =
                    if (slot.native_applied) .saved_not_shown else .failed;
                server.cancel_slot(slot, .in_dispatch, outcome, .{ .cause = .page_too_large });
                return false;
            }

            server.encode_and_respond(slot, conn, msg, pipeline_resp, html);
            return false;
        }

        /// Encode response and send to client.
        fn encode_and_respond(
            server: *Server,
            slot: *PipelineSlot,
            conn: *Connection,
            msg: App.Message,
            pipeline_resp: PipelineResponse,
            html: []const u8,
        ) void {
            assert(slot.stage == .render);
            assert(conn.state == .ready);
            const sm = server.state_machine;
            const commit_result = App.encode_response(
                pipeline_resp.status,
                html,
                &conn.send_buf,
                conn.is_datastar_request,
                &slot.identity.?,
                pipeline_resp.session,
                sm.secret_key,
            );

            const trace_idx = server.slot_index(slot);
            server.tracer.stop(
                .{ .pipeline_stage = .{
                    .stage = .render,
                    .slot = trace_idx,
                    .op = @intFromEnum(msg.operation),
                } },
            );

            // Set keep_alive BEFORE set_response — set_response triggers
            // submit_send which may complete synchronously via send_now.
            // send_complete checks keep_alive to decide close vs recv.
            conn.keep_alive = commit_result.response.keep_alive;
            conn.set_response(commit_result.response.offset, commit_result.response.len);

            // Pair assertion: completion sites must be inside a dispatch
            // (the defer reads commit_dispatch_completed).
            assert(server.commit_dispatch_entered);
            server.commit_dispatch_completed = true;
            server.pipeline_reset(slot);
        }

        /// Null when the handle answer is accepted; otherwise what its
        /// client is told, with a warning. Nothing of a refused answer
        /// is applied. An answer that does not parse or is over a limit
        /// fails (the same answer would come again); one refused for
        /// room the server lacks now (the pending index, the large
        /// response buffers) applied nothing, and asking again can work.
        /// The answer is read by `SidecarAnswer.parse_handle_answer`.
        fn parse_combined_result_into_slot(
            server: *Server,
            slot: *PipelineSlot,
            data: []const u8,
        ) ?CancelOutcome {
            assert(slot.stage == .handle_pending);
            if (SidecarAnswer.parse_handle_answer(&slot.sidecar, data, slot.reference)) |refusal| {
                return switch (refusal) {
                    .violation => .violation,
                    .failed => .failed,
                };
            }
            if (page_refused(slot)) |refused| return refused;
            if (!Workers.dispatches_have_log(
                server,
                slot.reference,
                slot.sidecar.operation,
                slot.sidecar.handle_dispatch_count,
            )) return .no_log;
            if (!Workers.dispatches_have_room(server, slot)) return .no_room;
            // Last: every check that can refuse the answer has passed,
            // so a buffer taken here is used by the render.
            if (!server.page_buffer_reserve(slot)) return .no_room;
            return null;
        }

        /// Null when the page of a parsed answer fits the response it
        /// is for once encoded, in a large buffer if not in the
        /// connection's own (`App.response_page_fits(.large, ...)`: a
        /// Datastar page by its size as an event, a data line for each
        /// of its lines); otherwise, with a warning, a violation when
        /// the SDK refuses the same page (`answer.ts`,
        /// `handleAnswerEncode`). The SDK checks a full page's budget,
        /// not knowing whether a request is Datastar's: a Datastar page
        /// within that budget that does not fit just fails. Checked
        /// here, before `.execute_writes`, so a page that cannot be
        /// sent fails the request with none of its writes applied. A
        /// submitted operation and a cron's run have no browser and no
        /// render (the SDK renders only for a CALL with a visitor):
        /// any page from them is a violation, as a session change from
        /// them is.
        fn page_refused(slot: *const PipelineSlot) ?CancelOutcome {
            assert(slot.stage == .handle_pending);
            const html_len = slot.sidecar.html_len;
            assert(slot.sidecar.html_offset + html_len == slot.sidecar.handle_len);
            const conn = slot.connection orelse {
                assert(slot.kind == .submitted or slot.kind == .cron);
                assert(slot.stream == null);
                if (html_len == 0) return null;
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: .{s} answered a " ++
                    "page of {d} bytes, and has no browser (a submitted operation or a cron)", .{
                    slot.reference, @tagName(slot.sidecar.operation), html_len,
                });
                return .violation;
            };
            if (slot.stream != null) return stream_page_refused(slot);
            const datastar = conn.is_datastar_request;
            if (App.response_page_fits(.large, datastar, slot.sidecar.html())) return null;
            log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: the page of .{s} " ++
                "is {d} bytes, the limit is {d}{s}", .{
                slot.reference,
                @tagName(slot.sidecar.operation),
                html_len,
                App.response_body_max(.large, datastar),
                if (datastar)
                    " for a Datastar request of one line (each line break takes 15 more)"
                else
                    "",
            });
            const sdk_page_max = comptime App.response_body_max(.large, false);
            comptime assert(App.response_body_max(.large, true) < sdk_page_max);
            return if (html_len > sdk_page_max) .violation else .failed;
        }

        /// Reserve the buffer the page will be sent from: none for a page
        /// the connection's own buffer holds; a large one, taken now and
        /// held by the slot until the render, for a larger page
        /// (`response_pool.zig`). With none free the answer is refused
        /// whole, nothing of it applied, with a warning. Reserved here,
        /// before `.execute_writes`, because a page that cannot be sent
        /// must not leave its writes behind.
        fn page_buffer_reserve(server: *Server, slot: *PipelineSlot) bool {
            assert(slot.stage == .handle_pending);
            assert(slot.response_large == null);
            const conn = slot.connection orelse return true;
            // A stream's page is sent from the connection's own buffer
            // (`stream_page_refused`).
            if (slot.stream != null) return true;
            const html_len = slot.sidecar.html_len;
            const html = slot.sidecar.html();
            const datastar = conn.is_datastar_request;
            // Pair: `page_refused` refused a page that does not fit this.
            assert(html_len <= App.response_body_max(.large, datastar));
            if (constants.verify) assert(App.response_page_fits(.large, datastar, html));
            if (App.response_page_fits(.connection, datastar, html)) return true;
            slot.response_large = server.response_pool.acquire() orelse {
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: the page of .{s} " ++
                    "is {d} bytes, over a connection's {d}, and all {d} large response " ++
                    "buffers are in use", .{
                    slot.reference,
                    @tagName(slot.sidecar.operation),
                    html_len,
                    App.response_body_max(.connection, conn.is_datastar_request),
                    ResponsePool.count,
                });
                return false;
            };
            return true;
        }

        /// Read a 2-RT route+prefetch RESULT into the slot
        /// (`SidecarAnswer.parse_route_result`), and give the request
        /// its message and its sequence. Null when it is taken;
        /// otherwise what the client is told, with the slot left for
        /// the caller to cancel.
        fn parse_route_prefetch_result_into_slot(
            server: *Server,
            slot: *PipelineSlot,
            data: []const u8,
        ) ?CancelOutcome {
            assert(slot.stage == .route_prefetch_pending);

            var msg: App.Message = undefined;
            if (SidecarAnswer.parse_route_result(
                &slot.sidecar,
                data,
                &msg,
                slot.reference,
            )) |refusal| {
                return switch (refusal) {
                    .violation => .violation,
                    .failed => .failed,
                };
            }
            slot.msg = msg;
            slot.sidecar.sequence = server.sidecar_next_sequence;
            server.sidecar_next_sequence +%= 1;
            // Routed to an operation that is not live: the request is
            // answered once, as any other, and opens no stream.
            // A re-render so routed renders no page of its stream: it
            // fails, and is tried again.
            if (slot.stream != null and !App.is_live(msg.operation)) {
                log.mark.debug("stream: routed to an operation not live", .{});
                if (slot.kind == .stream) return .failed;
                server.stream_release(slot);
            }
            return null;
        }

        // =============================================================
        // Slot-based stage helpers
        //
        // What the sidecar's stages do to a *PipelineSlot. Called from
        // the commit_dispatch loop and from shm_on_frame.
        // =============================================================

        /// Find a pipeline slot whose sidecar request_id matches.
        /// Used by shm_on_frame (post-flip) to route a RESULT to its
        /// slot. Returns null if no slot is in a callback-pending stage
        /// with the given request_id.
        fn find_slot_by_request_id(server: *Server, request_id: u64) ?*PipelineSlot {
            for (server.pipeline_slots) |*slot| {
                switch (slot.stage) {
                    .handle_pending, .route_prefetch_pending => {},
                    else => continue,
                }
                if (slot.sidecar.request_id == request_id) return slot;
            }
            return null;
        }

        /// Execute parsed sidecar writes under handle_lock, append WAL,
        /// resolve worker dispatches, transition to .render. Lock is
        /// always free between dispatches (single-threaded synchronous
        /// model + commit_dispatch_entered guard); reachability audit
        /// 2026-05-09 confirmed via assert + full gate run.
        fn commit_execute_writes(server: *Server, slot: *PipelineSlot) bool {
            // Stage is only set by sidecar dispatch path, which holds a
            // channel and therefore implies sidecar_bus_wired.
            assert(server.sidecar_bus_wired);
            assert(slot.stage == .execute_writes);
            assert(server.handle_lock == null);

            const idx = server.slot_index(slot);
            // Pair: the rows these writes were computed from were read
            // with the turn held, and it has been held since.
            if (slot.sidecar.is_mutation) assert(server.mutation_turn.? == idx);
            server.handle_lock = idx;

            const sm = server.state_machine;
            log.debug(
                "shm write (slot): mutation={} write_count={d} writes_len={d} dispatches={d}",
                .{
                    slot.sidecar.is_mutation,
                    slot.sidecar.handle_write_count,
                    slot.sidecar.handle_writes_len,
                    slot.sidecar.handle_dispatch_count,
                },
            );
            if (slot.sidecar.is_mutation) sm.begin_batch();

            const wal_op_before = if (server.wal) |wal| wal.op else 0;
            if (slot_execute_sql_and_wal(server, slot)) |cause| {
                // Nothing of the request may remain, and the page the
                // handler rendered describes writes that did not happen.
                assert(slot.sidecar.is_mutation);
                if (server.wal) |wal| assert(wal.op == wal_op_before);
                if (server.wal) |wal| wal.transaction_rolled_back();
                sm.rollback_batch();
                server.handle_lock = null;
                // A submitted operation's slot is cancelled as any
                // other: what becomes of its dispatch is decided where
                // the slot is let go (`Workers.submitted_not_committed`).
                server.cancel_slot(slot, .in_dispatch, .failed, .{
                    .cause = cause,
                    // What SQLite said of the write, which, and its SQL.
                    .text = if (cause == .write_failed) sm.storage.write_failure() else "",
                });
                return false;
            }

            if (slot.sidecar.is_mutation) {
                sm.commit_batch();
                if (server.wal) |wal| wal.transaction_committed();
            }
            server.session_committed(slot, slot.sidecar.handle_session);

            // Update pending index AFTER commit — derived state must
            // not advance before the transaction is durable. In the
            // order recovery reads the entry: the dispatch it completes
            // is resolved, then the ones it carries are added.
            if (slot.sidecar.worker_completes_op != 0) {
                assert(slot.kind == .submitted);
                assert(!slot.sidecar.worker_committed);
                const completes = worker_completes(slot);
                Workers.log_off_count_completion(server, completes);
                // Entry 1 or 4 is in the log, in the transaction of the
                // operation's writes: the dispatch is resolved (I1), and
                // the slot's reset does not end it again.
                server.pending_index.resolve(completes);
                slot.sidecar.worker_committed = true;
            }
            if (slot.sidecar.handle_dispatch_count > 0) {
                // Pair: an answer that dispatches on a server with no
                // log was refused when it was parsed
                // (`dispatches_have_log`).
                assert(wal_op_before > 0);
                Workers.add_dispatches_to_pending(
                    server,
                    slot.sidecar.handle_dispatches(),
                    slot.sidecar.handle_dispatch_count,
                    wal_op_before,
                    operation_time_s(slot),
                );
            }
            server.handle_lock = null;
            // Nothing fails the operation past its commit.
            Failures.call_done(server, slot, wal_op_before);

            // Transition .execute_writes → .render.
            server.tracer.stop(.{ .pipeline_stage = .{
                .stage = .execute_writes,
                .slot = idx,
                .op = @intFromEnum(slot.sidecar.operation),
            } });
            slot.stage = .render;
            server.tracer.start(.{ .pipeline_stage = .{
                .stage = .render,
                .slot = idx,
                .op = @intFromEnum(slot.sidecar.operation),
            } });
            return true;
        }

        /// Execute SQL writes + append WAL for a slot. Standalone helper
        /// to keep commit_execute_writes under the 70-line limit.
        ///
        /// The cause when a write failed, the handler's (`.write_failed`)
        /// or the revoke's or marker's (`Wal.commit_prepared`,
        /// `.commit_failed`): no WAL entry was appended and the caller
        /// must roll the transaction back. Null when all were made.
        fn slot_execute_sql_and_wal(server: *Server, slot: *PipelineSlot) ?FailureCause {
            assert(server.handle_lock != null);
            // Pair: writes from a read operation were refused when its
            // RESULT was parsed, so these run inside a transaction.
            if (slot.sidecar.handle_write_count > 0) assert(slot.sidecar.is_mutation);
            const sm = server.state_machine;
            const use_recording = slot.sidecar.is_mutation and server.wal != null;
            // Pair: a revoke from a read was refused with the RESULT.
            const revoke = sm.revoke_cutoff(slot.sidecar.handle_session, slot.now_ms);
            if (revoke != null) assert(slot.sidecar.is_mutation);

            if (slot.sidecar.handle_write_count > 0) {
                var write_view = if (use_recording)
                    Storage.WriteView.init_recording(sm.storage, &server.wal_record_scratch)
                else
                    Storage.WriteView.init(sm.storage);
                if (!execute_parsed_writes(
                    &write_view,
                    slot.sidecar.handle_writes(),
                    slot.sidecar.handle_write_count,
                    slot.reference,
                )) return .write_failed;
                // The revocation after the handle's own writes, in its
                // transaction and before its log entry.
                if (revoke) |cutoff| {
                    if (!sm.revoke_write(cutoff, operation_time_s(slot))) return .commit_failed;
                }

                if (use_recording) {
                    const recorded = if (write_view.record_buf) |buf|
                        buf[0..write_view.record_pos]
                    else
                        "";
                    if (!slot_append_wal(server, slot, recorded, write_view.record_count, revoke))
                        return .commit_failed;
                }
                return null;
            }
            if (revoke) |cutoff| {
                if (!sm.revoke_write(cutoff, operation_time_s(slot))) return .commit_failed;
            }
            if (!slot.sidecar.is_mutation) return null;
            if (slot.sidecar.worker_completes_op != 0 or
                slot.sidecar.handle_dispatch_count > 0 or revoke != null)
            {
                if (!slot_append_wal(server, slot, "", 0, revoke)) return .commit_failed;
            }
            return null;
        }

        /// Append a WAL entry for a slot. Handles normal writes vs
        /// submitted operations (entry 1 or 4). Mirrors shm_append_wal but reads
        /// slot.sidecar.* instead of entry.*.
        ///
        /// False when the entry dispatches or completes a worker and
        /// the marker could not be moved to it: nothing was appended.
        fn slot_append_wal(
            server: *Server,
            slot: *PipelineSlot,
            recorded_writes: []const u8,
            record_count: u8,
            revoke: ?revocations.Cutoff,
        ) bool {
            assert(slot.sidecar.is_mutation);
            const wal = server.wal orelse return true;
            const sm = server.state_machine;
            // Pair: every write the parser let through was recorded,
            // none skipped for room, and the entry's body fits.
            assert(record_count == slot.sidecar.handle_write_count);
            assert(recorded_writes.len == slot.sidecar.handle_writes_len);
            // A revoke's record has room: its RESULT named the user in
            // 16 bytes the entry does not log (`wal.body_max`).
            const record_size: u32 = if (revoke == null) 0 else revocations.record_size;
            assert(recorded_writes.len + slot.sidecar.handle_dispatches_len + record_size <=
                @import("wal.zig").body_max);

            if (slot.sidecar.worker_completes_op != 0) {
                assert(slot.kind == .submitted);
                // A submitted operation's own dispatches are logged with
                // it: they are as durable as any handler's.
                wal.prepare_completion(
                    slot.sidecar.operation,
                    operation_time_s(slot),
                    recorded_writes,
                    record_count,
                    slot.sidecar.handle_dispatches(),
                    slot.sidecar.handle_dispatch_count,
                    worker_completes(slot),
                    if (slot.sidecar.worker_failure) .completion_failure else .completion,
                    revoke,
                    &server.wal_scratch,
                );
            } else {
                wal.prepare_writes(
                    slot.sidecar.operation,
                    operation_time_s(slot),
                    recorded_writes,
                    record_count,
                    slot.sidecar.handle_dispatches(),
                    slot.sidecar.handle_dispatch_count,
                    revoke,
                    &server.wal_scratch,
                );
            }
            // Pair: the marker moves for exactly the entries recovery
            // takes to be worker entries (`EntryHeader.worker_related`).
            const worker = slot.sidecar.worker_completes_op != 0 or
                slot.sidecar.handle_dispatch_count > 0;
            assert(wal.prepared.?.worker == worker);
            return wal.commit_prepared(sm.storage, &server.wal_scratch);
        }

        /// The dispatch a submitted operation's slot resolves.
        fn worker_completes(slot: *const PipelineSlot) @import("pending_dispatch.zig").DispatchId {
            assert(slot.sidecar.worker_completes_op != 0);
            return .{
                .op = slot.sidecar.worker_completes_op,
                .index = slot.sidecar.worker_completes_index,
            };
        }

        /// 2-RT: execute SQL declarations from route_prefetch result,
        /// serialize row sets, send handle_render CALL. Replaces
        /// process_route_prefetch_complete + send_handle_render_for_entry.
        /// Returns false (waits for RESULT — exits dispatch loop).
        fn commit_execute_route_prefetch(server: *Server, slot: *PipelineSlot) bool {
            // Stage is only set by sidecar dispatch path.
            assert(server.sidecar_bus_wired);
            assert(slot.stage == .execute_route_prefetch);
            assert(slot.msg != null);
            if (slot.sidecar.is_mutation) {
                const idx = server.slot_index(slot);
                if (server.mutation_turn) |holder| {
                    // Another mutation is between its rows and its
                    // writes. Stay in this stage with the slot;
                    // `resume_mutation_waiter` re-enters when the turn
                    // is free.
                    assert(holder != idx);
                    log.mark.debug(
                        "mutation turn: slot waits, slot={d} holder={d}",
                        .{ idx, holder },
                    );
                    return false;
                }
                server.mutation_turn = idx;
            }
            // Checked whole when the RESULT was read
            // (`declarations_check`): trusted here.
            const data = slot.sidecar.declarations_buf[0..slot.sidecar.declarations_len];
            assert(data.len >= 2); // The query count and the key count.
            const query_count = data[0];
            assert(query_count <= @import("protocol.zig").queries_max);

            var rows_buf: [HandleRender.rows_max]u8 = undefined;
            var rows_pos: usize = 0;
            var pos: usize = 1;
            const operation = slot.msg.?.operation;
            server.slot_reads_begin(slot);
            for (0..query_count) |_| {
                if (!server.execute_prefetch_query(
                    slot.reference,
                    operation,
                    data,
                    &pos,
                    &rows_buf,
                    &rows_pos,
                )) {
                    // The handler is not called with rows that
                    // are not its queries' answers.
                    server.cancel_slot(slot, .in_dispatch, .failed, .{ .cause = .query_failed });
                    return false;
                }
            }
            server.slot_reads_end(slot);
            assert(data[pos] == query_count); // The key count.
            return server.send_handle_render_for_slot(
                slot,
                rows_buf[0..rows_pos],
                query_count,
            );
        }

        /// Send handle_render CALL for a slot whose route+prefetch
        /// completed. Bumps request_id, sends, transitions to
        /// .handle_pending. On send failure: answer the failure page
        /// (nothing applied) and reset the slot. Returns false in both cases — terminal
        /// or awaiting callback, the dispatch loop exits either way.
        fn send_handle_render_for_slot(
            server: *Server,
            slot: *PipelineSlot,
            rows_data: []const u8,
            row_set_count: u8,
        ) bool {
            const msg = slot.msg.?;
            assert(msg.operation != .root);
            const body = msg.body[0..slot.sidecar.body_len];
            assert(!slot.sidecar.route_requested);

            // No route section: the first CALL ran the handler's
            // `route`, and msg.id and body are its results.
            const sd = @import("sidecar_dispatch.zig");
            var args_buf: [HandleRender.args_max]u8 = undefined;
            const pos = HandleRender.build_args(&args_buf, &.{
                .context = operation_context(slot),
                .operation = @intFromEnum(msg.operation),
                .id = msg.id,
                .route = null,
                .body = body,
                .rows_data = rows_data,
                .row_set_count = row_set_count,
            });

            const request_id = server.sidecar_next_request_id;
            server.sidecar_next_request_id +%= 1;
            const slot_idx = server.slot_index(slot);

            if (!server.shm_bus.ready) {
                server.cancel_slot(slot, .in_dispatch, .nothing_applied, .{
                    .cause = .send_failed,
                });
                return false;
            }
            const bus = &server.shm_bus;
            // The first CALL's frames, before this one is written over
            // them. The send below fails only when the bus is not ready,
            // checked above; were it to fail, its failure record would
            // hold the first CALL again.
            Failures.call_done(server, slot, null);
            if (!sd.send_call(
                @TypeOf(bus.*),
                bus,
                slot_idx,
                slot.channel.?.process,
                "handle_render",
                args_buf[0..pos],
                request_id,
            )) {
                server.cancel_slot(slot, .in_dispatch, .nothing_applied, .{
                    .cause = .send_failed,
                });
                return false;
            }
            slot.sidecar.request_id = request_id;
            Failures.call_sent(slot, .handle_pending);
            // The clock restarts with this CALL: time spent on the
            // route round trip or waiting for the mutation turn was not
            // this sidecar's.
            slot.pending_since = server.tick_count;
            // Transition .execute_route_prefetch → .handle_pending.
            server.tracer.stop(.{ .pipeline_stage = .{
                .stage = .execute_route_prefetch,
                .slot = slot_idx,
                .op = @intFromEnum(slot.sidecar.operation),
            } });
            slot.stage = .handle_pending;
            server.tracer.start(.{ .pipeline_stage = .{
                .stage = .handle_pending,
                .slot = slot_idx,
                .op = @intFromEnum(slot.sidecar.operation),
            } });
            return false;
        }

        /// Caller's dispatch context for `cancel_slot`.
        /// Per TB-audit Finding 4: caller passes the context as an
        /// explicit enum so the function can pair-assert against
        /// `commit_dispatch_entered` instead of reading it as a
        /// runtime fork. Type-system documents the contract.
        const CancelContext = enum {
            in_dispatch,
            out_of_dispatch,
            /// Out of a dispatch, one of several slots cancelled
            /// together: nothing waiting is woken until every one of
            /// them is reset, and the caller wakes it
            /// (`sidecar_on_close`).
            out_of_dispatch_caller_drains,
        };

        /// Count a slot the server gave up on, once, by what it was and
        /// how it ended (`trace_event.zig`: why `unmapped` is not
        /// counted). A request counts whether or not its client is
        /// still there to be answered: it ended in this outcome.
        fn failure_count(server: *Server, slot: *const PipelineSlot, outcome: CancelOutcome) void {
            assert(slot.stage != .idle);
            switch (slot.kind) {
                .request => {
                    if (outcome == .unmapped) return;
                    server.tracer.count(.{ .requests_by_failure = .{ .outcome = outcome } }, 1);
                },
                .submitted => {
                    assert(outcome != .unmapped);
                    assert(outcome != .saved_not_shown);
                    server.tracer.count(.{ .submitted_by_failure = .{ .outcome = outcome } }, 1);
                },
                .cron => {
                    assert(outcome != .unmapped);
                    assert(outcome != .saved_not_shown);
                    server.tracer.count(.{ .cron_runs_by_failure = .{ .outcome = outcome } }, 1);
                },
                // Counted as a re-render that failed, where its render
                // ends (`stream_release`): unless its stream ended.
                .stream => {},
                .none => unreachable,
            }
        }

        /// What a cancelled slot of a cron ends, before the reset: the
        /// cron's run. A submitted operation's dispatch is decided at
        /// the reset itself (`pipeline_reset`), whatever let it go. A
        /// request's slot has neither.
        fn cancel_slot_work_end(
            server: *Server,
            slot: *PipelineSlot,
            outcome: CancelOutcome,
        ) void {
            assert(slot.stage != .idle);
            if (slot.kind == .submitted) assert(!slot.sidecar.worker_committed);
            if (slot.kind == .cron) Workers.cron_run_end(server, slot, switch (outcome) {
                // Not the cron's doing: the server lacks a place for
                // its workers, a buffer, or a log to record its workers
                // in. A failure would back it off and count against it.
                .no_room, .no_log => .no_room,
                .nothing_applied, .failed, .violation => .failed,
                // A cron has no route to decline and no page to show.
                .unmapped, .saved_not_shown => unreachable,
            });
        }

        /// Give up on a slot's request: answer the client, release the
        /// slot's mutation turn if it has it, reset the slot. The caller
        /// declares whether it's calling from inside `commit_dispatch`
        /// (where the re-entrancy guard is set) or from a callback after
        /// dispatch returned; the declared context is asserted against
        /// `commit_dispatch_entered`, which catches a future wrong
        /// caller.
        fn cancel_slot(
            server: *Server,
            slot: *PipelineSlot,
            ctx: CancelContext,
            outcome: CancelOutcome,
            failure: ?Failures.Failure,
        ) void {
            // Pair-assert: caller's declared context must match the
            // actual dispatch state. If a future caller picks the
            // wrong enum variant, this fires loudly at the call site
            // rather than silently corrupting `commit_dispatch_completed`.
            switch (ctx) {
                .in_dispatch => assert(server.commit_dispatch_entered),
                .out_of_dispatch,
                .out_of_dispatch_caller_drains,
                => assert(!server.commit_dispatch_entered),
            }
            // Mirror TB's commit_dispatch_cancel (vsr/replica.zig:4550):
            // an idle slot has no work to cancel, so a call here is
            // either a double-cancel or a logic error in the caller.
            assert(slot.stage != .idle);
            // Taken before the reset clears it. Only a RESULT, read out
            // of a dispatch, is a violation.
            const violated: ?u8 =
                if (outcome == .violation) server.channel_index(slot.channel.?) else null;
            if (violated != null) {
                assert(ctx == .out_of_dispatch);
                log.mark.warn("ref={x:0>32}: sidecar: protocol violation by .{s}: closing the " ++
                    "connection of its process", .{
                    slot.reference,
                    @tagName(slot.sidecar.operation),
                });
            }
            // The line and the record, while the slot and its frames are
            // as the failure left them.
            Failures.slot_failed(server, slot, outcome, failure);
            server.failure_count(slot, outcome);
            server.cancel_slot_work_end(slot, outcome);
            // A stream's render the sidecar answered, and the answer
            // failed or was refused; nothing applied is a render it never
            // answered (its process gone, its CALL not sent).
            if (slot.stream != null) slot.stream_answered = outcome != .nothing_applied;
            if (slot.connection) |conn| {
                if (conn.state == .ready) {
                    switch (outcome) {
                        .unmapped => {
                            conn.keep_alive = false;
                            const resp = unmapped_response(conn);
                            conn.set_response(resp.offset, resp.len);
                        },
                        // A stream's request is told to ask again
                        // (`request_failure_respond`).
                        .nothing_applied, .no_room => server.request_failure_respond(
                            conn,
                            .nothing_applied,
                            .none,
                            slot.reference,
                        ),
                        .failed, .violation, .no_log => server.request_failure_respond(
                            conn,
                            .failed,
                            .none,
                            slot.reference,
                        ),
                        // The writes committed, and the session change
                        // with them: the cookie says so. Only a native
                        // handle's (`commit_render`), and a live
                        // operation's handle is never native.
                        .saved_not_shown => {
                            assert(slot.stream == null);
                            server.request_failure_respond(
                                conn,
                                .saved_not_shown,
                                slot_session(slot),
                                slot.reference,
                            );
                        },
                    }
                }
            }
            // Cancel any open tracer spans for this slot.
            server.tracer.cancel_slot(server.slot_index(slot));
            server.pipeline_reset(slot);
            // Before the drain: no waiting request is given to it.
            if (violated) |index| server.terminate_sidecar_connection(index);
            switch (ctx) {
                .in_dispatch => server.commit_dispatch_completed = true,
                .out_of_dispatch => server.drain_suspended_after_dispatch(),
                .out_of_dispatch_caller_drains => {},
            }
        }

        /// Sidecar render arm: write response from slot.sidecar.* into
        /// conn.send_buf. Replaces encode_shm_response. Per A/A/A audit
        /// Q3: html lives at slot.sidecar.html() (slice into stable
        /// handle_buf); pass directly to App.encode_response with no
        /// intermediate render_buf. Per Q2: read status/session_action/
        /// user_id from slot.sidecar/slot.msg directly — no
        /// PipelineResponse materialization.
        fn commit_render_sidecar(server: *Server, slot: *PipelineSlot) bool {
            // Reachability: `commit_render` routes here only when
            // `slot.channel != null`, which implies sidecar_bus_wired.
            assert(server.sidecar_bus_wired);
            assert(slot.channel != null);
            assert(slot.stage == .render);

            const conn_opt = slot.connection;
            if (conn_opt == null) {
                // A submitted operation or a cron's run: no client. Its
                // page is not sent (nothing was reserved), and its
                // status and session action go nowhere but the log.
                assert(slot.kind == .submitted or slot.kind == .cron);
                // Pair: its writes committed and resolved its dispatch
                // (`commit_execute_writes`).
                if (slot.kind == .submitted) assert(slot.sidecar.worker_committed);
                assert(slot.response_large == null);
                if (slot.kind == .cron) Workers.cron_run_end(server, slot, .applied);
                // Cancel any open spans for this slot before reset
                // (the .render start emitted in commit_execute_writes
                // would otherwise leak).
                server.tracer.cancel_slot(server.slot_index(slot));
                assert(server.commit_dispatch_entered);
                server.commit_dispatch_completed = true;
                server.pipeline_reset(slot);
                return false;
            }
            const conn = conn_opt.?;
            if (slot.kind == .stream) return server.stream_rerender_end(slot, conn);
            assert(slot.kind == .request);
            if (slot.stream != null) return server.stream_first_render_end(slot, conn);
            const sm = server.state_machine;
            const msg = slot.msg.?;
            const html = slot.sidecar.html();
            // Pair: `page_buffer_reserve` took a large buffer for a page
            // over the connection's own, and refused one over that.
            const buffer = slot.response_large;
            const buffer_kind: App.ResponseBuffer = if (buffer == null) .connection else .large;
            assert(html.len <= App.response_body_max(buffer_kind, conn.is_datastar_request));
            if (constants.verify) {
                assert(App.response_page_fits(buffer_kind, conn.is_datastar_request, html));
            }
            const send_buf: []u8 = if (buffer) |large| large else &conn.send_buf;

            const commit_result = App.encode_response(
                slot.sidecar.handle_status,
                html,
                send_buf,
                conn.is_datastar_request,
                &slot.identity.?,
                slot.sidecar.handle_session,
                sm.secret_key,
            );

            const trace_idx = server.slot_index(slot);
            server.tracer.stop(.{ .pipeline_stage = .{
                .stage = .render,
                .slot = trace_idx,
                .op = @intFromEnum(msg.operation),
            } });

            conn.keep_alive = commit_result.response.keep_alive;
            const response = commit_result.response;
            if (buffer) |large| {
                // The hand-over: the slot lets go, the connection holds
                // it until its send ends.
                slot.response_large = null;
                conn.set_response_large(large, response.offset, response.len);
            } else {
                conn.set_response(response.offset, response.len);
            }

            assert(server.commit_dispatch_entered);
            server.commit_dispatch_completed = true;
            server.pipeline_reset(slot);
            return false;
        }

        /// Reset the pipeline to idle. Called on completion, busy, or failure.
        /// NOTE: callers are responsible for stopping/cancelling their own
        /// tracer spans before calling pipeline_reset. The .busy branch
        /// cancels .prefetch, the .render stage stops .execute, etc.
        pub fn pipeline_reset(server: *Server, slot: *PipelineSlot) void {
            // A slot holding the write lock can't be externally reset —
            // .handle is synchronous, completes within the tick. If this
            // fires, the event loop model changed and the lock would leak.
            //
            // Usually called from within commit_dispatch (via
            // encode_and_respond → pipeline_reset) with the server-level
            // `commit_dispatch_entered` guard (Decision A) held. Also
            // called from `on_connection_close` for slots whose connection
            // died mid-flight, where no dispatch is in progress.
            const idx = server.slot_index(slot);
            // Lock is always free at reset time (acquire/release are
            // bracketed within commit_handle / commit_execute_writes).
            assert(server.handle_lock == null);
            // The one place the turn is given back, but for a dropped
            // guess (`shm_on_rerouted`): written or abandoned, this
            // slot's mutation is over. Whoever reset the slot wakes
            // the next (`drain_suspended_after_dispatch`, or `tick`).
            if (server.mutation_turn == idx) server.mutation_turn = null;
            // Pair with `cron_run_end`: a cron's run is reported ended
            // to the schedule before its slot is let go.
            if (slot.kind == .cron) {
                assert(server.cron_schedule.running != slot.cron_index.?);
            }
            // A CALL still out for this request is withdrawn: nobody
            // waits for its RESULT, and the next sidecar process must
            // not find it and run it.
            if (server.sidecar_bus_wired) server.shm_bus.release(idx);
            // A submitted operation that ends here without having
            // committed, whatever let it go (a refused answer, a failed
            // query or write, its sidecar's close or time limit, no
            // log): its dispatch is decided once, here.
            if (slot.sidecar.worker_completes_op != 0) {
                assert(slot.kind == .submitted);
                if (!slot.sidecar.worker_committed) Workers.submitted_not_committed(server, slot);
            }
            server.handlers[idx].reset_handler_state();
            // A request that ends before its render (refused, failed,
            // cancelled, its connection or sidecar closed) gives back
            // the buffer its page was to be sent from.
            if (slot.response_large) |buffer| {
                assert(slot.connection != null);
                slot.response_large = null;
                server.response_pool.release(buffer);
            }
            // A stream's render that ends here ended without a page
            // (failed, cancelled, its sidecar gone, its connection
            // closed): `stream_release` says what that does.
            if (slot.stream != null) server.stream_release(slot);
            // slot.reset() clears slot.channel, which ends the slot's
            // binding to its sidecar — see `ready_channel` and
            // `SidecarChannel`'s design-journey doc.
            slot.reset();
            // Post: the slot is idle and available to acquire_idle_slot.
            assert(slot.stage == .idle);
            assert(slot.channel == null);
            assert(slot.reference == 0);
            // Eager suspended-drain runs from `commit_dispatch`'s
            // defer (per Decision A — server-level guard cleared
            // there).
        }

        // =============================================================
        // Sidecar bus callbacks. The callbacks themselves are always
        // compiled, but they're only invoked once `wire_sidecar` runs
        // (i.e. once `sidecar_bus_wired` is true).
        //
        // The bus delivers frames via on_frame_fn. The server processes
        // them through the sidecar client, then resumes the pipeline
        // if the CALL completed.
        //
        // Callback chain:
        //   bus.on_frame → sidecar_on_frame → client.on_frame
        //     → if .complete → commit_dispatch (resume pipeline)
        // =============================================================

        /// Called by the sidecar bus when a frame is received.
        /// Two modes:
        /// - Before handshake: expects READY frame. Validates version
        ///   and operation registry.
        ///   Marks connection ready.
        /// - After handshake: routes to connection's paired handler.
        pub fn sidecar_on_frame(ctx: *anyopaque, connection_index: u8, frame: []const u8) void {
            assert(connection_index < sidecar_connections_max);
            assert(frame.len > 0);
            const server: *Server = @ptrCast(@alignCast(ctx));
            // Reachability: bus callback. Bus was init_pool'd by
            // wire_sidecar, which sets the flag.
            assert(server.sidecar_bus_wired);

            const channel = &server.sidecar_channels[connection_index];
            if (!channel.ready) {
                server.sidecar_on_ready_frame(connection_index, frame);
                return;
            }
            // A worker process says one thing on its socket, its READY:
            // its runs' frames are in the worker region, read by
            // `poll_completions`. Anything after is a violation, and
            // never reaches the request pipeline, which would take it
            // for a request process's RESULT.
            if (channel.role == .worker) {
                log.mark.warn("sidecar: worker process 0x{x} on slot {d} sent a frame of " ++
                    "{d} bytes on its socket after READY: a violation. Its connection is " ++
                    "ended", .{ channel.process, connection_index, frame.len });
                server.terminate_sidecar_connection(connection_index);
                return;
            }
            assert(channel.role == .requests);

            // SHM dispatch — route frame via slot-based on_frame.
            shm_on_frame(@ptrCast(server), connection_index, frame);
        }

        /// READY handshake for one connection. Each connection validates
        /// independently. Every refusal is an operating error (a sidecar
        /// that does not belong to this binary), so it is handled: the
        /// channel stays not ready, the connection is terminated, and
        /// requests get the failure page (nothing applied) until a
        /// matching sidecar pairs.
        fn sidecar_on_ready_frame(server: *Server, connection_index: u8, frame: []const u8) void {
            assert(connection_index < sidecar_connections_max);
            assert(!server.sidecar_channels[connection_index].ready);
            const protocol = @import("protocol.zig");

            const ready = protocol.parse_ready_frame(frame) orelse {
                log.warn(
                    "sidecar: invalid READY frame on slot {d}, terminating",
                    .{connection_index},
                );
                server.sidecar_bus.terminate_connection(connection_index);
                return;
            };
            if (ready.version != protocol.protocol_version) {
                log.mark.warn("sidecar: version mismatch: expected {d}, got {d}", .{
                    protocol.protocol_version, ready.version,
                });
                server.sidecar_bus.terminate_connection(connection_index);
                return;
            }
            if (server.sidecar_ready_refused(connection_index, ready)) {
                server.sidecar_bus.terminate_connection(connection_index);
                return;
            }
            server.sidecar_channels[connection_index] = .{
                .ready = true,
                .process = ready.process,
                .handlers_fingerprint = ready.handlers_fingerprint,
                .role = ready.role,
                // A worker process has one (`sidecar_worker_unkillable`).
                .worker_pid = switch (ready.role) {
                    .requests => 0,
                    .worker => server.sidecar_bus.connections[connection_index].peer_pid.?,
                },
            };
            assert(server.sidecar_channels[connection_index].ready);
            // A worker process is idle until given a run: it holds no
            // entry from a process that had its id before (ids are
            // distinct among the ready, and a close frees its entries).
            if (ready.role == .worker) assert(server.worker_dispatch.idle(ready.process));
            log.info("sidecar: slot {d} ready (role={s}, version={d}, registry=0x{x:0>8}, " ++
                "process=0x{x}, build={x:0>32}, handlers={x:0>32})", .{
                connection_index,
                @tagName(ready.role),
                ready.version,
                ready.registry_checksum,
                ready.process,
                ready.build_digest,
                ready.handlers_fingerprint,
            });
        }

        /// Whether a READY of this protocol version is refused, having said why
        /// in the log: another registry, another build, a process id that is
        /// none or taken, a worker process the server could not kill, or one
        /// more process than its role may have.
        fn sidecar_ready_refused(
            server: *const Server,
            connection_index: u8,
            ready: @import("protocol.zig").ReadyPayload,
        ) bool {
            const protocol = @import("protocol.zig");
            assert(connection_index < sidecar_connections_max);
            assert(!server.sidecar_channels[connection_index].ready);
            assert(ready.version == protocol.protocol_version);
            // Derived from the compiled-in enum: there is no second list
            // of operations that could disagree with the one dispatched on.
            const registry_checksum_expected = comptime protocol.registry_checksum(App.Operation);

            // Operations cross the wire as numbers. A sidecar numbered
            // from another registry would have every one misread, so it
            // must never be marked ready. Warn, not err: the server keeps
            // running and recovers as soon as a matching sidecar pairs.
            if (ready.registry_checksum != registry_checksum_expected) {
                log.mark.warn("sidecar: operation registry mismatch on slot {d}: " ++
                    "this binary was built with registry checksum 0x{x:0>8}, " ++
                    "the sidecar with 0x{x:0>8}. Refusing to pair; requests " ++
                    "are answered that nothing was applied. Rebuild the project " ++
                    "against this binary.", .{
                    connection_index,
                    registry_checksum_expected,
                    ready.registry_checksum,
                });
                return true;
            }
            // The same operations, another build: the routes, the queries the
            // server runs itself, the prefetch names or the functions bound may
            // differ, and nothing later would say so.
            if (ready.build_digest != App.build_digest) {
                log.mark.warn("sidecar: build mismatch on slot {d}: this server is of " ++
                    "build {x:0>32}, the sidecar's generated table of build {x:0>32}. " ++
                    "Refusing to pair; requests are answered that nothing was " ++
                    "applied. Build the project again (tiger-web build) and start " ++
                    "the server it builds.", .{
                    connection_index,
                    App.build_digest,
                    ready.build_digest,
                });
                return true;
            }
            // The id is how the server tells its sidecar processes
            // apart. One that is no id, or another's, would have two
            // processes answer to one name.
            if (!server.sidecar_process_distinct(ready.process)) {
                log.mark.warn("sidecar: slot {d} gave the process id 0x{x}, which is none " ++
                    "or another sidecar's. Refusing to pair", .{
                    connection_index,
                    ready.process,
                });
                return true;
            }
            if (ready.role == .worker and server.sidecar_worker_unkillable(connection_index)) {
                return true;
            }
            // Each role has its own connections: a process past its
            // role's most would take one the other role is owed.
            const role_max: u8 = switch (ready.role) {
                .requests => App.sidecar_count,
                .worker => constants.worker_processes_max,
            };
            if (server.sidecar_role_ready_count(ready.role) >= role_max) {
                log.mark.warn("sidecar: slot {d}: a {s} process, and {d} are ready already, " ++
                    "the most. Refusing to pair", .{
                    connection_index,
                    @tagName(ready.role),
                    role_max,
                });
                return true;
            }
            return false;
        }

        /// Whether the worker process on `connection_index` is one the
        /// server could not kill, having said so in the log. A run past
        /// its deadline is stopped by killing its process, named by the
        /// pid the kernel gave for its connection. A worker process with
        /// none could not be stopped, and the close of its connection
        /// (all the server could do) would free its run's slot while its
        /// function may still run (`Workers.workers_of_ended_process`).
        fn sidecar_worker_unkillable(server: *const Server, connection_index: u8) bool {
            assert(connection_index < sidecar_connections_max);
            if (server.sidecar_bus.connections[connection_index].peer_pid != null) return false;
            log.mark.warn("sidecar: slot {d}: a worker process, and the kernel gave no " ++
                "process for its connection: one the server could not kill if a run of it " ++
                "did not stop. Refusing to pair", .{connection_index});
            return true;
        }

        /// How many ready processes have `role`.
        fn sidecar_role_ready_count(
            server: *const Server,
            role: @FieldType(SidecarChannel, "role"),
        ) u8 {
            var count: u8 = 0;
            for (&server.sidecar_channels) |*channel| {
                if (channel.ready and channel.role == role) count += 1;
            }
            assert(count <= sidecar_connections_max);
            return count;
        }

        fn sidecar_process_distinct(server: *const Server, process: u64) bool {
            if (process == 0) return false;
            for (&server.sidecar_channels) |*channel| {
                if (channel.process == process) return false;
            }
            return true;
        }

        /// Called when the sidecar bus connection closes.
        ///
        /// Every request waiting on the sidecar is answered with the
        /// failure page, nothing applied: none of them has committed.
        /// The stages that write and render (`.execute_writes`,
        /// `.render`) begin and end in one dispatch, so no request is
        /// between its commit and its page when a connection closes.
        ///
        /// Ordering guarantee: write_pending entries have NOT committed
        /// when this fires. Proof: execute_shm_writes runs in tick()
        /// via process_shm_completions(). This callback fires from the
        /// Unix socket recv_callback during io.run_for_ns(), which runs
        /// AFTER tick() returns (see tick_all in sim, main loop in prod).
        /// No re-entrancy: message_bus.terminate() defers the actual
        /// close callback via terminate_join(), so nested callbacks from
        /// poll_shm → on_frame can't trigger sidecar_on_close mid-tick.
        pub fn sidecar_on_close(
            ctx: *anyopaque,
            connection_index: u8,
            reason: SidecarBus.Connection.CloseReason,
        ) void {
            const server: *Server = @ptrCast(@alignCast(ctx));
            // Reachability: bus callback — bus was init_pool'd by
            // wire_sidecar, which sets the flag.
            assert(server.sidecar_bus_wired);
            assert(connection_index < sidecar_connections_max);
            log.info(
                "sidecar: connection {d} disconnected (reason={s})",
                .{ connection_index, @tagName(reason) },
            );

            const process_ended = server.sidecar_channels[connection_index].process;
            const role_ended = server.sidecar_channels[connection_index].role;
            // A worker process's kill is asked before the reset below
            // forgets its pid, and before its run's entry is freed.
            if (process_ended != 0 and role_ended == .worker) {
                server.sidecar_worker_closed(connection_index);
            }
            // Not ready, no process; its fingerprint kept until the
            // slots below are recorded, as answered by that code.
            const handlers_fingerprint = server.sidecar_channels[connection_index]
                .handlers_fingerprint;
            server.sidecar_channels[connection_index] = .{
                .handlers_fingerprint = handlers_fingerprint,
            };
            defer server.sidecar_channels[connection_index].handlers_fingerprint = 0;
            // A connection that closed before READY had no work.
            if (process_ended != 0) Workers.workers_of_ended_process(server, process_ended);

            // Every request whose next step is a CALL to the process
            // that ended is answered that nothing was applied. Between
            // dispatches a slot on
            // a channel waits for that process's RESULT
            // (`.route_prefetch_pending`, `.handle_pending`) or, a
            // mutation on two round trips with its queries declared,
            // for the mutation turn (`.execute_route_prefetch`). The
            // other stages end in the dispatch that began them.
            //
            // Nothing waiting is woken until all of them are reset:
            // cancelling the mutation in flight gives the turn back,
            // and a slot woken then would send its CALL to the process
            // that ended.
            const closing_channel = &server.sidecar_channels[connection_index];
            var cancelled: u32 = 0;
            for (server.pipeline_slots) |*slot| {
                if (slot.channel != closing_channel) continue;
                switch (slot.stage) {
                    .idle => continue,
                    .handle_pending,
                    .route_prefetch_pending,
                    => {},
                    .execute_route_prefetch => {
                        assert(slot.sidecar.is_mutation);
                        assert(server.mutation_turn != server.slot_index(slot));
                    },
                    .route,
                    .prefetch,
                    .handle,
                    .execute_writes,
                    .render,
                    => unreachable,
                }
                server.cancel_slot(slot, .out_of_dispatch_caller_drains, .nothing_applied, .{
                    .cause = if (slot.time_limit_passed) .time_limit else .sidecar_closed,
                });
                cancelled += 1;
            }
            // A worker process holds no pipeline slot (`ready_channel`).
            if (role_ended == .worker) assert(cancelled == 0);
            // As many drains as slots freed, as when each cancel
            // drained for itself.
            for (0..cancelled) |_| server.drain_suspended_after_dispatch();
        }

        /// The connection of the worker process on `connection_index`
        /// has closed, and the close is about to free the entry of the
        /// run out to it (`Workers.workers_of_ended_process`). Freed is
        /// right only for a process that is gone: one whose function
        /// still runs would read and write the slot the entry gives to
        /// another run (I7, I8). The server asked its kill if it ended
        /// the connection itself (`terminate_sidecar_connection`). Any
        /// other close asks it here: one the bus made on its own (a
        /// frame it could not read: `crc_error`, `oversized`,
        /// `buffer_full`), a socket error, or the end of the socket,
        /// which the SDK closes only as it exits, but which proves
        /// nothing of a process that stays (another process holding
        /// its socket, a function that closed it). The kill is taken
        /// before the server runs again (main.zig), and no run is sent
        /// until it is (`Workers.dispatch_pending_workers`).
        fn sidecar_worker_closed(server: *Server, connection_index: u8) void {
            assert(server.sidecar_bus.connections[connection_index].state == .closed);
            const channel = &server.sidecar_channels[connection_index];
            assert(channel.role == .worker);
            assert(channel.process != 0);
            // Pair: READY pairs a worker process only with a pid
            // (`sidecar_worker_unkillable`), kept on its channel.
            assert(channel.worker_pid > 0);
            if (channel.kill_asked) {
                // Pair: the server gave up on it, and it is not ready.
                assert(!channel.ready);
                return;
            }
            log.mark.info("sidecar: worker process 0x{x} on slot {d}: its connection " ++
                "closed with no word of the server's: it is killed, so that nothing of " ++
                "its run runs on", .{ channel.process, connection_index });
            server.sidecar_kill_record(connection_index, channel.worker_pid);
        }

        /// Record the kill of the process on `connection_index`, named
        /// by `pid`, for whoever runs the server to take
        /// (`sidecar_kill_take`). Once per connection (`kill_asked`).
        fn sidecar_kill_record(server: *Server, connection_index: u8, pid: std.posix.pid_t) void {
            assert(connection_index < sidecar_connections_max);
            assert(pid > 0);
            const channel = &server.sidecar_channels[connection_index];
            assert(!channel.kill_asked);
            // Pair with `tick`: a kill of the connection that held this
            // index before was taken before the index was accepted again.
            assert(server.sidecar_kills[connection_index] == null);
            server.sidecar_kills[connection_index] = pid;
            channel.kill_asked = true;
        }

        /// Whether a kill asked waits to be taken (`sidecar_kill_take`).
        pub fn sidecar_kill_waits(server: *const Server) bool {
            for (server.sidecar_kills) |kill| {
                if (kill != null) return true;
            }
            return false;
        }

        /// Give up on a live sidecar for cause (a response timeout, a
        /// protocol violation): its process is to be killed, and its
        /// connection is terminated. Not ready from now on, so no new
        /// work is given to a process that is going; on_close fires (at
        /// once or later) and recovers any slots holding the channel.
        ///
        /// The kill is asked for before the close. A healthy sidecar
        /// would exit on the close alone; one stuck in a synchronous
        /// loop never sees it.
        ///
        /// A READY refused does not come here: that sidecar is healthy
        /// and exits when its socket closes.
        fn terminate_sidecar_connection(server: *Server, connection_idx: u8) void {
            assert(server.sidecar_bus_wired);
            assert(connection_idx < sidecar_connections_max);
            const connection = &server.sidecar_bus.connections[connection_idx];
            const channel = &server.sidecar_channels[connection_idx];
            // Asked once for a connection. One the bus is terminating on
            // its own (a frame it could not read) is asked here too: it
            // still has its pid, which it forgets as it closes.
            if (!channel.kill_asked) {
                if (connection.peer_pid) |pid| {
                    assert(connection.state != .closed);
                    // Pair: kept from READY (`SidecarChannel.worker_pid`).
                    if (channel.role == .worker and channel.process != 0) {
                        assert(channel.worker_pid == pid);
                    }
                    server.sidecar_kill_record(connection_idx, pid);
                } else if (connection.state == .connected) {
                    // Pair: a worker process is paired only with a pid
                    // (`sidecar_ready_refused`): its close frees its
                    // run's slot, which is right only for one killed.
                    assert(!(channel.ready and channel.role == .worker));
                    log.mark.warn("sidecar: connection {d} is given up on; the kernel gave " ++
                        "no process for it, so none is killed", .{connection_idx});
                }
            }
            channel.ready = false;
            server.sidecar_bus.terminate_connection(connection_idx);
        }

        /// The worker process `process` did not stop its run within the
        /// grace (`Workers.check_worker_deadlines`): it is killed, and
        /// its connection terminated, so that its close frees the run's
        /// entry (`Workers.workers_of_ended_process`). Asked once for a
        /// process (I9): its entry is marked (`stop_overdue`), and a
        /// connection's kill is asked once (`SidecarChannel.kill_asked`),
        /// its close asking none after this.
        pub fn sidecar_kill_ask(server: *Server, process: u64) void {
            assert(server.sidecar_bus_wired);
            assert(process != 0);
            for (&server.sidecar_channels, 0..) |*channel, index| {
                if (channel.process != process) continue;
                // Pair: a close resets the channel and frees the
                // process's entries, so the one that is stopping names
                // a process still connected and ready.
                assert(channel.ready);
                assert(channel.role == .worker);
                server.terminate_sidecar_connection(@intCast(index));
                assert(!channel.ready);
                return;
            }
            unreachable;
        }

        /// The worker process `process` is given no other run: its
        /// last did not end cleanly (it threw, its answer broke the
        /// protocol, or the server ended it: a deadline, a query past
        /// the most), and timers, promises or module state it left
        /// behind could reach into the next. Its connection is ended
        /// and its kill asked, as for one given up on
        /// (`terminate_sidecar_connection`); whoever started it starts
        /// a fresh one (the supervisor: `supervisor.zig`). One already
        /// being given up on is going already. Called once its entry is
        /// released, so it is idle: nothing of a run is lost with it.
        pub fn worker_process_replace(server: *Server, process: u64) void {
            assert(server.sidecar_bus_wired);
            assert(process != 0);
            assert(server.worker_dispatch.idle(process));
            for (&server.sidecar_channels, 0..) |*channel, index| {
                if (channel.process != process) continue;
                // Pair: a close resets the channel, and comes between
                // polls (`sidecar_on_close`), while the entry of this
                // process was released in the poll that took it.
                assert(channel.role == .worker);
                if (channel.ready) {
                    log.mark.info("sidecar: worker process 0x{x}: its run did not end " ++
                        "cleanly: it is replaced before it runs another", .{process});
                    server.terminate_sidecar_connection(@intCast(index));
                }
                assert(!channel.ready);
                return;
            }
            unreachable;
        }

        /// A sidecar process to kill, taken off the record; null when
        /// none is left. The caller kills it (main.zig): the server
        /// sends no worker run until every kill is taken
        /// (`Workers.dispatch_pending_workers`), and `tick` asserts that
        /// all were taken before it runs again.
        pub fn sidecar_kill_take(server: *Server) ?std.posix.pid_t {
            for (&server.sidecar_kills) |*kill| {
                const pid = kill.* orelse continue;
                assert(pid > 0);
                kill.* = null;
                return pid;
            }
            return null;
        }

        /// Sidecar response timeout — give up on the process if the SHM
        /// dispatch has been pending for too long. A stuck handler
        /// (infinite loop, deadlocked await, long GC) blocks the
        /// pipeline. Its process is killed and its connection closed
        /// (`terminate_sidecar_connection`); on_close gives the failure
        /// page, nothing applied.
        /// The connection closed is the one of the process the CALL was
        /// given to: a process that answers is not cut off for one that
        /// does not.
        fn timeout_sidecar_response(server: *Server) void {
            if (!server.sidecar_any_ready()) return;
            comptime assert(sidecar_response_timeout_ticks > 0);

            for (server.pipeline_slots) |*slot| {
                const pending = slot.stage == .handle_pending or
                    slot.stage == .route_prefetch_pending;
                if (!pending) continue;

                const elapsed = server.tick_count -% slot.pending_since;
                if (elapsed >= sidecar_response_timeout_ticks) {
                    const fmt = "ref={x:0>32}: sidecar: response timeout " ++
                        "({d} ticks, stage={s}, op={s}), terminating";
                    log.warn(fmt, .{
                        slot.reference,
                        elapsed,
                        @tagName(slot.stage),
                        @tagName(slot.sidecar.operation),
                    });
                    // A stream's render: its operation is paused from
                    // now, before the close lets another channel take a
                    // render of it (`Streams.render_time_limit`).
                    if (slot.stream) |stream| server.stream_time_limit(stream);
                    Failures.time_limit_pass(server, slot);
                    server.terminate_sidecar_connection(server.channel_index(slot.channel.?));
                    return;
                }
            }
        }

        fn log_metrics(server: *Server) void {
            comptime assert(metrics_interval_ticks > 0);
            if (server.tick_count % metrics_interval_ticks != 0) return;
            Workers.log_off_report(server);

            // Push connection pool gauges into tracer.
            var connections_active: u32 = 0;
            var connections_receiving: u32 = 0;
            var connections_ready: u32 = 0;
            var connections_sending: u32 = 0;
            for (server.connections) |*conn| {
                if (conn.state == .free) continue;
                connections_active += 1;
                switch (conn.state) {
                    .receiving => connections_receiving += 1,
                    .ready => connections_ready += 1,
                    .sending => connections_sending += 1,
                    .streaming, .refusing, .closing, .free => {},
                }
            }
            // Pair: the sum of by-state counters equals the total active count.
            const non_idle = connections_receiving + connections_ready + connections_sending;
            assert(non_idle <= connections_active);
            server.tracer.gauge(.connections_active, connections_active);
            server.tracer.gauge(.connections_receiving, connections_receiving);
            server.tracer.gauge(.connections_ready, connections_ready);
            server.tracer.gauge(.connections_sending, connections_sending);
            server.tracer.gauge(.streams_open, server.live.open_count());

            server.tracer.emit_metrics();
        }

        /// Write a short error response for requests that parsed as valid HTTP
        /// but couldn't be routed (unknown path, malformed JSON, bad UUID, etc.).
        fn unmapped_response(conn: *Connection) struct { offset: u32, len: u32 } {
            const body = "invalid request\n";
            const response = "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: text/plain\r\n" ++
                "Content-Length: " ++ std.fmt.comptimePrint("{d}", .{body.len}) ++ "\r\n" ++
                "Connection: close\r\n" ++
                "\r\n" ++
                body;
            assert(response.len <= conn.send_buf.len);
            stdx.copy_disjoint(.exact, u8, conn.send_buf[0..response.len], response);
            return .{ .offset = 0, .len = response.len };
        }

        /// Answer the framework's failure page for `outcome` and close
        /// the connection after it (`failure_page.zig`). The page is the
        /// one for the request's kind: `try_dispatch` set
        /// `conn.is_datastar_request` before anything could answer.
        ///
        /// Its cookie: `session` only for writes saved and not shown,
        /// where the session change committed with them; a request
        /// that failed changes no session. A new visitor gets its
        /// cookie on any of them, as on a handler's page: its identity
        /// was resolved before anything could fail (`try_dispatch`).
        /// The page carries the request's `reference` when it held a
        /// slot; one answered before it did has none.
        fn failure_respond(
            server: *const Server,
            conn: *Connection,
            outcome: failure_page.Outcome,
            session: App.SessionAction,
            reference: ?u128,
        ) void {
            assert(conn.state == .ready);
            if (session != .none) assert(outcome == .saved_not_shown);
            // Pair: a stream's request is never given the failure page
            // (`request_failure_respond`).
            assert(server.live.place_of(server.connections, conn) == .none);
            comptime assert(failure_page.development_response_size_max <= http.send_buf_max);
            const identity = conn.identity.?;
            const cookie_header = http_response.format_cookie_header(
                &identity,
                session,
                server.state_machine.secret_key,
            );
            const len = Failures.page_write(
                server,
                &conn.send_buf,
                outcome,
                conn.is_datastar_request,
                if (cookie_header.len > 0) cookie_header.slice() else null,
                reference,
            );
            assert(len > 0);
            // Before set_response, which may send at once and reads it.
            conn.keep_alive = false;
            conn.set_response(0, len);
        }

        /// The session change a slot's handle answered, for the page
        /// of writes saved and not shown: a native handle's
        /// (`pipeline_resp`), else a sidecar's.
        fn slot_session(slot: *const PipelineSlot) App.SessionAction {
            assert(slot.kind == .request);
            if (slot.pipeline_resp) |pipeline_resp| return pipeline_resp.session;
            if (slot.channel != null) return slot.sidecar.handle_session;
            return .none;
        }

        /// A handle's session change committed, with its transaction
        /// (`docs/internal/decision-sessions.md`). A revoke: the cache
        /// takes the cutoff, and every stream signed in as its user, on
        /// any browser, is ended. A sign-in is stamped, after the
        /// cutoff, onto the identity the cookie is written from, the
        /// slot's and its connection's (for the page of writes saved
        /// and not shown). A change of this browser ends its streams.
        fn session_committed(
            server: *Server,
            slot: *PipelineSlot,
            session: App.SessionAction,
        ) void {
            const sm = server.state_machine;
            assert(!sm.storage.in_transaction());
            if (session == .none) return;
            // Only a request's answer changes a browser (`invariants`).
            if (session.changes_browser()) assert(slot.kind == .request);
            if (sm.revoke_cutoff(session, slot.now_ms)) |cutoff| {
                sm.revoke_committed(cutoff, operation_time_s(slot));
                server.live.user_end(server.connections, cutoff.user, server.tick_count);
            }
            if (!session.changes_browser()) return;
            const user = session.user_after();
            if (user != 0) {
                const issued_ms = sm.sign_in_stamp(slot.now_ms);
                slot.identity.?.issued_ms = issued_ms;
                slot.connection.?.identity.?.issued_ms = issued_ms;
            }
            const visitor = slot.identity.?.visitor;
            server.live.visitor_end(server.connections, visitor, user, server.tick_count);
        }

        /// Cross-check structural invariants after every tick.
        /// Connection-level invariants are checked by Connection.invariants().
        /// Handler-level invariants checked per-slot.
        fn invariants(server: *Server) void {
            var active_count: u32 = 0;

            for (server.connections) |*conn| {
                conn.invariants();
                if (conn.state != .free) {
                    active_count += 1;
                }
            }

            // connections_used counts active connections.
            assert(server.connections_used == active_count);

            // Pipeline cross-invariants — slot.stage and its associated
            // fields must be consistent. Pair assertion with commit_dispatch
            // which sets them and PipelineSlot.reset() which clears them.
            //
            // commit_dispatch_entered is server-level (Decision A);
            // set/cleared by commit_dispatch's defer. After tick
            // returns, we must not be mid-dispatch.
            assert(!server.commit_dispatch_entered);
            assert(server.pipeline_slots.len == pipeline_slots_max);
            var active_slots: u32 = 0;
            var cron_slots: u32 = 0;
            for (server.pipeline_slots) |*slot| {
                if (slot.stage != .idle) {
                    active_slots += 1;
                    // Pair: set where the operation took the slot.
                    assert(slot.now_ms > 0);
                    assert(slot.reference != 0);
                    server.invariants_slot_kind(slot);
                    if (slot.kind == .cron) cron_slots += 1;
                } else {
                    assert(slot.kind == .none);
                    assert(slot.reference == 0);
                    assert(!slot.time_limit_passed);
                    assert(slot.cron_index == null);
                    assert(slot.connection == null);
                    assert(slot.msg == null);
                    assert(slot.pipeline_resp == null);
                    assert(slot.cache == null);
                    assert(slot.identity == null);
                    assert(slot.pending_since == 0);
                    assert(slot.now_ms == 0);
                    assert(slot.reads_counter == null);
                }
            }
            // Concurrent pipeline: active_slots can be up to pipeline_slots_max.
            assert(active_slots <= pipeline_slots_max);
            // One cron runs at a time, and the schedule knows which.
            assert(cron_slots <= 1);
            assert((cron_slots == 1) == (server.cron_schedule.running != null));
            server.cron_schedule.invariants();

            // The mutation turn is held by a slot with a request in it,
            // and a sidecar mutation past its prefetch holds it.
            if (server.mutation_turn) |holder| {
                assert(holder < pipeline_slots_max);
                assert(server.pipeline_slots[holder].stage != .idle);
            }
            for (server.pipeline_slots, 0..) |*slot, slot_idx| {
                if (!slot.sidecar.is_mutation) continue;
                switch (slot.stage) {
                    .handle_pending, .execute_writes => {
                        assert(server.mutation_turn.? == slot_idx);
                    },
                    else => {},
                }
            }
            assert((server.mutation_waiting_head == null) ==
                (server.mutation_waiting_tail == null));

            // handle_lock must be null after tick — .handle is synchronous,
            // acquired and released within the same tick. If the lock is
            // held after tick, a slot entered .handle but didn't complete.
            assert(server.handle_lock == null);

            // Handler invariants — per-slot structural checks.
            // Each handler checked independently — no shared state.
            for (&server.handlers) |*handler| {
                handler.invariants();
            }

            // Slot/channel binding invariants. The slot pool is the
            // single source of truth for which slots a channel serves
            // (no parallel bitset — see SidecarChannel's design-journey
            // doc). `channel.ready` is not asserted for a held channel:
            // `sidecar_on_close` clears it first and then cancels the
            // channel's slots one by one, and each cancel can dispatch
            // a suspended connection, which runs these checks. O(slots),
            // gated by `constants.verify` via the caller's `defer`.
            for (server.pipeline_slots) |*slot| {
                // Idle slots release the channel: stage=idle ⇒ channel=null.
                if (slot.stage == .idle) assert(slot.channel == null);
                // Stages that wait on sidecar RESULT must hold a
                // channel — they were acquired together in
                // `dispatch_sidecar` and stay paired until the
                // RESULT dispatch path resets the slot.
                switch (slot.stage) {
                    .handle_pending,
                    .route_prefetch_pending,
                    => assert(slot.channel != null),
                    else => {},
                }
            }
            server.invariants_response_pool();
            server.invariants_streams();
            server.invariants_workers();
        }

        /// Dispatches, their runs and the slots that serve them.
        fn invariants_workers(server: *const Server) void {
            server.pending_index.invariants();
            server.worker_dispatch.invariants();
            for (&server.sidecar_channels) |*channel| {
                // A process given up on is not given work.
                if (channel.kill_asked) assert(!channel.ready);
                // A worker process's pid is kept from its READY to its
                // close, and only a worker process's.
                const worker = channel.role == .worker and channel.process != 0;
                assert(worker == (channel.worker_pid > 0));
            }
            for (server.pending_index.entries[0..server.pending_index.len]) |*dispatch| {
                // I4: at most one slot serves a dispatch, and exactly
                // when the dispatch says so.
                var serving: u32 = 0;
                for (server.pipeline_slots) |*slot| {
                    if (slot.stage == .idle or slot.kind != .submitted) continue;
                    if (slot.sidecar.worker_committed) continue;
                    if (!worker_completes(slot).eql(dispatch.id)) continue;
                    serving += 1;
                }
                assert(serving == @intFromBool(dispatch.in_slot));
                // A run is out exactly while its dispatch is `running`
                // (its answer is taken in the poll that reads it,
                // `runs_take`).
                var out: u32 = 0;
                for (&server.worker_dispatch.entries) |*entry| {
                    if (entry.state != .in_flight and entry.state != .completed) continue;
                    if (entry.dispatch_id().eql(dispatch.id)) out += 1;
                }
                assert(out == @intFromBool(dispatch.state == .running));
            }
            for (server.pipeline_slots) |*slot| {
                if (slot.stage == .idle) continue;
                // A worker process holds no pipeline slot.
                if (slot.channel) |channel| assert(channel.role == .requests);
                if (slot.kind != .submitted or slot.sidecar.worker_committed) continue;
                const dispatch = server.pending_index.find(worker_completes(slot)).?;
                assert(dispatch.state == .ended);
                assert(dispatch.in_slot);
            }
        }

        /// A slot that runs a stream's render pairs with its place and
        /// its entry, and no entry renders without one.
        fn invariants_streams(server: *const Server) void {
            server.live.invariants(server.connections, server.tick_count);
            var rendering: u32 = 0;
            for (&server.live.streams.entries) |*entry| {
                rendering += @intFromBool(entry.rendering);
            }
            var slots: u32 = 0;
            for (server.pipeline_slots) |*slot| {
                if (slot.stage == .idle) assert(slot.reads == 0);
                if (slot.kind == .stream) assert(slot.stream != null);
                const stream = slot.stream orelse continue;
                slots += 1;
                assert(slot.stage != .idle);
                const entry = &server.live.streams.entries[stream];
                assert(entry.rendering);
                const place = server.live.place_of(server.connections, slot.connection.?);
                switch (slot.kind) {
                    .request => {
                        assert(!entry.rendered);
                        switch (place) {
                            .held => |held| assert(held == stream),
                            .ended => assert(entry.state == .ending),
                            .none => unreachable,
                        }
                    },
                    .stream => {
                        assert(entry.rendered);
                        assert(server.live.streams.rerender.? == stream);
                        switch (place) {
                            .held => |held| assert(held == stream),
                            .none => assert(entry.state == .ending),
                            .ended => unreachable,
                        }
                    },
                    .none, .submitted, .cron => unreachable,
                }
            }
            assert(slots == rendering);
        }

        /// An active slot's kind is paired with the field that names
        /// what it runs, and with no other's.
        fn invariants_slot_kind(server: *const Server, slot: *const PipelineSlot) void {
            assert(slot.stage != .idle);
            switch (slot.kind) {
                .none => unreachable,
                .request => {
                    assert(slot.connection != null);
                    assert(slot.sidecar.worker_completes_op == 0);
                    assert(slot.cron_index == null);
                    // Pair: the identity the connection resolved, which
                    // the slot took at dispatch.
                    const identity = slot.identity.?;
                    const conn_identity = slot.connection.?.identity.?;
                    assert(identity.visitor != 0);
                    assert(identity.visitor == conn_identity.visitor);
                    assert(identity.user == conn_identity.user);
                    assert(identity.issued_ms == conn_identity.issued_ms);
                    if (identity.cookie_stale()) assert(identity.user == 0);
                },
                .stream => {
                    const conn = slot.connection.?;
                    assert(conn.state == .streaming or conn.state == .closing);
                    assert(slot.sidecar.worker_completes_op == 0);
                    assert(slot.cron_index == null);
                    assert(slot.channel != null);
                    assert(!slot.sidecar.is_mutation);
                    // Pair: the stream's identity, which the slot took
                    // at dispatch (`stream_rerender_try`).
                    assert(slot.identity.?.visitor == conn.identity.?.visitor);
                    assert(slot.identity.?.user == conn.identity.?.user);
                },
                .submitted => {
                    // I5: no connection, no identity, no route, a
                    // mutation the build lets a worker submit.
                    assert(slot.connection == null);
                    assert(slot.identity == null);
                    assert(slot.stream == null);
                    assert(slot.cron_index == null);
                    assert(slot.channel != null);
                    assert(!slot.sidecar.route_requested);
                    assert(slot.sidecar.worker_completes_op != 0);
                    assert(slot.sidecar.is_mutation);
                    assert(App.is_submitted(slot.sidecar.operation));
                    assert(slot.sidecar.operation.is_mutation());
                    assert(slot.sidecar.worker_attempt == 1 or slot.sidecar.worker_attempt == 2);
                    if (slot.sidecar.worker_attempt == 2) assert(slot.sidecar.worker_failure);
                },
                .cron => {
                    assert(slot.identity == null);
                    assert(slot.connection == null);
                    assert(slot.sidecar.worker_completes_op == 0);
                    assert(slot.channel != null);
                    assert(server.cron_schedule.running.? == slot.cron_index.?);
                    assert(App.is_cron(slot.sidecar.operation));
                },
            }
        }

        /// Every large response buffer is free or has exactly one
        /// holder: a slot (only within a dispatch, so never here) or a
        /// connection that sends from it (`response_pool.zig`).
        fn invariants_response_pool(server: *const Server) void {
            const pool = &server.response_pool;
            var seen: stdx.BitSetType(ResponsePool.count) = .{};
            var held_by_slots: u32 = 0;
            var held_by_connections: u32 = 0;
            for (server.pipeline_slots) |*slot| {
                const buffer = slot.response_large orelse continue;
                assert(pool.held(buffer));
                assert(!seen.is_set(pool.index_of(buffer)));
                seen.set(pool.index_of(buffer));
                held_by_slots += 1;
            }
            for (server.connections) |*conn| {
                const buffer = conn.send_buf_large orelse continue;
                assert(conn.state == .sending);
                assert(pool.held(buffer));
                assert(!seen.is_set(pool.index_of(buffer)));
                seen.set(pool.index_of(buffer));
                held_by_connections += 1;
            }
            // A slot holds one from its RESULT to its render, within one
            // dispatch; these checks run between dispatches.
            assert(held_by_slots == 0);
            assert(pool.free_count() + held_by_slots + held_by_connections == ResponsePool.count);
            assert(seen.count() == ResponsePool.count - pool.free_count());
        }
    };
}
