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
const ServerPrefetchType = @import("server_prefetch.zig").ServerPrefetchType;
const ServerWorkersType = @import("server_workers.zig").ServerWorkersType;
const ServerFailuresType = @import("server_failures.zig").ServerFailuresType;
const ServerStreamRendersType = @import("server_stream_renders.zig").ServerStreamRendersType;
const ServerAnswersType = @import("server_answers.zig").ServerAnswersType;
const ServerFilesType = @import("server_files.zig").ServerFilesType;
const ServerProcessesType = @import("server_processes.zig").ServerProcessesType;
const FailureWriter = @import("failure_record.zig").Writer;
const FailureCause = @import("failure_record.zig").Cause;
const TableSet = @import("storage.zig").TableSet;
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
    /// READY (the one its supervisor started it with, checked against
    /// the kernel: `Processes.sidecar_ready_attested`); 0 while not
    /// ready. A worker is given to a process by this id, the id is what
    /// tells the server which workers a connection that closed took
    /// with it, and its kill is asked by it (`sidecar_kills`).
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
    /// This connection's process was asked killed (`sidecar_kill_record`),
    /// once, whoever ended the connection: the server, which asks as it
    /// gives up on it (`terminate_sidecar_connection`), or the bus on its
    /// own (`sidecar_on_close`). Never while ready.
    kill_asked: bool = false,
    /// This connection's process was reaped before its close was read
    /// (`Processes.supervised_reaped`). The channel stays as it was until
    /// the close, so a CALL may still go to it, and no reap of it is to
    /// come: what it holds then is given back at the close
    /// (`Processes.sidecar_reaped_closed`).
    reaped: bool = false,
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

    const Connection = ConnectionType(IO, App.request_body_max, App.engine_build);
    const ServerStreams = ServerStreamsType(Connection, App.live_operations.len);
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
        pub const Prefetch = ServerPrefetchType(App, Server);
        /// Its failures' references, lines and records (`server_failures.zig`).
        pub const Failures = ServerFailuresType(App, Server);
        /// Its live pages' renders (`server_stream_renders.zig`).
        pub const StreamRenders = ServerStreamRendersType(App, Server);
        /// The engine's answers (`server_answers.zig`).
        pub const Answers = ServerAnswersType(App, Server);
        const Files = ServerFilesType(App, Server);
        /// Its sidecar processes' kills, recorded for its owner to carry
        /// out (`server_processes.zig`).
        pub const Processes = ServerProcessesType(Server);

        pub const connections_max = constants.connections_max;

        /// Number of pipeline slots — one per sidecar connection.
        /// Native handlers (no sidecar) use 1 slot (synchronous).
        /// Sidecar handlers use N slots (one per bus connection).
        pub const pipeline_slots_max: u8 = slots_max;

        /// Why a server stops (`stop`): a fixed property of how it was
        /// started, which no restart of a sidecar changes. Said in the
        /// log where it was found, with what to change.
        pub const Stop = enum {
            /// A READY came from a process the server's supervisor did
            /// not start itself: one its child started (contract clause
            /// P9, `Processes.sidecar_ready_child`).
            sidecar_not_child,
            /// A server that started no sidecar process has every
            /// request slot quarantined (`Processes.sidecar_process_gone`).
            slots_quarantined,
            /// A development server (`--failures-on-page`) met an
            /// assertion: recorded, its page sent (piece 9.5,
            /// `Failures.AssertionStop`). Its exit code is its own, for
            /// `tiger-web dev` to wait for the next save.
            assertion,
        };

        comptime {
            assert(connections_max <= std.math.maxInt(u32));
            assert(pipeline_slots_max >= 1);
        }

        /// The most bytes of a handle answer, and why
        /// (`SidecarAnswer.handle_answer_max`).
        pub const handle_answer_max = SidecarAnswer.handle_answer_max;
        const proto_limits = @import("protocol.zig");

        comptime {
            // Whatever the bus delivers fits: a shared-memory slot holds
            // at most `frame_max` bytes of RESULT. A frame of the
            // control socket is never a RESULT (`sidecar_on_frame`).
            const shm_response = @FieldType(ShmBus.SlotPair, "response");
            assert(@sizeOf(shm_response) - proto_limits.result_prefix_size <= handle_answer_max);
        }

        // CommitStage lives at file scope (above `pub fn ServerType`)
        // so trace_event.zig imports it directly. See top of this file.

        const PipelineResponse = App.PipelineResponse;

        /// The most bytes of a `PipelineSlot`, without the native
        /// prefetch cache: it is written whole for every request. It is
        /// 988 bytes: `sidecar` 688 (512 of them a refusal's text), then
        /// `identity` and `pipeline_resp`, 64 each. What is larger goes
        /// in `PipelineSlot.Memory`.
        const slot_size_max = 1024;
        /// The most bytes of one field of it, but for those two: the
        /// largest today (`identity`).
        const slot_field_size_max = @sizeOf(?App.Identity);

        const ScratchMemory = @import("scratch_memory.zig").ScratchMemory;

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
            /// The message being processed: the slot's own, in its
            /// `Memory`, valid while `msg_set`. Built in place, read
            /// through `msg()`.
            msg_memory: *App.Message,
            msg_set: bool = false,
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
            /// A request's order of dispatch (`http.Dispatch`), its
            /// connection's, copied with its identity; none for every
            /// other kind, a stream's re-render too. In every CALL.
            dispatch: http.Dispatch = http.Dispatch.none,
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
            sidecar: SidecarSlot,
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

            const Kind = enum { none, request, submitted, cron, stream };

            /// What of a slot is too large to be written when the slot is
            /// let go: one for each slot, allocated once
            /// (`pipeline_slot_memory`), the slot's for the server's life.
            /// Never lent, never moved.
            pub const Memory = struct {
                message: App.Message,
                sidecar: SidecarSlot.Buffers,
            };

            comptime {
                // Written whole for every request. `cache` is a project's
                // native prefetch, nothing for a project with no Zig
                // handlers (todo.md says what is owed for it).
                assert(@sizeOf(PipelineSlot) <= slot_size_max + @sizeOf(?Handlers.Cache));
                for (@typeInfo(PipelineSlot).@"struct".fields) |field| {
                    if (std.mem.eql(u8, field.name, "cache")) continue;
                    // Its own guard (`SidecarAnswer.Slot`).
                    if (std.mem.eql(u8, field.name, "sidecar")) continue;
                    assert(@sizeOf(field.type) <= slot_field_size_max);
                }
            }

            /// A slot as it is before its first request and after every
            /// one. The one place a slot's fields are given: a field with
            /// no default does not compile until it is named here.
            fn init(slot: *PipelineSlot, memory: *Memory) void {
                slot.* = .{
                    .msg_memory = &memory.message,
                    .sidecar = .{
                        .declarations_buf = &memory.sidecar.declarations,
                        .handle_buf = &memory.sidecar.handle,
                    },
                };
            }

            /// Let the slot go: it is initialised again over its own
            /// memory, which is not written. In a build that checks it is
            /// filled with the pattern (TigerBeetle's `message_pool.zig`):
            /// what a request left is not there for the next to read.
            /// A buffer the slot holds is given back first (`pipeline_reset`).
            fn reset(slot: *PipelineSlot) void {
                assert(slot.response_large == null);
                assert(slot.stream == null);
                const memory: *Memory = @fieldParentPtr("message", slot.msg_memory);
                if (constants.verify) @memset(std.mem.asBytes(memory), undefined);
                slot.init(memory);
            }

            /// The message, once there is one. Good until the slot is
            /// let go: nothing keeps it past `pipeline_reset`.
            pub fn msg(slot: *const PipelineSlot) *const App.Message {
                assert(slot.msg_set);
                return slot.msg_memory;
            }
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
        /// Requests over a limit, being refused (`connection_refusal.zig`).
        refusals: @import("connection_refusal.zig").Refusals = .{},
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
        /// On the heap, allocated once in `init` and freed in `deinit`.
        /// A slot is small (`slot_size_max`), because it is written
        /// whole for every request; what of it is large is in
        /// `pipeline_slot_memory`.
        /// The slice never moves: a slot's address is stable for the
        /// life of the Server.
        pipeline_slots: []PipelineSlot,
        /// The slots' large memory: slot i's is element i, for the life
        /// of the Server (asserted in `pipeline_reset`). An element is
        /// 393,206 bytes of sidecar buffers and a message, which follows
        /// the project's `body_max`: about 1.6 MB at the default 4 slots
        /// and 12.7 MB at the largest build's 32. Never filled, but with
        /// the pattern in a build that checks.
        pipeline_slot_memory: []PipelineSlot.Memory,
        /// The rows of the CALL being built, before they are copied into
        /// the frame, whose layout needs their length. One for the
        /// server: a CALL is built without waiting, so no two are built
        /// at once (`acquire` asserts it). Not a local: a build with
        /// safety writes all of a local that is `undefined`.
        call_rows: ScratchMemory,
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
        /// The drain after a dispatch is running (`drain_after_dispatch`):
        /// a dispatch that completes inside it asks for one more pass
        /// (`drain_again`) and the loop makes it, so that dispatches the
        /// drain starts never nest a drain of their own.
        draining: bool = false,
        drain_again: bool = false,
        /// Passes of the drain running now, one inside another. One at
        /// most: a pass begun inside a pass is the nesting the loop is
        /// there to prevent, and it is asserted, not only avoided.
        drain_pass_depth: u8 = 0,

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
        /// id each paired with, indexed by connection. The server only
        /// records them (`terminate_sidecar_connection`): it makes no
        /// syscall to kill, and names no pid. Whoever runs the server
        /// takes them (`sidecar_kill_take`), and its supervisor kills
        /// (main.zig; the simulation's harness, against a simulated OS).
        ///
        /// At most one per connection (`SidecarChannel.kill_asked`): the
        /// server asks as it gives up on one, and a worker process's
        /// close asks if the server had not. Its index is accepted
        /// again only in `tick`, which asserts that every kill was
        /// taken since the last. No worker run is sent while one waits
        /// (`Workers.dispatch_pending_workers`).
        sidecar_kills: [sidecar_connections_max]?u64 =
            .{@as(?u64, null)} ** sidecar_connections_max,

        /// The sidecar processes its owner supervises, as it told the
        /// server (`Processes.supervised_started`): who may pair
        /// (`Processes.sidecar_ready_attested`).
        supervised: @import("server_processes.zig").SupervisedTableType(sidecar_connections_max) =
            .{},

        /// Why the server stops, once it found that it cannot go on
        /// serving correctly; null while it can. Set once, by the server
        /// alone (`Processes.stop_ask`), and read by whoever runs it
        /// after each call into it: main.zig kills the sidecars it
        /// started and exits non-zero, before the server runs again.
        stop: ?Stop = null,
        /// An assertion that stops this development server once its page
        /// is sent (`Failures.assertion_stop_check`), or null.
        assertion_stop: ?Failures.AssertionStop = null,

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
            assert(pipeline_slots.len == pipeline_slots_max);
            const pipeline_slot_memory =
                try allocator.alloc(PipelineSlot.Memory, pipeline_slots_max);
            errdefer allocator.free(pipeline_slot_memory);
            // The pattern a slot let go leaves (`PipelineSlot.reset`).
            if (constants.verify) {
                @memset(std.mem.sliceAsBytes(pipeline_slot_memory), undefined);
            }
            for (pipeline_slots, pipeline_slot_memory) |*slot, *memory| slot.init(memory);

            var call_rows = try ScratchMemory.init(allocator, HandleRender.rows_max);
            errdefer call_rows.deinit(allocator);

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
                .pipeline_slot_memory = pipeline_slot_memory,
                .call_rows = call_rows,
                .response_pool = response_pool,
                .wal = wal,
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
                    &server.refusals,
                );
            }
        }

        /// Callback: a receive, or the completion of a send, left the
        /// connection with a complete HTTP request. Never from inside a
        /// call of the server's (`Connection.Responded`): it is taken
        /// (`request_take`: a file's answered, any other admitted, once)
        /// and dispatched.
        fn on_connection_ready(ctx: *anyopaque, conn: *Connection) void {
            const server: *Server = @ptrCast(@alignCast(ctx));
            assert(conn.state == .ready);
            assert(!server.commit_dispatch_entered);
            if (server.request_take(conn) == .answered) return;
            server.try_dispatch(conn);
        }

        /// Take the request `conn` has read whole, where it is read:
        /// the one way a request enters the server. A file's, or a
        /// HEAD, is answered from the binary before it is anyone's
        /// (`server_files.zig`): no visitor, no deadline, no slot, no
        /// queue. Any other is admitted (`request_admit`). So a request
        /// that waits anywhere was admitted, and a file's never waits.
        ///
        /// A file all sent within the call leaves the connection with
        /// the request written behind it, if that one is whole
        /// (`Responded.ready`): it is taken here in turn, in a loop and
        /// not by a callback or a recursion. `.admitted`: the last
        /// request read is admitted and `conn` is `.ready`, for the
        /// caller to dispatch or to queue. `.answered`: nothing is left
        /// to do for `conn` now (it sends, receives, or is closed).
        ///
        /// The bound: every pass answers one whole request of the
        /// receive buffer and nothing is received inside the loop, so
        /// there are at most `http.requests_per_buffer_max` passes. They
        /// are not passes of the drain and are not counted in
        /// `drain_passes_max`: a file's answer takes no slot and ends no
        /// dispatch, so it gives the drain nothing to do. The one
        /// request this hands back admitted is a request of the buffer
        /// like any other, which that bound already counts.
        fn request_take(server: *Server, conn: *Connection) enum { admitted, answered } {
            const requests_max = comptime http.requests_per_buffer_max(App.request_body_max);
            for (0..requests_max) |_| {
                assert(conn.state == .ready);
                assert(conn.identity == null);
                const result = Files.respond(server, conn) orelse {
                    return switch (server.request_admit(conn)) {
                        .admitted => .admitted,
                        .answered => .answered,
                    };
                };
                switch (result) {
                    .pending, .receiving => return .answered,
                    .closed => {
                        server.connection_closed(conn);
                        return .answered;
                    },
                    // The next request of the buffer.
                    .ready => {},
                }
            } else unreachable;
        }

        /// Start the send of the answer written in the connection's
        /// buffer, and do what its end asks when it ended within the
        /// call: nothing calls the server back from inside this.
        /// `after`: what the response asks of the connection, close or
        /// keep; the request's own wish is the connection's to add.
        pub fn respond(
            server: *Server,
            conn: *Connection,
            offset: u32,
            len: u32,
            after: http_response.After,
        ) void {
            // Its slot was let go before its answer, at every site: a
            // send that ends at once (the connection closed, or its next
            // request found) finds no slot that names the connection.
            if (constants.verify) assert(!server.connection_dispatched(conn));
            server.responded(conn, conn.set_response(offset, len, after));
        }

        /// What a response sent within the call that started it left
        /// the server to do: the connection closed, as `on_close_fn`
        /// says of one closed later; or the request written behind the
        /// one answered is read, and is taken here as `on_ready_fn`'s
        /// is (`request_take`: files behind a page are answered at
        /// once). It is not dispatched from here: of the answers sent
        /// through here only a page's keeps its connection, a page is
        /// answered inside a dispatch, and the request waits for the
        /// drain after it. A file's answer keeps its connection too,
        /// outside any dispatch, and is not sent through here:
        /// `request_take` reads its result itself.
        fn responded(server: *Server, conn: *Connection, result: Connection.Responded) void {
            switch (result) {
                .pending, .receiving => {},
                .closed => server.connection_closed(conn),
                .ready => {
                    assert(server.commit_dispatch_entered);
                    if (server.request_take(conn) == .answered) return;
                    log.mark.debug("connection: a request written with the one before waits " ++
                        "for its slot fd={d}", .{conn.fd});
                    server.suspend_connection(conn);
                },
            }
        }

        /// A stream's part was sent within the call that started it:
        /// what `on_stream_sent_fn` says of one sent later.
        pub fn stream_sent(server: *Server, conn: *Connection) void {
            switch (conn.state) {
                .streaming => server.live.sent(server.connections, conn, server.tick_count),
                .free, .receiving, .ready, .sending, .sending_file => unreachable,
                .refusing, .ending, .closing => unreachable,
            }
        }

        /// Admit the request `conn` has read, once, where it is read,
        /// before it is dispatched or waits for anything: which client
        /// it is, the cross-site refusal, who asks, the start of its
        /// deadline, the engine's build, and a stream's place. Every
        /// request that waits, in a queue or in a slot, was admitted:
        /// its identity and its deadline are the server's own state.
        /// `.answered`: refused here, and its connection is closing.
        fn request_admit(server: *Server, conn: *Connection) enum { admitted, answered } {
            assert(conn.state == .ready);
            assert(conn.waiting == .none);
            assert(conn.identity == null);
            // Which client it is was decided where it was parsed
            // (`http.Client.of`), before anything could answer it.
            const request = &conn.request.?;
            // Before it is anyone's: no visitor minted, no slot.
            const decision = cross_site.decide(request.method, &request.cross_site);
            if (decision != .pass) {
                Failures.cross_site_refuse(server, conn, decision, &request.cross_site);
                return .answered;
            }
            // Who is asking, once per request: a request dispatched
            // again after a wait (for a slot, a sidecar, the mutation
            // turn) keeps the visitor it was given, which is the one
            // its cookie will name.
            conn.identity = server.state_machine.resolve_identity(request.identity_cookie);
            conn.dispatched_tick = server.tick_count;
            // A call of a page of another build, or of none: told so
            // before any route runs, so that an old page's call is
            // never run as the operation its address names now.
            if (request.client.engine()) |engine| {
                if (engine.build != App.engine_build) {
                    log.mark.debug("engine: a call of another build fd={d}", .{conn.fd});
                    Answers.notice_respond(server, conn, .out_of_date);
                    return .answered;
                }
            }
            // A stream's place, before any handler runs.
            if (native_route(request.method, request.path)) |route_result| {
                const op = route_result.operation;
                const is_sidecar_op = switch (op) {
                    inline else => |comptime_op| App.handler_dispatch
                        .is_sidecar_operation(comptime_op),
                };
                if (is_sidecar_op and
                    StreamRenders.stream_open(server, conn, op) == .refused)
                {
                    return .answered;
                }
            }
            return .admitted;
        }

        /// Try to dispatch a ready connection. If no slot available,
        /// push to suspended queue. TB pattern: message stays in recv
        /// buffer, retried when resources free up.
        fn try_dispatch(server: *Server, conn: *Connection) void {
            assert(conn.state == .ready);
            // A request pipelined behind the response a dispatch is
            // sending (`Connection.send_complete` found it whole in the
            // receive buffer): the dispatch has not ended, and its slot
            // is still this connection's. It waits where a request with
            // no slot waits; the drain after the dispatch takes it.
            if (server.commit_dispatch_entered) return server.suspend_connection(conn);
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

            // Admitted, waiting for nothing, and on no slot: a second
            // dispatch of a request would run it twice.
            assert(conn.identity != null);
            assert(conn.waiting == .none);
            if (constants.verify) assert(!server.connection_dispatched(conn));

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
            const request = &conn.request.?;

            if (native_route(request.method, request.path)) |route_result| {
                const handlers_gen = App.handler_dispatch;
                const op = route_result.operation;
                const is_sidecar_op = switch (op) {
                    inline else => |comptime_op| handlers_gen.is_sidecar_operation(comptime_op),
                };
                if (is_sidecar_op) {
                    if (server.live.ended_take(server.connections, conn)) {
                        // Its stream was ended (a session change, its
                        // lifetime) while it waited for a slot.
                        server.tracer.count(
                            .{ .requests_by_failure = .{ .outcome = .nothing_applied } },
                            1,
                        );
                        StreamRenders.stream_first_render_failed(
                            server,
                            conn,
                            .nothing_applied,
                            null,
                        );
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
                .{ @tagName(request.method), request.path, conn.fd },
            );
            server.unmapped_respond(conn);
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
            slot.dispatch = conn.request.?.dispatch;
            assert(slot.now_ms == 0);
            slot.now_ms = server.state_machine.now_ms;
            Failures.slot_reference_take(server, slot);
            server.commit_dispatch(slot);
        }

        // =============================================================
        // SHM dispatch — 1-RT/2-RT pipelined protocol (slot-based)
        // =============================================================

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
            // the connection holds its request, so the page is the one
            // for its kind.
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
                StreamRenders.request_failure_respond(server, conn, .nothing_applied, .none, null);
                return;
            }

            const slot = server.acquire_idle_slot() orelse {
                if (server.all_sidecar_slots_stuck()) {
                    server.tracer.count(
                        .{ .requests_by_failure = .{ .outcome = .nothing_applied } },
                        1,
                    );
                    StreamRenders.request_failure_respond(
                        server,
                        conn,
                        .nothing_applied,
                        .none,
                        null,
                    );
                    return;
                }
                if (_batch_profile_enabled) _batch_profile_suspended +%= 1;
                server.suspend_connection(conn);
                return;
            };

            // `sidecar_any_ready` above, and nothing since could have
            // closed a channel.
            const channel = server.ready_channel().?;

            // No route names a cron (`project.cron_intervals_check`).
            assert(!App.is_cron(route.operation));
            slot.kind = .request;
            slot.connection = conn;
            assert(slot.identity == null);
            slot.identity = conn.identity.?;
            slot.dispatch = conn.request.?.dispatch;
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

            switch (server.dispatch_sidecar_slot(slot, route, &conn.request.?)) {
                .sent => StreamRenders.stream_render_start(server, slot, conn),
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
                // Answered, and the slot reset (`one_trip_failed`).
                .failed => {},
            }
        }

        const SidecarSend = enum { sent, mutation_turn_taken, not_sent, failed };
        /// A request the parser read whole.
        /// Send the first CALL of the request on `slot`, a request's
        /// or a stream's re-render: one trip when the server can run
        /// the route's prefetch (native route + prefetch SQL + combined
        /// CALL), else the route_prefetch CALL of two.
        pub fn dispatch_sidecar_slot(
            server: *Server,
            slot: *PipelineSlot,
            route: *const RouteMatch,
            request: *const http.Request,
        ) SidecarSend {
            assert(slot.stage == .idle);
            assert(slot.channel != null);
            switch (server.try_dispatch_1rt_slot(
                slot,
                route,
                request.method,
                request.path,
                request.body,
            )) {
                .sent => return .sent,
                .mutation_turn_taken => return .mutation_turn_taken,
                .failed => return .failed,
                .two_trips => {},
            }
            // 2-RT fallback: send route_prefetch CALL to sidecar.
            if (!server.send_route_prefetch_for_slot(
                slot,
                request.method,
                request.path,
                request.body,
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
            /// A query for one row found a second. The request failed:
            /// it was answered, and the slot is idle.
            failed,
        };

        /// A one-trip prefetch's query for one row found a second: the
        /// request, or the stream's re-render, fails here and is not
        /// tried over two trips, which would run the same query again.
        /// No CALL went out and nothing was held that another waits for.
        fn one_trip_failed(
            server: *Server,
            slot: *PipelineSlot,
            operation: App.Operation,
            failure: *const Prefetch.Failure,
        ) void {
            assert(slot.stage == .idle);
            assert(slot.kind == .request or slot.kind == .stream);
            assert(failure.cause == .query_several_rows);
            slot.stage = .prefetch;
            slot.sidecar.operation = operation;
            // The stream it is for learns how its render ended.
            StreamRenders.stream_render_start(server, slot, slot.connection.?);
            server.cancel_slot(slot, .out_of_dispatch_caller_drains, .failed, failure.told());
            assert(slot.stage == .idle);
        }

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

            // The request's body goes to `route` whole, in the message.
            // Pair: the parser refused a body over `App.request_body_max`
            // (`http.parse_request`), and the binding refuses to compile
            // a project that routes requests to a sidecar handler with a
            // message body shorter than that (`src/app.zig`).
            assert(body.len <= App.request_body_max);
            assert(body.len <= App.body_max);
            assert(!slot.msg_set);
            const msg = slot.msg_memory;
            msg.set_bytes(route_result.operation, route_result.id, body);
            if (body.len > 0) slot.sidecar.body_len = @intCast(body.len);

            const sd = @import("sidecar_dispatch.zig");
            const rows = server.call_rows.acquire(u8, HandleRender.rows_max);
            defer server.call_rows.release(u8, rows);

            var params_buf: [sd.handle_render_params_max]u8 = undefined;
            StreamRenders.slot_reads_begin(server, slot);
            var failure: Prefetch.Failure = .{};
            const prefetched = Prefetch.execute_prefetch_queries(
                server.state_machine.storage,
                spec,
                msg,
                &operation_context(slot),
                &route_result.path_params,
                if (std.mem.indexOfScalar(u8, path, '?')) |mark| path[mark + 1 ..] else "",
                body,
                rows[0..HandleRender.rows_max],
                &params_buf,
                slot.reference,
                &failure,
            );
            StreamRenders.slot_reads_end(server, slot);
            const prefetch_result = prefetched orelse {
                if (failure.cause == .query_several_rows) {
                    one_trip_failed(server, slot, route_result.operation, &failure);
                    return .failed;
                }
                // Too many parameters to send along, a query
                // parameter not read here (`query_string.zig`), or a
                // query failed: two round trips. Rows of a failed query are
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
                .{
                    .method = method,
                    .path = path,
                    .params = params_buf[0..prefetch_result.params_len],
                },
                rows[0..prefetch_result.rows_len],
                prefetch_result.row_set_count,
            )) {
                slot.sidecar.body_len = 0;
                return .two_trips;
            }
            return .sent;
        }

        /// Build a combined handle_render CALL directly into the SHM
        /// slot buffer (zero-copy fast path) and finalize. The message
        /// is the slot's, written in its memory by the caller and set
        /// here, with the CALL. Sets
        /// slot.sidecar.{request_id, sequence, operation, is_mutation},
        /// transitions to .handle_pending.
        /// Takes the mutation turn for a mutation: the caller has
        /// checked that it is free.
        pub fn send_combined_for_slot(
            server: *Server,
            slot: *PipelineSlot,
            route: ?@import("sidecar_dispatch.zig").Route,
            rows_data: []const u8,
            row_set_count: u8,
        ) bool {
            assert(slot.stage == .idle);
            assert(!slot.msg_set);
            const msg: *const App.Message = slot.msg_memory;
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

            slot.msg_set = true;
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

        /// Build a 2-RT route_prefetch CALL where it is sent.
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
            comptime assert(sd.call_header_size(sd.route_prefetch_name) +
                sd.route_prefetch_args_max(App.request_body_max) <= proto_limits.frame_max);
            assert(slot.kind == .request or slot.kind == .stream);
            const slot_idx = server.slot_index(slot);
            const slot_buf = bus.get_slot_request_buf(slot_idx) orelse return false;

            const request_id = server.sidecar_next_request_id;
            server.sidecar_next_request_id +%= 1;
            const frame_len = sd.build_route_prefetch_frame(slot_buf, request_id, &.{
                .context = operation_context(slot),
                .method = method,
                .path = path,
                .body = body,
            });
            bus.finalize_slot_send(slot_idx, @intCast(frame_len), slot.channel.?.process);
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
        pub fn native_route(method: http.Method, path: []const u8) ?RouteMatch {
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
                        @tagName(route.operation) ++ ", a worker action");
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

        /// Poll SHM for new sidecar responses and worker completions.
        /// Called on every pass of the event loop while a request is
        /// in flight — cost is slot_count atomic loads + worker
        /// slot_count atomic loads. Bounded, no syscalls.
        fn poll_shm(server: *Server) void {
            if (!server.sidecar_bus_wired) return;
            server.shm_bus.poll_responses();
            if (!server.supervised.enabled) Processes.slots_finished_after_gone(server);
            const storage = server.state_machine.storage;
            server.worker_dispatch.poll_completions(storage, server.tick_count);
            // At once: the end of a run that answered frees its process
            // for the next (`Workers.dispatch_pending_workers`).
            Workers.runs_take(server);
        }

        /// Shared memory frame callback — slot-based RESULT routing.
        /// Called by ShmBus.check_response when a slot's process has
        /// stored `done = g` with a whole answer, and by nothing else: a frame on a process's
        /// control socket after its READY is a violation
        /// (`sidecar_on_frame`), never a RESULT.
        ///
        /// Parses the RESULT, finds the slot by request_id, populates
        /// slot.sidecar.* via the migrated parsers, transitions the
        /// stage, and re-enters commit_dispatch to drive the next
        /// stage helper.
        fn shm_on_frame(ctx: *anyopaque, bus_index: u8, frame: []const u8) void {
            const server: *Server = @ptrCast(@alignCast(ctx));
            // Reachability: callback fired by `shm_bus.poll_responses`,
            // which only runs after `wire_sidecar` set the flag.
            assert(server.sidecar_bus_wired);
            server.answer_frame(frame, bus_index);
        }

        /// Shared memory's other callback: the process of the bus slot
        /// `bus_index` finished its assignment (`done == g`) with no
        /// whole answer to the CALL (none, a CRC that does not match,
        /// another request's id). Nothing more can arrive after `done`,
        /// so waiting would gain nothing: the CALL fails now, as a
        /// violation of the protocol (its process is given up on, and
        /// the slot held for it until its reap: `cancel_slot`). The
        /// pipeline slot is the bus slot's own index, and waits on it.
        fn shm_on_broken(ctx: *anyopaque, bus_index: u8) void {
            const server: *Server = @ptrCast(@alignCast(ctx));
            assert(server.sidecar_bus_wired);
            server.answer_broken(bus_index);
        }

        fn answer_broken(server: *Server, bus_index: u8) void {
            assert(bus_index < pipeline_slots_max);
            const slot = &server.pipeline_slots[bus_index];
            // Pair: a bus slot whose answer the server waits for is its
            // pipeline slot's CALL, published from one of these stages.
            assert(slot.stage == .handle_pending or slot.stage == .route_prefetch_pending);
            assert(slot.sidecar.request_id == server.shm_bus.sent_request_ids[bus_index]);
            log.warn("ref={x:0>32}: sidecar: slot {d}: its process finished with no whole " ++
                "answer, .{s}", .{ slot.reference, bus_index, @tagName(slot.sidecar.operation) });
            Failures.call_answered(server, slot);
            server.cancel_slot(slot, .out_of_dispatch, .violation, .{
                .cause = .answer_violation,
            });
        }

        /// A RESULT to route, from shared memory: the bus slot
        /// `bus_index`, whose CALL it answers (checked by the bus). It
        /// is the only way an answer comes; a frame on a process's
        /// socket after READY is a violation (`sidecar_on_frame`). One
        /// that is not a RESULT fails its CALL now (`answer_broken`):
        /// the slot was given back with it, and nothing else will come.
        fn answer_frame(server: *Server, frame: []const u8, bus_index: u8) void {
            assert(frame.len > 0);
            const proto = @import("protocol.zig");
            const parsed: ?proto.SidecarFrame =
                if (frame.len < 5) null else proto.parse_sidecar_frame(frame);
            const result = result: {
                const frame_parsed = parsed orelse {
                    log.warn("dispatch: invalid frame ({d} bytes)", .{frame.len});
                    break :result null;
                };
                if (frame_parsed.tag != .result) {
                    log.warn("dispatch: unexpected tag {s}", .{@tagName(frame_parsed.tag)});
                    break :result null;
                }
                break :result proto.parse_result_payload(frame_parsed.payload) orelse {
                    log.warn("dispatch: invalid RESULT payload", .{});
                    break :result null;
                };
            } orelse {
                server.answer_broken(bus_index);
                return;
            };
            const request_id = parsed.?.request_id;
            // The slot is known: the bus hands on an answer only to a
            // CALL it still waits on, and checked its request id against
            // the one it sent; a pipeline slot that ends gives its CALL
            // up first (`pipeline_reset`). So its slot is there, waiting,
            // with that id.
            assert(bus_index < pipeline_slots_max);
            const slot = &server.pipeline_slots[bus_index];
            assert(slot.stage == .handle_pending or slot.stage == .route_prefetch_pending);
            assert(slot.sidecar.request_id == request_id);
            if (constants.verify) assert(server.find_slot_by_request_id(request_id) == slot);
            Failures.call_answered(server, slot);

            switch (result.flag) {
                .success => server.shm_on_success(slot, result.data),
                .failure => {
                    const failure = Failures.answered_failure(slot, result.data);
                    const outcome: CancelOutcome =
                        if (failure.cause == .answer_violation) .violation else .failed;
                    server.cancel_slot(slot, .out_of_dispatch, outcome, failure);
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
                        const failure = Failures.refused(slot, refused);
                        server.cancel_slot(slot, .out_of_dispatch, refused, failure);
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
                else => unreachable, // answer_frame asserts one of those two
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
                const failure = Failures.refused(slot, refused_outcome);
                server.cancel_slot(slot, .out_of_dispatch, refused_outcome, failure);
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
                else => unreachable, // answer_frame asserts one of those two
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
            slot.msg_set = false;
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
                else => unreachable, // answer_frame asserts one of those two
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
            // Admitted (`request_admit`): the deadline check reads it.
            assert(conn.identity != null);
            // In no queue: waiting is a state, and a connection that
            // waits is in its queue once.
            assert(conn.waiting == .none);
            assert(conn.active_next == null);
            conn.waiting = .slot;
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
            assert(conn.identity != null);
            // Dispatched from one queue or the other, or fresh: never
            // while it still waits.
            assert(conn.waiting == .none);
            assert(conn.active_next == null);
            conn.waiting = .mutation_turn;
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
                assert(conn.waiting == .mutation_turn);
                conn.waiting = .none;
                // Nothing closes a connection that waits with a
                // complete request: it is neither reading nor sending.
                assert(conn.state == .ready);
                server.try_dispatch(conn);
            }
        }

        /// Dispatch again every connection that waits for a slot or a
        /// sidecar's handshake, each once, oldest first: the tick's
        /// retry. One that still cannot be dispatched waits again, at
        /// the back. Bounded by the queue as it is found: a connection
        /// put back is not tried twice.
        fn resume_suspended(server: *Server) void {
            assert((server.suspended_head == null) == (server.suspended_tail == null));
            var count: u32 = 0;
            var next = server.suspended_head;
            while (next) |conn| : (next = conn.active_next) count += 1;
            assert(count <= connections_max);
            for (0..count) |_| {
                // A dispatch here that completed drained one itself.
                const conn = server.suspended_pop() orelse break;
                server.try_dispatch(conn);
            }
        }

        /// Take the connection that has waited longest for a slot out
        /// of its queue: it waits for nothing, and is the caller's to
        /// dispatch or answer.
        fn suspended_pop(server: *Server) ?*Connection {
            const conn = server.suspended_head orelse return null;
            server.suspended_head = conn.active_next;
            if (server.suspended_head == null) server.suspended_tail = null;
            conn.active_next = null;
            assert(conn.waiting == .slot);
            conn.waiting = .none;
            // Nothing closes a connection that waits (`Connection.waiting`).
            assert(conn.state == .ready);
            return conn;
        }

        /// Callback: a stream's send ended.
        fn on_connection_stream_sent(ctx: *anyopaque, conn: *Connection) void {
            const server: *Server = @ptrCast(@alignCast(ctx));
            server.stream_sent(conn);
        }

        /// Callback: connection closed. Free resources and handle
        /// pipeline cleanup.
        fn on_connection_close(ctx: *anyopaque, conn: *Connection) void {
            const server: *Server = @ptrCast(@alignCast(ctx));
            server.connection_closed(conn);
        }

        /// `conn` is free: told by `on_close_fn`, or by the result of
        /// the call that sent its last answer (`responded`).
        pub fn connection_closed(server: *Server, conn: *Connection) void {
            assert(conn.state == .free);
            // Pre: close never runs for a connection we never accepted.
            assert(server.connections_used > 0);
            server.connections_used -= 1;

            // Cancel any pipeline slot using this connection.
            for (server.pipeline_slots, 0..) |*slot, si| {
                if (slot.connection == conn and slot.stage != .idle) {
                    // Its client went while it waited for its sidecar or
                    // the mutation turn: never from inside a dispatch,
                    // whose slot is let go before its answer is sent.
                    assert(!server.commit_dispatch_entered);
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
            try server.shm_bus.create(shm_name, shm_on_frame, shm_on_broken, @ptrCast(server));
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
            server.shm_bus.create_test(shm_on_frame, shm_on_broken, @ptrCast(server));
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
            allocator.free(server.pipeline_slot_memory);
            server.call_rows.deinit(allocator);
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
            // A CALL's limit runs per bus slot, from its publish
            // (`ShmBus.overdue`).
            server.shm_bus.ticks_set(server.tick_count);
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
                if (server.sidecar_bus_wired) StreamRenders.stream_rerender_try(server);
                server.resume_suspended();
            }
            if (server.sidecar_bus_wired) {
                server.timeout_sidecar_response();
            }
            server.request_deadline_check();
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
                StreamRenders.stream_rerender_try(server);
                if (constants.verify) Workers.submitted_owed_check(server);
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
                    // A re-render: no call asked for it.
                    if (slot.kind == .stream) assert(slot.dispatch.page == 0);
                    return .{
                        .now_ms = slot.now_ms,
                        .visitor = identity.visitor,
                        .user = identity.user,
                        .seed = slot.random.seed,
                        .dispatch = slot.dispatch,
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
                    assert(slot.dispatch.page == 0);
                    return .{
                        .now_ms = slot.now_ms,
                        .visitor = 0,
                        .user = 0,
                        .seed = slot.random.seed,
                        .dispatch = http.Dispatch.none,
                    };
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
        ///
        /// A slot is passed over while its shared-memory slot is not
        /// free: held by a process that has not finished a CALL given
        /// up (abandoned, rule H), or for a process that is gone and not
        /// reaped (`ShmBus.release`): the two are one index, and that
        /// process may still read and write it.
        pub fn acquire_idle_slot(server: *Server) ?*PipelineSlot {
            comptime assert(pipeline_slots_max > 0);
            for (server.pipeline_slots, 0..) |*slot, index| {
                if (slot.stage != .idle) continue;
                if (!server.shm_bus.slot_available(@intCast(index))) continue;
                return slot;
            }
            return null;
        }

        /// The channel a new sidecar request goes to: of those whose
        /// Unix-socket connection has completed the READY handshake,
        /// the one with the least load (`Processes.channel_load`), the
        /// first on a tie. One whose kill was asked is not ready. Null
        /// when no sidecar is paired. How many sidecar processes there
        /// are decides how many handlers run at once, and nothing else:
        /// a request is given to exactly one (`SlotHeader.owner`).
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
                assert(!channel.kill_asked);
                const count: u32 = Processes.channel_load(server, channel);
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
                    server.drain_after_dispatch();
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

        /// The most passes one drain makes. Every pass after the first
        /// follows a dispatch that completed inside the pass before it,
        /// and no IO runs inside a drain, so each such dispatch ended a
        /// slot that was in flight when the drain began, or a request
        /// already in a connection's receive buffer: at most
        /// `http.requests_per_buffer_max` of those a connection (a
        /// client that writes many short requests at once, each to an
        /// operation a Zig handler answers within its dispatch). Past it
        /// the drain is not ending: a bug, and the server stops.
        const drain_passes_max: u32 = 1 + pipeline_slots_max +
            connections_max * http.requests_per_buffer_max(App.request_body_max);

        /// After a dispatch that let go of its slot, or a slot cancelled
        /// out of one: give the freed slot, and the mutation turn if it
        /// was given back, to what waits (`drain_pass`), and again for
        /// as long as a pass completed a dispatch. A loop, not a
        /// recursion: a dispatch that completes inside a pass calls
        /// here, finds the drain running and asks for another pass.
        /// Requests written together to a Zig operation used to nest one
        /// dispatch a request, hundreds deep.
        fn drain_after_dispatch(server: *Server) void {
            assert(!server.commit_dispatch_entered);
            if (server.draining) {
                server.drain_again = true;
                return;
            }
            assert(!server.drain_again);
            server.draining = true;
            defer server.draining = false;

            for (0..drain_passes_max) |_| {
                server.drain_again = false;
                server.drain_pass();
                if (!server.drain_again) break;
            } else unreachable;
            assert(!server.drain_again);
        }

        /// One pass of the drain: the mutation turn to the next waiter,
        /// an overdue stream's re-render, then one connection that
        /// waits for a slot.
        fn drain_pass(server: *Server) void {
            assert(!server.commit_dispatch_entered);
            assert(server.draining);
            assert(server.drain_pass_depth == 0);
            server.drain_pass_depth += 1;
            defer server.drain_pass_depth -= 1;

            // The dispatch that just ended may have given the mutation
            // turn back.
            server.resume_mutation_waiter();
            if (server.suspended_head == null) return;
            // A stream due for longer than `live_overdue_ms` goes before
            // a connection waiting for a slot (`Streams.next`).
            if (server.sidecar_bus_wired) StreamRenders.stream_rerender_try(server);
            // After the re-render: it changes no queue.
            const conn = server.suspended_head.?;
            // The mutation woken above may have taken the freed slot.
            // Popping without one would send this connection to the
            // back of the queue.
            if (server.acquire_idle_slot() == null) return;
            assert(server.suspended_pop().? == conn);
            server.try_dispatch(conn);
        }

        /// Route: parse HTTP and resolve to a typed Message. On unmapped
        /// request, synthesize an error response and close.
        fn commit_route(server: *Server, slot: *PipelineSlot) bool {
            // Per-op fork in `try_dispatch` routes sidecar-runtime ops
            // through `dispatch_sidecar` before they reach this
            // function. Slots that arrive at `.route` are guaranteed
            // native by construction.
            assert(slot.stage == .route);
            assert(!slot.msg_set); // route hasn't produced one yet
            const conn = slot.connection orelse return false;
            assert(conn.state == .ready);
            const idx = server.slot_index(slot);
            const handler = &server.handlers[idx];

            const request = &conn.request.?;
            slot.msg_memory.* = handler.handler_route(
                request.method,
                request.path,
                request.body,
            ) orelse {
                if (handler.is_handler_pending()) return false;
                log.mark.warn(
                    "unmapped request: {s} {s} fd={d}",
                    .{ @tagName(request.method), request.path, conn.fd },
                );
                // Pair assertion: completion sites must be inside a
                // dispatch (the defer reads commit_dispatch_completed).
                assert(server.commit_dispatch_entered);
                server.commit_dispatch_completed = true;
                // The slot is let go before its answer is sent
                // (`slot_done_respond`'s rule, at every site).
                server.pipeline_reset(slot);
                server.unmapped_respond(conn);
                return false;
            };
            // Pair: `dispatch_native` gave the slot its connection's.
            assert(slot.identity != null);

            slot.msg_set = true;
            slot.stage = .prefetch;
            server.tracer.start(
                .{ .pipeline_stage = .{
                    .stage = .prefetch,
                    .slot = idx,
                    .op = @intFromEnum(slot.msg().operation),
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
            assert(slot.msg_set); // route produced a message
            const sm = server.state_machine;
            const idx = server.slot_index(slot);
            const handler = &server.handlers[idx];
            const msg = slot.msg();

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

            slot.cache = handler.handler_prefetch(sm.storage, msg);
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
            const busy_conn = slot.connection.?;
            server.pipeline_reset(slot);
            // Its request waits, unanswered, as on any slot.
            assert(busy_conn.state == .ready);
            server.suspend_connection(busy_conn);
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
            const msg = slot.msg();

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
                msg.*,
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
            var cause = if (refused) |outcome| Failures.native_cause(outcome) else .commit_failed;
            if (refused == null and is_mutation) {
                const now_s = operation_time_s(slot);
                if (revoke) |cutoff| {
                    if (!sm.revoke_write(cutoff, now_s)) refused = .failed;
                }
                if (refused == null) switch (server.append_writes_to_wal(
                    msg.operation,
                    now_s,
                    &write_view,
                    &dispatches,
                    revoke,
                )) {
                    .written => {},
                    .marker_refused => refused = .failed,
                    // Its dispatches would be recorded nowhere: refused
                    // whole, as with the log off before the handle.
                    .log_off => {
                        refused = .no_log;
                        cause = .no_log;
                    },
                };
            }
            if (refused) |outcome| {
                if (is_mutation) {
                    // A worker entry whose own write failed took its place.
                    if (server.wal) |wal| assert(wal.op == wal_op_before or
                        (cause == .no_log and wal.op == wal_op_before + 1));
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
        /// Not written when the entry dispatches a worker and the marker
        /// could not be moved to it, or the log could not take it
        /// (`Wal.commit_prepared`): nothing was appended, and the
        /// caller rolls the transaction back.
        fn append_writes_to_wal(
            server: *Server,
            operation: App.Operation,
            now: i64,
            write_view: *const Storage.WriteView,
            dispatches: *const fw_worker.DispatchScope,
            revoke: ?revocations.Cutoff,
        ) Wal.CommitPrepared {
            assert(operation.is_mutation());
            assert(now >= 0);
            assert(dispatches.refused == null);
            // Pair: `native_handle_refused` refused a handle over the
            // limits, so the entry's body fits (`entry_prepare`).
            assert(write_view.refused == null);
            const record_size: u32 = if (revoke == null) 0 else revocations.record_size;
            assert(write_view.record_pos + dispatches.len + record_size <=
                @import("wal.zig").body_max);
            const wal = server.wal orelse return .written;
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
            if (dispatches.count == 0) assert(written == .written);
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
            const msg = slot.msg();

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
            // so encode_response can skip the body copy.
            // See `App.render_buf_for_response` for the rationale.
            // The engine's call is answered with the page as its one html
            // item (`Answers.native_write`), written from the scratch
            // buffer, because the event's framing wraps the page.
            const client = conn.client();
            const render_buf = App.render_buf_for_response(&conn.send_buf, client);
            const html = handler.handler_render(
                slot.cache.?,
                msg.operation,
                pipeline_resp.status,
                fw,
                render_buf,
                ro,
            ) orelse return false; // sidecar render in-flight

            // The engine's page is rendered into a scratch buffer the size
            // of a connection's send buffer, which holds less once the
            // event's framing is added, and less again for each line
            // break the page holds (each line is a data line of its own,
            // `Answers.native_fits`): a page that fits the one and not
            // the other is made and cannot be sent. (A full page is
            // rendered into the send buffer behind the room for its
            // headers, and fits.) This is after the commit: when it kept
            // a write or a dispatch, they stand, and the client is told
            // so. When it kept nothing (a read, or a mutation whose
            // handle wrote nothing), nothing was changed, and the same
            // request makes the same page.
            const fits = switch (client) {
                .engine_call, .engine_stream => Answers.native_fits(html),
                .navigation => fits: {
                    assert(html.len <= App.response_body_max(.connection));
                    break :fits true;
                },
            };
            if (!fits) {
                log.mark.warn("ref={x:0>32}: render: the page of .{s} is {d} bytes, the " ++
                    "limit is {d} for the engine's call of one line (each line break takes " ++
                    "more)", .{
                    slot.reference,
                    @tagName(msg.operation),
                    html.len,
                    Answers.native_page_max,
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
            msg: *const App.Message,
            pipeline_resp: PipelineResponse,
            html: []const u8,
        ) void {
            assert(slot.stage == .render);
            assert(conn.state == .ready);
            const sm = server.state_machine;
            switch (conn.client()) {
                .engine_call, .engine_stream => {
                    const cookie_header = http_response.format_cookie_header(
                        &slot.identity.?,
                        pipeline_resp.session,
                        sm.secret_key,
                    );
                    const cookie = if (cookie_header.len > 0) cookie_header.slice() else null;
                    const response = Answers.native_write(
                        conn,
                        html,
                        cookie,
                        StreamRenders.poll_retry(server, conn),
                    );
                    server.tracer.stop(.{ .pipeline_stage = .{
                        .stage = .render,
                        .slot = server.slot_index(slot),
                        .op = @intFromEnum(msg.operation),
                    } });
                    assert(server.commit_dispatch_entered);
                    server.commit_dispatch_completed = true;
                    server.pipeline_reset(slot);
                    server.respond(conn, response.offset, response.len, response.after);
                    return;
                },
                .navigation => {},
            }
            const commit_result = App.encode_response(
                pipeline_resp.status,
                html,
                &conn.send_buf,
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

            // Pair assertion: completion sites must be inside a dispatch
            // (the defer reads commit_dispatch_completed).
            assert(server.commit_dispatch_entered);
            server.commit_dispatch_completed = true;
            // The slot is let go before its answer is sent: the answer
            // is whole in the connection's buffer, and a send that ends
            // at once (the connection closed, or its next request
            // found) finds no slot that names the connection.
            server.pipeline_reset(slot);
            const response = commit_result.response;
            server.respond(conn, response.offset, response.len, response.after);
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
            Answers.items_form_set(slot);
            // A request's, and a stream's: its request rendered again.
            slot.sidecar.asked_by_get = if (slot.connection) |conn|
                conn.request.?.method == .get
            else
                false;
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
        /// connection's own; otherwise, with a warning, the render's
        /// failure. A page the SDK refuses (`answer.ts`, `itemsEncode`:
        /// over `page_max`, one number for every form) was refused, a
        /// violation, where the answer was read (`items_read`); one
        /// within it always fits a navigation's plain document, and one
        /// whose lines' framing does not fit the engine's event just
        /// fails (`Answers.refused`). Checked here, before
        /// `.execute_writes`, so a page that cannot be sent fails the
        /// request with none of its writes applied. A submitted
        /// operation and a cron's run have no browser and no render (the
        /// SDK renders only for a CALL with a visitor): any page from
        /// them is a violation, as a session change from them is.
        fn page_refused(slot: *const PipelineSlot) ?CancelOutcome {
            assert(slot.stage == .handle_pending);
            const html_len = slot.sidecar.html_len;
            assert(slot.sidecar.html_offset + html_len <= slot.sidecar.handle_len);
            const conn = slot.connection orelse {
                assert(slot.kind == .submitted or slot.kind == .cron);
                assert(slot.stream == null);
                if (slot.sidecar.handle_item_count == 0) return null;
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: .{s} answered " ++
                    "{d} items, and has no browser (a submitted action or a cron)", .{
                    slot.reference,
                    @tagName(slot.sidecar.operation),
                    slot.sidecar.handle_item_count,
                });
                return .violation;
            };
            if (slot.stream != null) return StreamRenders.stream_page_refused(slot);
            if (slot.sidecar.items_kept) return Answers.refused(slot, conn);
            // Pair: refused where it was read otherwise (`items_read`).
            comptime assert(http_response.answer_page_max <= App.response_body_max(.large));
            assert(html_len <= http_response.answer_page_max);
            return null;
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
            if (slot.sidecar.items_kept) {
                if (Answers.fits_connection(slot, conn)) return true;
            } else {
                assert(conn.client() == .navigation);
                const html_len = slot.sidecar.html_len;
                // Pair: `page_refused` let it through.
                assert(html_len <= App.response_body_max(.large));
                if (html_len <= App.response_body_max(.connection)) return true;
            }
            slot.response_large = server.response_pool.acquire() orelse {
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: the answer of .{s} " ++
                    "is over a connection's buffer, and all {d} large response " ++
                    "buffers are in use", .{
                    slot.reference,
                    @tagName(slot.sidecar.operation),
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

            assert(!slot.msg_set);
            if (SidecarAnswer.parse_route_result(
                &slot.sidecar,
                data,
                slot.msg_memory,
                slot.reference,
            )) |refusal| {
                return switch (refusal) {
                    .violation => .violation,
                    .failed => .failed,
                };
            }
            slot.msg_set = true;
            slot.sidecar.sequence = server.sidecar_next_sequence;
            server.sidecar_next_sequence +%= 1;
            // Routed to an operation that is not live: the request is
            // answered once, as any other, and opens no stream.
            // A re-render so routed renders no page of its stream: it
            // fails, and is tried again.
            if (slot.stream != null and !App.is_live(slot.msg().operation)) {
                log.mark.debug("stream: routed to an action not live", .{});
                if (slot.kind == .stream) return .failed;
                StreamRenders.stream_release(server, slot);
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
        /// Used by `answer_frame`, under `constants.verify`, to check
        /// that the bus slot's pipeline slot is the only one waiting on
        /// that id. Returns null if no slot is in a callback-pending
        /// stage with the given request_id.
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
                // A worker entry whose own write failed took its place.
                if (server.wal) |wal| assert(wal.op == wal_op_before or
                    (cause == .no_log and wal.op == wal_op_before + 1));
                if (server.wal) |wal| wal.transaction_rolled_back();
                sm.rollback_batch();
                server.handle_lock = null;
                // A submitted operation's slot is cancelled as any
                // other: what becomes of its dispatch is decided where
                // the slot is let go (`Workers.submitted_let_go`).
                const outcome: CancelOutcome = if (cause == .no_log) .no_log else .failed;
                server.cancel_slot(slot, .in_dispatch, outcome, .{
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
        /// `.commit_failed`), or a worker entry the log could not take
        /// (`.no_log`): no WAL entry was appended and the caller must
        /// roll the transaction back. Null when all were made.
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
                if (!SidecarAnswer.writes_execute(&write_view, &slot.sidecar, slot.reference)) {
                    return .write_failed;
                }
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
                    return slot_append_cause(
                        slot_append_wal(server, slot, recorded, write_view.record_count, revoke),
                    );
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
                return slot_append_cause(slot_append_wal(server, slot, "", 0, revoke));
            }
            return null;
        }

        fn slot_append_cause(written: Wal.CommitPrepared) ?FailureCause {
            return switch (written) {
                .written => null,
                .marker_refused => .commit_failed,
                .log_off => .no_log,
            };
        }

        /// Append a WAL entry for a slot. Handles normal writes vs
        /// submitted operations (entry 1 or 4). Mirrors shm_append_wal but reads
        /// slot.sidecar.* instead of entry.*.
        ///
        /// Not written when the entry dispatches or completes a worker
        /// and the marker could not be moved to it, or the log could not
        /// take it: nothing was appended.
        fn slot_append_wal(
            server: *Server,
            slot: *PipelineSlot,
            recorded_writes: []const u8,
            record_count: u8,
            revoke: ?revocations.Cutoff,
        ) Wal.CommitPrepared {
            assert(slot.sidecar.is_mutation);
            const wal = server.wal orelse return .written;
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
                // Pair: refused past it when its answer was parsed. The
                // one it may dispatch takes the place this entry frees.
                assert(slot.sidecar.handle_dispatch_count <= constants.submitted_dispatches_max);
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
            assert(slot.msg_set);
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

            const rows = server.call_rows.acquire(u8, HandleRender.rows_max);
            defer server.call_rows.release(u8, rows);

            var rows_pos: usize = 0;
            var pos: usize = 1;
            const operation = slot.msg().operation;
            var failure: Prefetch.Failure = .{};
            StreamRenders.slot_reads_begin(server, slot);
            for (0..query_count) |index| {
                if (!Prefetch.execute_prefetch_query(
                    server,
                    slot.reference,
                    operation,
                    index,
                    data,
                    &pos,
                    rows[0..HandleRender.rows_max],
                    &rows_pos,
                    &failure,
                )) {
                    // The handler is not called with rows that
                    // are not its queries' answers.
                    server.cancel_slot(slot, .in_dispatch, .failed, failure.told());
                    return false;
                }
            }
            StreamRenders.slot_reads_end(server, slot);
            assert(data[pos] == query_count); // The key count.
            return server.send_handle_render_for_slot(
                slot,
                rows[0..rows_pos],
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
            const msg = slot.msg();
            assert(msg.operation != .root);
            const body = msg.body[0..slot.sidecar.body_len];
            assert(!slot.sidecar.route_requested);

            const slot_idx = server.slot_index(slot);

            if (!server.shm_bus.ready) {
                server.cancel_slot(slot, .in_dispatch, .nothing_applied, .{
                    .cause = .send_failed,
                });
                return false;
            }
            const bus = &server.shm_bus;
            // The first CALL's frames, before this one is written over
            // them, in the same request area. There is an area while the
            // bus is ready, checked above.
            Failures.call_done(server, slot, null);
            const slot_buf = bus.get_slot_request_buf(slot_idx) orelse {
                server.cancel_slot(slot, .in_dispatch, .nothing_applied, .{
                    .cause = .send_failed,
                });
                return false;
            };
            const request_id = server.sidecar_next_request_id;
            server.sidecar_next_request_id +%= 1;
            // No route section: the first CALL ran the handler's
            // `route`, and msg.id and body are its results.
            const frame_len = HandleRender.build_frame(slot_buf, request_id, &.{
                .context = operation_context(slot),
                .operation = @intFromEnum(msg.operation),
                .id = msg.id,
                .route = null,
                .body = body,
                .rows_data = rows_data,
                .row_set_count = row_set_count,
            });
            bus.finalize_slot_send(slot_idx, @intCast(frame_len), slot.channel.?.process);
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

        /// What a cancelled slot of a cron or a submitted operation
        /// ends, before the reset: the cron's run, or what becomes of
        /// the dispatch, decided by why the slot was let go
        /// (`Workers.submitted_let_go`). A request's slot has neither.
        fn cancel_slot_work_end(
            server: *Server,
            slot: *PipelineSlot,
            outcome: CancelOutcome,
            failure: ?Failures.Failure,
        ) void {
            assert(slot.stage != .idle);
            if (slot.kind == .submitted) {
                assert(!slot.sidecar.worker_committed);
                Workers.submitted_let_go(server, slot, failure.?.cause);
            }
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
            if (violated) |index| {
                assert(ctx == .out_of_dispatch);
                log.mark.warn("ref={x:0>32}: sidecar: protocol violation by .{s}: closing the " ++
                    "connection of its process", .{
                    slot.reference,
                    @tagName(slot.sidecar.operation),
                });
                // The slot the RESULT came on is held for its process,
                // before anything here could give it to another.
                const process = server.sidecar_channels[index].process;
                Processes.sidecar_answer_violated(server, server.slot_index(slot), process);
            }
            // The line and the record, while the slot and its frames are
            // as the failure left them.
            Failures.slot_failed(server, slot, outcome, failure);
            server.failure_count(slot, outcome);
            server.cancel_slot_work_end(slot, outcome, failure);
            // A stream's render the sidecar answered, and the answer
            // failed or was refused; nothing applied is a render it never
            // answered (its process gone, its CALL not sent).
            if (slot.stream != null) slot.stream_answered = outcome != .nothing_applied;
            // What its client is told, taken before the reset clears it:
            // the slot's client, its reference, the session change that
            // committed, and whether the request holds a stream's place
            // (the reset lets go of the place a first render held).
            const answer: ?struct {
                conn: *Connection,
                reference: u128,
                session: App.SessionChange,
                stream_request: bool,
            } = switch (slot.kind) {
                .request => answer: {
                    const conn = slot.connection.?;
                    // Its request waits, unanswered, for as long as it
                    // has a slot.
                    assert(conn.state == .ready);
                    break :answer .{
                        .conn = conn,
                        .reference = slot.reference,
                        .session = if (outcome == .saved_not_shown) slot_session(slot) else .none,
                        .stream_request = server.live.place_of(server.connections, conn) != .none,
                    };
                },
                // A re-render's stream is sent nothing; the others have
                // no client.
                .stream, .submitted, .cron => null,
                .none => unreachable,
            };
            // Cancel any open tracer spans for this slot.
            server.tracer.cancel_slot(server.slot_index(slot));
            // The slot is let go before its client is answered: the
            // answer's send may end at once, and close the connection.
            server.pipeline_reset(slot);
            if (answer) |told| {
                assert(told.conn.state == .ready);
                const page_outcome: ?failure_page.Outcome = switch (outcome) {
                    .unmapped => null,
                    .nothing_applied, .no_room => .nothing_applied,
                    .failed, .violation, .no_log => .failed,
                    // The writes committed, and the session change with
                    // them: the cookie says so. Only a native handle's
                    // (`commit_render`), and a live operation's handle
                    // is never native.
                    .saved_not_shown => .saved_not_shown,
                };
                if (page_outcome) |page| {
                    if (told.stream_request) {
                        // A stream's request is told to ask again, never
                        // given the failure page.
                        assert(page != .saved_not_shown);
                        StreamRenders.stream_first_render_failed(
                            server,
                            told.conn,
                            page,
                            told.reference,
                        );
                    } else {
                        // A navigation whose write answered for the
                        // page's script: its page says it needs it.
                        const cause = if (failure) |value| value.cause else null;
                        const needs_script = cause == .items_undeliverable and
                            told.conn.client() == .navigation;
                        server.failure_respond(
                            told.conn,
                            page,
                            if (needs_script) .needs_script else .outcome,
                            told.session,
                            told.reference,
                        );
                    }
                } else {
                    server.unmapped_respond(told.conn);
                }
            }
            // Before the drain: no waiting request is given to it.
            if (violated) |index| Processes.terminate_sidecar_connection(server, index);
            switch (ctx) {
                .in_dispatch => server.commit_dispatch_completed = true,
                .out_of_dispatch => server.drain_after_dispatch(),
                .out_of_dispatch_caller_drains => {},
            }
        }

        /// Sidecar render arm: write response from slot.sidecar.* into
        /// conn.send_buf. Replaces encode_shm_response. Per A/A/A audit
        /// Q3: html lives at slot.sidecar.html() (slice into stable
        /// handle_buf); pass directly to App.encode_response with no
        /// intermediate render_buf. Per Q2: read status/session_change/
        /// user_id from slot.sidecar/slot.msg() directly — no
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
                // status and session change go nowhere but the log.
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
            if (slot.kind == .stream) return StreamRenders.stream_rerender_end(server, slot, conn);
            assert(slot.kind == .request);
            if (slot.stream != null) {
                return StreamRenders.stream_first_render_end(server, slot, conn);
            }
            const sm = server.state_machine;
            const msg = slot.msg();
            // Pair: `page_buffer_reserve` took a large buffer for an
            // answer over the connection's own, and refused one over that.
            const buffer = slot.response_large;
            const send_buf: []u8 = if (buffer) |large| large else &conn.send_buf;
            const response = if (slot.sidecar.items_kept) response: {
                const cookie_header = http_response.format_cookie_header(
                    &slot.identity.?,
                    slot.sidecar.handle_session,
                    sm.secret_key,
                );
                const cookie = if (cookie_header.len > 0) cookie_header.slice() else null;
                const retry_ms = StreamRenders.poll_retry(server, conn);
                break :response Answers.write(slot, conn, send_buf, cookie, retry_ms);
            } else response: {
                const html = slot.sidecar.html();
                const buffer_kind: App.ResponseBuffer =
                    if (buffer == null) .connection else .large;
                assert(conn.client() == .navigation);
                assert(html.len <= App.response_body_max(buffer_kind));
                break :response App.encode_response(
                    slot.sidecar.handle_status,
                    html,
                    send_buf,
                    &slot.identity.?,
                    slot.sidecar.handle_session,
                    sm.secret_key,
                ).response;
            };

            const trace_idx = server.slot_index(slot);
            server.tracer.stop(.{ .pipeline_stage = .{
                .stage = .render,
                .slot = trace_idx,
                .op = @intFromEnum(msg.operation),
            } });

            // The hand-over of a large buffer: the slot lets go, the
            // connection holds it until its send ends.
            slot.response_large = null;
            // The slot is let go before its answer is sent, as a
            // native page's (`encode_and_respond`).
            assert(server.commit_dispatch_entered);
            server.commit_dispatch_completed = true;
            server.pipeline_reset(slot);
            if (constants.verify) assert(!server.connection_dispatched(conn));
            if (buffer) |large| {
                server.responded(conn, conn.set_response_large(
                    large,
                    response.offset,
                    response.len,
                    response.after,
                ));
            } else {
                server.respond(conn, response.offset, response.len, response.after);
            }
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
            // Pair: `init` gave each slot its own memory, and nothing moves it.
            const memory = &server.pipeline_slot_memory[idx];
            assert(slot.msg_memory == &memory.message);
            assert(slot.sidecar.declarations_buf == &memory.sidecar.declarations);
            assert(slot.sidecar.handle_buf == &memory.sidecar.handle);
            // Lock is always free at reset time (acquire/release are
            // bracketed within commit_handle / commit_execute_writes).
            assert(server.handle_lock == null);
            // The one place the turn is given back, but for a dropped
            // guess (`shm_on_rerouted`): written or abandoned, this
            // slot's mutation is over. Whoever reset the slot wakes
            // the next (`drain_after_dispatch`, or `tick`).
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
            // committed was let go by `cancel_slot`, whatever let it go:
            // its dispatch was decided once, there, and no slot serves it.
            if (slot.sidecar.worker_completes_op != 0) {
                assert(slot.kind == .submitted);
                if (!slot.sidecar.worker_committed) {
                    const dispatch = server.pending_index.find(worker_completes(slot)).?;
                    assert(dispatch.state == .ended);
                    assert(!dispatch.in_slot);
                }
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
            if (slot.stream != null) StreamRenders.stream_release(server, slot);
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
        // The socket bus delivers a process's frames via on_frame_fn:
        // its READY, and after it nothing. The answers to CALLs come
        // through shared memory (`poll_shm`), the socket's close tells
        // of the process's end (`sidecar_on_close`).
        // =============================================================

        /// Called by the sidecar bus when a frame is received.
        /// Two modes:
        /// - Before handshake: expects READY frame. Validates version
        ///   and operation registry.
        ///   Marks connection ready.
        /// - After handshake: any frame is a protocol violation, and the
        ///   connection is ended.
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
            // A process says one thing on its socket, its READY: a
            // request process answers each CALL in its shared-memory
            // slot (`shm_on_frame`, from `poll_responses`), a worker
            // process its run in the worker region (`poll_completions`).
            // Anything after is a violation, whatever it holds. A
            // RESULT here is never taken for the answer to a CALL: that
            // CALL is still out in its slot, the slot still its
            // process's, and the process may yet answer it there; read
            // here, its request would go on to a second trip on that
            // slot, or be refused and its slot held while the CALL is
            // out. The connection is ended instead, and the kill asked:
            // what the process held ends as at any process's end, at
            // its close (`sidecar_on_close`): its requests fail, nothing
            // applied, and under rule H a slot whose CALL it has not
            // finished (`done`) stays held for it, until its reap or,
            // for a server that supervises nothing, until it finishes
            // that CALL (`ShmBus.process_gone`, `gone_finished`).
            log.mark.warn("sidecar: {s} process 0x{x} on slot {d} sent a frame of " ++
                "{d} bytes on its socket after READY: a violation. Its connection is " ++
                "ended", .{ @tagName(channel.role), channel.process, connection_index, frame.len });
            Processes.terminate_sidecar_connection(server, connection_index);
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
            // Not a transient: the launch line wraps the process, and
            // every process it starts would be refused the same way.
            if (!Processes.sidecar_ready_child(server, connection_index, ready)) {
                Processes.stop_ask(server, .sidecar_not_child);
                server.sidecar_bus.terminate_connection(connection_index);
                return;
            }
            server.sidecar_channels[connection_index] = .{
                .ready = true,
                .process = ready.process,
                .handlers_fingerprint = ready.handlers_fingerprint,
                .role = ready.role,
            };
            assert(server.sidecar_channels[connection_index].ready);
            // Pair with `Processes.sidecar_ready_attested`: a process
            // its supervisor started, from that process's group.
            if (server.supervised.enabled) {
                const process = server.supervised.of_id(ready.process).?;
                const connection = &server.sidecar_bus.connections[connection_index];
                assert(process.group == connection.peer_group.?);
                assert(process.group == connection.peer_pid.?);
            }
            // A worker process is idle until given a run: it holds no
            // entry from a process that had its id before (ids are
            // distinct among the ready, and a close frees its entries).
            if (ready.role == .worker) assert(server.worker_dispatch.idle(ready.process));
            // Other code may record what the old could not.
            if (ready.role == .requests) Workers.held_release(server, ready.handlers_fingerprint);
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
        /// none or taken, a process the server did not start or could not
        /// kill (`Processes.sidecar_ready_attested`), or one more process
        /// than its role may have.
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
            if (!Processes.sidecar_ready_attested(server, connection_index, ready)) return true;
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
            const reaped_ended = server.sidecar_channels[connection_index].reaped;
            if (reaped_ended) assert(process_ended != 0);
            // Its kill is asked, and a request process's slots held until
            // its reap, before the reset below forgets its id, and before
            // the cancels and its run's end below would give its slots
            // back.
            if (process_ended != 0) Processes.sidecar_process_closed(server, connection_index);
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
            // Before the drains, so that what it gives back is there for
            // them.
            if (reaped_ended) Processes.sidecar_reaped_closed(server, process_ended);
            // As many drains as slots freed, as when each cancel
            // drained for itself.
            for (0..cancelled) |_| server.drain_after_dispatch();
        }

        /// Whether a kill asked waits to be taken (`sidecar_kill_take`).
        pub fn sidecar_kill_waits(server: *const Server) bool {
            for (server.sidecar_kills) |kill| {
                if (kill != null) return true;
            }
            return false;
        }

        /// A sidecar process to kill, taken off the record; null when
        /// none is left. The caller kills it (main.zig): the server
        /// sends no worker run until every kill is taken
        /// (`Workers.dispatch_pending_workers`), and `tick` asserts that
        /// all were taken before it runs again.
        pub fn sidecar_kill_take(server: *Server) ?u64 {
            for (&server.sidecar_kills) |*kill| {
                const process = kill.* orelse continue;
                assert(process != 0);
                assert(server.supervised.enabled);
                kill.* = null;
                return process;
            }
            return null;
        }

        /// Sidecar response timeout — give up on the process if a CALL
        /// of the shared memory has been out to it for too long: from
        /// its publish, per bus slot (`ShmBus.overdue`), whether the
        /// request still waits for it or gave it up. A stuck handler
        /// (infinite loop, deadlocked await, long GC) holds the slot
        /// under rule H until its process stores `done` or is reaped:
        /// at the limit its process is killed and its connection closed
        /// (`terminate_sidecar_connection`), and its slots stay out of
        /// use until the reap. A request that still waits gets its
        /// failure page from on_close, nothing applied.
        /// The connection closed is the one of the process the CALL was
        /// given to: a process that answers is not cut off for one that
        /// does not.
        fn timeout_sidecar_response(server: *Server) void {
            if (!server.sidecar_bus_wired) return;
            comptime assert(sidecar_response_timeout_ticks > 0);
            const bus = &server.shm_bus;
            for (0..pipeline_slots_max) |index| {
                const bus_index: u8 = @intCast(index);
                if (!bus.overdue(bus_index, sidecar_response_timeout_ticks)) continue;
                const process = bus.owners[bus_index];
                const connection_index = server.channel_of_process(process) orelse continue;
                // One whose connection is already being ended: its close,
                // read later, makes the slot gone.
                if (!server.sidecar_channels[connection_index].ready) continue;
                if (bus.call_outstanding[bus_index]) {
                    const slot = &server.pipeline_slots[bus_index];
                    assert(slot.stage == .handle_pending or slot.stage == .route_prefetch_pending);
                    assert(slot.channel == &server.sidecar_channels[connection_index]);
                    const fmt = "ref={x:0>32}: sidecar: response timeout " ++
                        "({d} ticks, stage={s}, op={s}), terminating";
                    log.warn(fmt, .{
                        slot.reference,
                        sidecar_response_timeout_ticks,
                        @tagName(slot.stage),
                        @tagName(slot.sidecar.operation),
                    });
                    // A stream's render: its operation is paused from
                    // now, before the close lets another channel take a
                    // render of it (`Streams.render_time_limit`).
                    if (slot.stream) |stream| StreamRenders.stream_time_limit(server, stream);
                    Failures.time_limit_pass(server, slot);
                } else {
                    log.mark.warn("sidecar: slot {d}: process 0x{x} has not finished a CALL " ++
                        "given up {d} ticks ago: its process is killed, and the slot held " ++
                        "until its reap", .{ bus_index, process, sidecar_response_timeout_ticks });
                }
                Processes.terminate_sidecar_connection(server, connection_index);
                return;
            }
        }

        /// The connection whose paired process is `process`, if any.
        fn channel_of_process(server: *const Server, process: u64) ?u8 {
            assert(process != 0);
            for (&server.sidecar_channels, 0..) |*channel, index| {
                if (channel.process == process) return @intCast(index);
            }
            return null;
        }

        /// Answer every request that has waited past its deadline
        /// (`constants.request_deadline_ms`) before its last CALL was
        /// sent, nothing applied: a connection waiting for a slot or a
        /// sidecar's handshake, one waiting for the mutation turn, and a
        /// two-trip mutation's slot waiting for it after its route. A
        /// request whose CALL is out is bounded by the CALL's own limit.
        fn request_deadline_check(server: *Server) void {
            assert(!server.commit_dispatch_entered);
            server.waiting_expire(&server.suspended_head, &server.suspended_tail);
            server.waiting_expire(&server.mutation_waiting_head, &server.mutation_waiting_tail);
            for (server.pipeline_slots) |*slot| {
                if (slot.stage != .execute_route_prefetch) continue;
                // A submitted operation waits for the turn too: it has
                // no client to answer, and its worker's dispatch waits.
                if (slot.kind != .request) continue;
                const conn = slot.connection.?;
                if (!server.deadline_passed(conn)) continue;
                log.mark.warn("ref={x:0>32}: request deadline: waited {d} ticks for the " ++
                    "mutation turn after its route, op={s}", .{
                    slot.reference,
                    server.tick_count -% conn.dispatched_tick,
                    @tagName(slot.sidecar.operation),
                });
                server.cancel_slot(slot, .out_of_dispatch, .nothing_applied, .{
                    .cause = .request_deadline,
                });
            }
        }

        fn deadline_passed(server: *const Server, conn: *const Connection) bool {
            assert(conn.identity != null);
            return server.tick_count -% conn.dispatched_tick >= constants.request_deadline_ticks;
        }

        /// Take the connections past their deadline out of a queue of
        /// waiting connections (`suspended_*` or `mutation_waiting_*`),
        /// and answer them: nothing applied, no slot to record it in.
        fn waiting_expire(server: *Server, head: *?*Connection, tail: *?*Connection) void {
            assert((head.* == null) == (tail.* == null));
            var previous: ?*Connection = null;
            var next = head.*;
            while (next) |conn| {
                next = conn.active_next;
                // Nothing closes a connection that waits
                // (`Connection.waiting`).
                assert(conn.state == .ready);
                assert(conn.waiting != .none);
                if (!server.deadline_passed(conn)) {
                    previous = conn;
                    continue;
                }
                if (previous) |before| before.active_next = next else head.* = next;
                if (tail.* == conn) tail.* = previous;
                conn.active_next = null;
                conn.waiting = .none;
                const waited = server.tick_count -% conn.dispatched_tick;
                log.mark.warn("request deadline: waited {d} ticks for a slot, a sidecar or " ++
                    "the mutation turn fd={d}", .{ waited, conn.fd });
                server.tracer.count(
                    .{ .requests_by_failure = .{ .outcome = .nothing_applied } },
                    1,
                );
                StreamRenders.request_failure_respond(server, conn, .nothing_applied, .none, null);
            }
            assert((head.* == null) == (tail.* == null));
        }

        fn log_metrics(server: *Server) void {
            comptime assert(metrics_interval_ticks > 0);
            if (server.tick_count % metrics_interval_ticks != 0) return;
            Workers.log_off_report(server);
            Workers.held_report(server);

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
                    .sending, .sending_file => connections_sending += 1,
                    .refusing, .streaming, .ending, .closing, .free => {},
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

        /// Answer a request no route takes, or whose route declined it,
        /// and close: the engine's notice "This could not be done" to the
        /// engine's call (`server_answers.zig`); to anything else the
        /// plain answer.
        fn unmapped_respond(server: *Server, conn: *Connection) void {
            switch (conn.client()) {
                .engine_call, .engine_stream => {
                    return Answers.notice_respond(server, conn, .not_done);
                },
                .navigation => {},
            }
            const resp = unmapped_response(conn);
            server.respond(conn, resp.offset, resp.len, .close);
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
        /// one for the request's kind (`Connection.client`), known
        /// since it was parsed, before anything could answer.
        ///
        /// Its cookie: `session` only for writes saved and not shown,
        /// where the session change committed with them; a request
        /// that failed changes no session. A new visitor gets its
        /// cookie on any of them, as on a handler's page: its identity
        /// was resolved before anything could fail (`try_dispatch`).
        /// The page carries the request's `reference` when it held a
        /// slot; one answered before it did has none. `words`: what it
        /// says beyond its outcome (`failure_page.Words`).
        pub fn failure_respond(
            server: *Server,
            conn: *Connection,
            outcome: failure_page.Outcome,
            words: failure_page.Words,
            session: App.SessionChange,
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
                words,
                conn.client(),
                if (cookie_header.len > 0) cookie_header.slice() else null,
                StreamRenders.poll_retry(server, conn),
                reference,
            );
            assert(len > 0);
            server.respond(conn, 0, len, .close);
        }

        /// The session change a slot's handle answered, for the page
        /// of writes saved and not shown: a native handle's
        /// (`pipeline_resp`), else a sidecar's.
        fn slot_session(slot: *const PipelineSlot) App.SessionChange {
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
            session: App.SessionChange,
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

        /// Waiting is a state: each queue holds exactly the connections
        /// whose `waiting` names it, each once.
        fn invariants_waiting(server: *const Server) void {
            var waiting_slot: u32 = 0;
            var waiting_turn: u32 = 0;
            for (server.connections) |*conn| switch (conn.waiting) {
                .none => {},
                .slot => waiting_slot += 1,
                .mutation_turn => waiting_turn += 1,
            };
            const queues = [_]struct { ?*Connection, ?*Connection, Connection.Waiting, u32 }{
                .{ server.suspended_head, server.suspended_tail, .slot, waiting_slot },
                .{
                    server.mutation_waiting_head,
                    server.mutation_waiting_tail,
                    .mutation_turn,
                    waiting_turn,
                },
            };
            for (queues) |queue| {
                var count: u32 = 0;
                var last: ?*Connection = null;
                var next = queue[0];
                while (next) |conn| : (next = conn.active_next) {
                    assert(conn.waiting == queue[2]);
                    last = conn;
                    count += 1;
                    assert(count <= connections_max);
                }
                assert(last == queue[1]);
                assert(count == queue[3]);
            }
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
            server.invariants_waiting();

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
                    assert(!slot.msg_set);
                    assert(slot.sidecar.handle_len == 0);
                    assert(slot.sidecar.declarations_len == 0);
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
            server.supervised.invariants();
            for (&server.sidecar_channels) |*channel| {
                // A process given up on is not given work.
                if (channel.kill_asked) assert(!channel.ready);
                // A worker process is paired only by a server that
                // supervises it (`Processes.sidecar_ready_attested`).
                if (channel.role == .worker and channel.process != 0) {
                    assert(server.supervised.enabled);
                }
                if (channel.kill_asked) assert(server.supervised.enabled);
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
                    // `.ending`: ended while it rendered, its last
                    // chunk not yet taken by its client's socket.
                    assert(conn.state == .streaming or conn.state == .ending or
                        conn.state == .closing);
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
                    assert(slot.sidecar.worker_attempt >= 1);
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
