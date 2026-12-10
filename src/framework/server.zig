const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const http = @import("http.zig");
const failure_page = @import("failure_page.zig");
const ConnectionType = @import("connection.zig").ConnectionType;
const ResponsePool = @import("response_pool.zig").ResponsePool;
const Time = @import("time.zig").Time;
const constants = @import("constants.zig");
const marks = @import("marks.zig");
const WorkerOutcome = @import("protocol.zig").WorkerOutcome;
const fw_worker = @import("worker.zig");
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
const SidecarChannel = struct {
    ready: bool = false,
    /// The sidecar process on this connection, by the id it gave in
    /// READY; 0 while not ready. A worker is given to a process by
    /// this id, and the id is what tells the server which workers a
    /// connection that closed took with it.
    process: u64 = 0,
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
        // Message must have .operation field and .set_credential method.
        assert(@hasField(App.Message, "operation"));
        assert(@hasDecl(App.Message, "set_credential"));
        // Operation must have .is_mutation() — framework uses it for WAL decisions.
        assert(@hasDecl(App.Operation, "is_mutation"));
    }

    const Connection = ConnectionType(IO, App.request_body_max);
    const HandleRender = @import("sidecar_dispatch.zig").HandleRenderType(App.body_max);
    // Resolved Handlers — native or sidecar, selected at comptime.
    // Handlers are per-slot on the server. The SM doesn't see handlers.
    const Handlers = App.HandlersForType(Storage, IO);
    const Wal = App.Wal;

    // Socket bus — control plane for sidecar READY handshake and
    // lifecycle detection. No data frames — all traffic is SHM.
    const SidecarBus = blk: {
        const mbus = @import("message_bus.zig");
        const proto = @import("protocol.zig");
        const slots_per_conn: u16 =
            (@as(u16, constants.pipeline_slots_max) + App.sidecar_count - 1) /
            App.sidecar_count;
        const raw_queue: u16 = slots_per_conn * (1 + proto.queries_max);
        break :blk mbus.MessageBusType(IO, .{
            .send_queue_max = if (raw_queue > 255) 255 else @intCast(raw_queue),
            .frame_max = proto.frame_max,
            .connections_max = App.sidecar_count,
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
        assert(@hasDecl(StateMachine, "resolve_credential"));
        assert(@hasField(StateMachine, "secret_key"));
        assert(@hasField(StateMachine, "now"));
    }

    return struct {
        const Server = @This();

        pub const connections_max = constants.connections_max;

        /// Number of pipeline slots — one per sidecar connection.
        /// Native handlers (no sidecar) use 1 slot (synchronous).
        /// Sidecar handlers use N slots (one per bus connection).
        pub const pipeline_slots_max: u8 = slots_max;

        comptime {
            assert(connections_max <= std.math.maxInt(u32));
            assert(pipeline_slots_max >= 1);
        }

        /// The most bytes of a handle answer: the data of a handle
        /// RESULT (status, session action, writes, dispatches, page),
        /// as `parse_combined_result_into_slot` copies it into a slot.
        ///
        /// What it bounds: the four parts together, in one budget with
        /// no fixed shares. A RESULT is at most `protocol.frame_max`
        /// (262,144) bytes, its data that minus the tag, request id and
        /// flag (`protocol.result_prefix_size`, 10): 262,134. Sized to
        /// the frame, not to a sum of per-part limits, so whatever a
        /// bus can deliver fits whole and is never cut.
        ///
        /// What an answer over it gets: it cannot be sent. The sidecar
        /// cannot build a RESULT over `frame_max` (its result buffer is
        /// the frame), and the buses refuse a longer frame
        /// (`shm_bus.check_response`, `message_bus` on its length).
        /// Each part is held to its own limit when the server reads
        /// the RESULT (writes, SQL, dispatches, the page), and the
        /// answer refused whole when one is over; the SDK checks them
        /// at the call as well (`packages/ts/src/answer.ts`).
        ///
        /// What it costs: these bytes in every pipeline slot (the
        /// slot's `handle_buf`), 1,048,536 at the default 4 slots and
        /// 8,388,288 (8 MiB) at the most a build allows, 32. On the
        /// heap, allocated once at startup (`pipeline_slots`).
        pub const handle_answer_max: u32 = proto_limits.frame_max - proto_limits.result_prefix_size;
        const proto_limits = @import("protocol.zig");

        comptime {
            assert(handle_answer_max == 262_134);
            // Whatever a bus delivers fits: a shared-memory slot holds
            // at most `frame_max` bytes of RESULT, and so does a frame
            // of the control socket (`sidecar_on_frame`).
            const shm_response = @FieldType(ShmBus.SlotPair, "response");
            assert(@sizeOf(shm_response) - proto_limits.result_prefix_size <= handle_answer_max);
            const socket_frame_max = SidecarBus.Connection.buf_max -
                SidecarBus.Connection.frame_header_size;
            assert(socket_frame_max - proto_limits.result_prefix_size <= handle_answer_max);
            // A log entry holds the writes and dispatches of any answer.
            assert(handle_answer_max <= @import("wal.zig").body_max);
        }

        // CommitStage lives at file scope (above `pub fn ServerType`)
        // so trace_event.zig imports it directly. See top of this file.

        const PipelineResponse = App.PipelineResponse;

        /// Per-slot sidecar state — comptime-empty in pure-native deployments.
        /// Validity is encoded in `slot.stage` (per Decision Q1 revised:
        /// stage-encoded validity, not tagged-union variant). Sidecar
        /// stages (`handle_pending`, `route_prefetch_pending`,
        /// `execute_writes`, also `handle` and `render` for sidecar ops)
        /// imply the sidecar fields are populated; pair assertions at use
        /// sites verify.
        ///
        /// Buffers (`declarations_buf`, `handle_buf`) live at stable addresses
        /// inside the slot, which lives in the fixed `pipeline_slots`
        /// array. Slices are NOT stored — offset+length integer pairs
        /// + accessor methods compute slices on demand against the
        /// stable buffer (avoids slice invalidation that would break a
        /// tagged-union storage model).
        const SidecarSlot = struct {
            request_id: u64 = 0,
            sequence: u32 = 0,
            operation: App.Operation = .root,
            is_mutation: bool = false,

            /// The handle_render CALL in flight carried the request's
            /// method and path for the sidecar to run the handler's
            /// `route` on. Only then may its RESULT be `route_declined`
            /// or `rerouted`.
            route_requested: bool = false,

            /// Worker completion: WAL op of the dispatch this slot
            /// completes. 0 = normal HTTP request. Non-zero = worker
            /// completion: `commit_execute_writes` records a WAL
            /// completion entry and resolves the pending index.
            worker_completes_op: u64 = 0,
            /// With `worker_completes_op`: which of that entry's
            /// dispatches (`worker_completes`).
            worker_completes_index: u8 = 0,
            /// Worker completion: the worker entry that holds the result
            /// this slot's handler was given, until that is decided:
            /// released when the completion commits, delivered again or
            /// given up as dead when it does not (`pipeline_reset`).
            worker_entry: ?u8 = null,

            /// A two-trip prefetch's declarations, as its route result
            /// carried them after the body: checked whole when the
            /// RESULT was read (`declarations_check`), kept here while
            /// the request may wait for the mutation turn, and run from
            /// here (`commit_execute_route_prefetch`). Of
            /// `protocol.declarations_max` bytes, which says why.
            declarations_buf: [@import("protocol.zig").declarations_max]u8 = undefined,
            declarations_len: u32 = 0,
            /// The handle answer, as its RESULT carried it: copied
            /// whole (`handle_len` bytes) and parsed in place, so the
            /// writes, the dispatches and the page are slices of it
            /// (the offsets below). Of `handle_answer_max` bytes: every
            /// RESULT a bus delivers fits, and nothing is cut. The
            /// four parts share it with no fixed shares: one answer
            /// may be nearly all page, another nearly all writes.
            handle_buf: [handle_answer_max]u8 = undefined,
            handle_len: u32 = 0,

            /// Parsed handle-result scalars.
            handle_status: App.Status = .ok,
            handle_session_action: App.SessionAction = .none,
            handle_write_count: u8 = 0,
            handle_dispatch_count: u8 = 0,
            body_len: u16 = 0,

            /// Slice-via-offset fields. Compute slice on demand against
            /// the stable buffer — never store slice values in the
            /// struct (would invalidate on any struct copy). 32 bits:
            /// `handle_answer_max` is past 16.
            handle_writes_offset: u32 = 0,
            handle_writes_len: u32 = 0,
            handle_dispatches_offset: u32 = 0,
            handle_dispatches_len: u32 = 0,
            html_offset: u32 = 0,
            html_len: u32 = 0,

            comptime {
                assert(handle_answer_max <= std.math.maxInt(u32));
            }

            pub fn handle_writes(self: *const SidecarSlot) []const u8 {
                assert(self.handle_writes_offset + self.handle_writes_len <= self.handle_len);
                return self.handle_buf[self.handle_writes_offset..][0..self.handle_writes_len];
            }
            pub fn handle_dispatches(self: *const SidecarSlot) []const u8 {
                const off = self.handle_dispatches_offset;
                assert(off + self.handle_dispatches_len <= self.handle_len);
                return self.handle_buf[off..][0..self.handle_dispatches_len];
            }
            pub fn html(self: *const SidecarSlot) []const u8 {
                assert(self.html_offset + self.html_len <= self.handle_len);
                return self.handle_buf[self.html_offset..][0..self.html_len];
            }
        };

        /// Pipeline slot — owns all per-request state for one in-flight pipeline.
        /// A sidecar serves any number of slots at once (see
        /// `SidecarChannel`). A native operation finishes within the
        /// dispatch that started it, so it never holds a slot across ticks.
        const PipelineSlot = struct {
            stage: CommitStage = .idle,
            /// Which connection is currently in the pipeline.
            connection: ?*Connection = null,
            /// The message being processed — stored across ticks for async.
            msg: ?App.Message = null,
            /// Pipeline response from handle stage — persists to render stage.
            pipeline_resp: ?PipelineResponse = null,
            /// Prefetch cache — persists from prefetch to render. Set by
            /// native ops; sidecar ops use `slot.sidecar` instead.
            cache: ?Handlers.Cache = null,
            /// Auth identity — persists from prefetch to render.
            identity: ?App.PrefetchIdentity = null,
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

            /// Reset pipeline state to idle. Uses struct default init —
            /// total by construction, can't miss a field when new ones are added.
            /// A buffer the slot holds is given back first (`pipeline_reset`).
            fn reset(slot: *PipelineSlot) void {
                assert(slot.response_large == null);
                slot.* = .{};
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
        sidecar_channels: [App.sidecar_count]SidecarChannel =
            .{@as(SidecarChannel, .{})} ** App.sidecar_count,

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
                if (channel.ready) return true;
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
            for (0..App.sidecar_count) |i| {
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

            return Server{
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
            };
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

            if (native_route(parsed.method, parsed.path)) |route_result| {
                const handlers_gen = App.handler_dispatch;
                const op = route_result.operation;
                const is_sidecar_op = switch (op) {
                    inline else => |comptime_op| handlers_gen.is_sidecar_operation(comptime_op),
                };
                if (is_sidecar_op) {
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
            slot.connection = conn;
            server.commit_dispatch(slot);
        }

        // =============================================================
        // SHM dispatch — 1-RT/2-RT pipelined protocol (slot-based)
        // =============================================================

        const project_shapes = @import("project.zig");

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
                failure_respond(conn, .nothing_applied);
                return;
            }

            const slot = server.acquire_idle_slot() orelse {
                if (server.all_sidecar_slots_stuck()) {
                    failure_respond(conn, .nothing_applied);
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

            slot.connection = conn;
            slot.channel = channel;
            slot.pending_since = server.tick_count;

            // 1-RT path: native route + prefetch SQL + combined CALL.
            switch (server.try_dispatch_1rt_slot(
                slot,
                route,
                parsed.method,
                parsed.path,
                parsed.body,
            )) {
                .sent => return,
                .mutation_turn_taken => {
                    // Nothing was read or sent. Give the slot to a
                    // read; this request is re-dispatched when the
                    // turn is free.
                    slot.reset();
                    server.mutation_wait(conn);
                    return;
                },
                .two_trips => {},
            }

            // 2-RT fallback: send route_prefetch CALL to sidecar.
            if (!server.send_route_prefetch_for_slot(
                slot,
                parsed.method,
                parsed.path,
                parsed.body,
            )) {
                // slot.reset() clears slot.channel, which is the
                // implicit release — no explicit channel-release call.
                slot.reset();
                server.suspend_connection(conn);
                return;
            }
            slot.stage = .route_prefetch_pending;
            server.tracer.start(.{ .pipeline_stage = .{
                .stage = .route_prefetch_pending,
                .slot = server.slot_index(slot),
                .op = null,
            } });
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
            const prefetch_result = execute_prefetch_queries(
                server.state_machine.storage,
                spec,
                &msg,
                &route_result.path_params,
                body,
                &rows_buf,
                &params_buf,
            ) orelse {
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
        fn send_combined_for_slot(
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
            // A request's CALL. A worker completion has its own
            // (`send_worker_completion_for_slot`).
            assert(slot.connection != null);
            assert(slot.sidecar.worker_completes_op == 0);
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
            const frame_len = HandleRender.build_frame(
                slot_buf,
                request_id,
                @intFromEnum(msg.operation),
                msg.id,
                route,
                body,
                rows_data,
                row_set_count,
            );
            bus.finalize_slot_send(slot_idx, @intCast(frame_len), slot.channel.?.process);

            slot.msg = msg;
            slot.sidecar.route_requested = route != null;
            slot.sidecar.request_id = request_id;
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

        /// Send the CALL that runs a worker operation's handle and
        /// render, now that its worker has ended. Its RESULT is a
        /// handle_render RESULT, so from `.handle_pending` on the slot
        /// goes the way a request's does.
        fn send_worker_completion_for_slot(
            server: *Server,
            slot: *PipelineSlot,
            msg: App.Message,
            outcome: WorkerOutcome,
            body: []const u8,
        ) bool {
            assert(slot.stage == .idle);
            assert(slot.connection == null);
            assert(slot.sidecar.worker_completes_op != 0);
            assert(slot.sidecar.worker_entry != null);
            assert(!slot.sidecar.route_requested);
            assert(msg.operation.is_worker());
            assert(body.len <= constants.worker_result_max);
            if (msg.operation.is_mutation()) assert(server.mutation_turn == null);

            const sd = @import("sidecar_dispatch.zig");
            if (!server.shm_bus.ready) return false;
            const bus = &server.shm_bus;
            const slot_idx = server.slot_index(slot);
            const slot_buf = bus.get_slot_request_buf(slot_idx) orelse return false;

            const request_id = server.sidecar_next_request_id;
            server.sidecar_next_request_id +%= 1;

            const frame_len = sd.build_worker_completion_frame(
                slot_buf,
                request_id,
                @intFromEnum(msg.operation),
                msg.id,
                outcome,
                body,
            );
            bus.finalize_slot_send(slot_idx, @intCast(frame_len), slot.channel.?.process);

            slot.msg = msg;
            slot.sidecar.request_id = request_id;
            slot.sidecar.operation = msg.operation;
            slot.sidecar.sequence = server.sidecar_next_sequence;
            server.sidecar_next_sequence +%= 1;
            slot.sidecar.is_mutation = msg.operation.is_mutation();
            if (slot.sidecar.is_mutation) server.mutation_turn = slot_idx;
            slot.stage = .handle_pending;
            server.tracer.start(.{ .pipeline_stage = .{
                .stage = .handle_pending,
                .slot = slot_idx,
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
            const args_max = 1 + 2 + http.max_header_size + 2 + App.request_body_max;
            var args_buf: [args_max]u8 = undefined;
            var pos: usize = 0;

            args_buf[pos] = @intFromEnum(method);
            pos += 1;
            std.mem.writeInt(u16, args_buf[pos..][0..2], @intCast(path.len), .big);
            pos += 2;
            stdx.copy_disjoint(.exact, u8, args_buf[pos..][0..path.len], path);
            pos += path.len;
            std.mem.writeInt(u16, args_buf[pos..][0..2], @intCast(body.len), .big);
            pos += 2;
            if (body.len > 0) {
                stdx.copy_disjoint(.exact, u8, args_buf[pos..][0..body.len], body);
                pos += body.len;
            }

            const request_id = server.sidecar_next_request_id;
            server.sidecar_next_request_id +%= 1;
            const slot_idx = server.slot_index(slot);

            const sd = @import("sidecar_dispatch.zig");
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
        /// table. Pure pattern matching — no handler logic.
        fn native_route(method: http.Method, path: []const u8) ?RouteMatch {
            assert(path.len > 0);
            assert(path[0] == '/');
            const parse = @import("parse.zig");
            const query_sep = std.mem.indexOfScalar(u8, path, '?');
            const clean_path = if (query_sep) |q| path[0..q] else path;

            inline for (App.routes) |route| {
                if (method == route.method) {
                    if (parse.match_route(clean_path, route.pattern)) |path_params| {
                        var matched_id: u128 = 0;
                        for (
                            path_params.keys[0..path_params.len],
                            path_params.values[0..path_params.len],
                        ) |k, v| {
                            if (std.mem.eql(u8, k, "id")) {
                                matched_id = stdx.parse_uuid(v) orelse 0;
                            }
                        }
                        return .{
                            .operation = route.operation,
                            .id = matched_id,
                            .path_params = path_params,
                        };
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
        fn execute_prefetch_queries(
            storage: *Storage,
            spec: *const project_shapes.PrefetchSpec,
            msg: *const App.Message,
            path_params: *const @import("parse.zig").RouteParams,
            body: []const u8,
            rows_buf: *[HandleRender.rows_max]u8,
            params_buf: *[@import("sidecar_dispatch.zig").handle_render_params_max]u8,
        ) ?struct { rows_len: usize, row_set_count: u8, params_len: usize } {
            assert(spec.queries.len <= std.math.maxInt(u8));
            var rows_pos: usize = 0;
            const row_set_count: u8 = @intCast(spec.queries.len);
            params_buf[0] = row_set_count;
            var params_pos: usize = 1;

            for (spec.queries) |query| {
                var param_buf: [4096]u8 = undefined;
                const params = assemble_query_params(
                    query.params,
                    msg,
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
                    log.mark.warn("1-RT: prefetch query failed: .{s}: \"{s}\" (params={d}), " ++
                        "its rows given {d} of the CALL's {d} bytes. Falling back to two " ++
                        "round trips.", .{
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

        /// Assemble binary wire-format params for a prefetch query, from
        /// where the scanner says `route` takes each (see "Following
        /// `route`" in annotation_scanner.zig). Returns the param count
        /// and total byte length in param_buf, or null if they do not
        /// fit: a path or body value can be as long as the request.
        fn assemble_query_params(
            params: []const project_shapes.ParamSpec,
            msg: *const App.Message,
            path_params: *const @import("parse.zig").RouteParams,
            body: []const u8,
            param_buf: *[4096]u8,
        ) ?struct { len: usize, count: u8 } {
            assert(msg.operation != .root);
            const proto = @import("protocol.zig");
            const id_zero = "0" ** 32;
            var pos: usize = 0;
            var count: u8 = 0;

            for (params) |p| {
                switch (p.source) {
                    .id => {
                        // CLAUDE.md: no std.fmt in hot paths.
                        // stdx.write_uuid_to_buf has a comptime roundtrip
                        // self-test against parse_uuid; ~100x faster than
                        // std.fmt.bufPrint("{x:0>32}", ...) on ReleaseFast.
                        var id_hex: [32]u8 = undefined;
                        stdx.write_uuid_to_buf(&id_hex, msg.id);
                        pos = param_write_text(param_buf, pos, &id_hex) orelse return null;
                    },
                    .zero_id => {
                        pos = param_write_text(param_buf, pos, id_zero) orelse return null;
                    },
                    .path_param => {
                        // The route table and this one are generated
                        // separately; a name the pattern lacks is NULL,
                        // which the sidecar then refuses.
                        pos = if (path_params.get(p.field)) |value|
                            param_write_text(param_buf, pos, value) orelse return null
                        else
                            param_write_null(param_buf, pos) orelse return null;
                    },
                    .body_field => {
                        const found = json_extract_string(body, p.field);
                        const value: ?[]const u8 = switch (p.absent) {
                            .null_value => found,
                            // `String(parsed.field || fallback)`: an
                            // empty string takes the fallback too.
                            .empty => found orelse "",
                            .zeros => if (found) |text|
                                (if (text.len == 0) id_zero else text)
                            else
                                id_zero,
                        };
                        pos = if (value) |text|
                            param_write_text(param_buf, pos, text) orelse return null
                        else
                            param_write_null(param_buf, pos) orelse return null;
                    },
                    .literal_int => {
                        if (pos + 9 > param_buf.len) return null;
                        param_buf[pos] = @intFromEnum(proto.TypeTag.integer);
                        std.mem.writeInt(i64, param_buf[pos + 1 ..][0..8], p.int_val, .little);
                        pos += 9;
                    },
                    .body_json_array => {
                        // Room for the header and at least "[".
                        if (pos + 3 >= param_buf.len) return null;
                        param_buf[pos] = @intFromEnum(proto.TypeTag.text);
                        if (build_json_array_param(
                            body,
                            p.field,
                            p.subfield,
                            param_buf[pos + 3 ..],
                        )) |json_val| {
                            std.mem.writeInt(
                                u16,
                                param_buf[pos + 1 ..][0..2],
                                @intCast(json_val.len),
                                .big,
                            );
                            pos += 3 + json_val.len;
                        } else {
                            // Not an array of objects: NULL, as the
                            // handler's own prefetch would not pass.
                            pos = param_write_null(param_buf, pos) orelse return null;
                        }
                    },
                    .none => continue,
                }
                count += 1;
            }

            return .{ .len = pos, .count = count };
        }

        /// Append a text param. Returns the new position, or null if it
        /// does not fit.
        fn param_write_text(param_buf: *[4096]u8, pos: usize, text: []const u8) ?usize {
            assert(pos <= param_buf.len);
            if (text.len > std.math.maxInt(u16)) return null;
            if (pos + 3 + text.len > param_buf.len) return null;
            param_buf[pos] = @intFromEnum(@import("protocol.zig").TypeTag.text);
            std.mem.writeInt(u16, param_buf[pos + 1 ..][0..2], @intCast(text.len), .big);
            stdx.copy_disjoint(.exact, u8, param_buf[pos + 3 ..][0..text.len], text);
            return pos + 3 + text.len;
        }

        fn param_write_null(param_buf: *[4096]u8, pos: usize) ?usize {
            assert(pos <= param_buf.len);
            if (pos + 1 > param_buf.len) return null;
            param_buf[pos] = @intFromEnum(@import("protocol.zig").TypeTag.null);
            return pos + 1;
        }

        /// Build a JSON array from a body field's array of objects.
        /// E.g. body=`{"items":[{"pid":"a"},{"pid":"b"}]}`,
        /// field="items", subfield="pid" → `["a","b"]`.
        /// Returns null on malformed input.
        fn build_json_array_param(
            body: []const u8,
            field: []const u8,
            subfield: []const u8,
            out_buf: []u8,
        ) ?[]const u8 {
            assert(field.len > 0);
            assert(subfield.len > 0);
            assert(out_buf.len > 0);
            if (body.len == 0) return null;

            // Build needles: "field": and "subfield":
            var needle_buf: [512]u8 = undefined;
            const fn_len = std.fmt.bufPrint(&needle_buf, "\"{s}\":", .{field}) catch return null;
            const sf_start = fn_len.len;
            const sf_needle = std.fmt.bufPrint(
                needle_buf[sf_start..],
                "\"{s}\":",
                .{subfield},
            ) catch return null;

            // Find "field":[ in body.
            var scan = (std.mem.indexOf(u8, body, fn_len) orelse return null) + fn_len.len;
            while (scan < body.len and body[scan] == ' ') scan += 1;
            if (scan >= body.len or body[scan] != '[') return null;
            scan += 1;

            // Output: ["val1","val2",...]
            var pos: usize = 0;
            if (out_buf.len == 0) return null;
            out_buf[pos] = '[';
            pos += 1;
            var first = true;

            while (scan < body.len and body[scan] != ']') {
                const sf_pos = std.mem.indexOfPos(u8, body, scan, sf_needle) orelse break;
                const val = extract_json_string_value(body, sf_pos + sf_needle.len) orelse {
                    scan = sf_pos + sf_needle.len + 1;
                    continue;
                };
                if (!first) {
                    if (pos >= out_buf.len) return null;
                    out_buf[pos] = ',';
                    pos += 1;
                }
                if (pos + 2 + val.len > out_buf.len) return null;
                out_buf[pos] = '"';
                stdx.copy_disjoint(.exact, u8, out_buf[pos + 1 ..][0..val.len], val);
                out_buf[pos + 1 + val.len] = '"';
                pos += 2 + val.len;
                first = false;
                scan = sf_pos + sf_needle.len + val.len + 2;
            }

            if (pos >= out_buf.len) return null;
            out_buf[pos] = ']';
            return out_buf[0 .. pos + 1];
        }

        /// Extract a quoted string value starting at a position in JSON.
        /// Skips whitespace, expects opening ", returns content up to closing ".
        fn extract_json_string_value(body: []const u8, start: usize) ?[]const u8 {
            assert(start <= body.len);
            var vpos = start;
            while (vpos < body.len and body[vpos] == ' ') vpos += 1;
            if (vpos >= body.len or body[vpos] != '"') return null;
            vpos += 1;
            const val_start = vpos;
            while (vpos < body.len) {
                if (body[vpos] == '"') break;
                if (body[vpos] == '\\') {
                    vpos += 1; // Skip escaped character.
                    if (vpos >= body.len) return null; // Unterminated escape.
                }
                vpos += 1;
            }
            if (vpos >= body.len) return null; // Unterminated string.
            return body[val_start..vpos];
        }

        /// One query declaration of a two-trip prefetch, read from the
        /// sidecar's RESULT. Slices into the slot's `declarations_buf`.
        const PrefetchDeclaration = struct {
            mode: @import("protocol.zig").QueryMode,
            sql: []const u8,
            params: []const u8,
            param_count: u8,
        };

        /// Read the declaration at `pos`:
        /// [mode][sql_len: u16 BE][sql][param_count][params], and move
        /// `pos` past it. An error when the bytes are not one: cut
        /// short, a mode that is not a `QueryMode`, or a parameter that
        /// runs past them (`Malformed`); or SQL that is empty or longer
        /// than `protocol.sql_max`, which never reaches the database.
        /// The sidecar's bytes are checked, not trusted.
        fn parse_prefetch_declaration(
            data: []const u8,
            pos: *usize,
        ) error{ Malformed, SqlEmpty, SqlTooLong }!PrefetchDeclaration {
            assert(pos.* <= data.len);
            const proto = @import("protocol.zig");

            if (pos.* >= data.len) return error.Malformed;
            const mode = std.meta.intToEnum(proto.QueryMode, data[pos.*]) catch
                return error.Malformed;
            pos.* += 1;
            if (pos.* + 2 > data.len) return error.Malformed;
            const sql_len = std.mem.readInt(u16, data[pos.*..][0..2], .big);
            pos.* += 2;
            if (sql_len == 0) return error.SqlEmpty;
            if (sql_len > proto.sql_max) return error.SqlTooLong;
            if (pos.* + sql_len > data.len) return error.Malformed;
            const sql = data[pos.*..][0..sql_len];
            pos.* += sql_len;
            if (pos.* >= data.len) return error.Malformed;
            const param_count = data[pos.*];
            pos.* += 1;

            const params_start = pos.*;
            pos.* = proto.skip_params(data, params_start, param_count) orelse
                return error.Malformed;
            assert(pos.* >= params_start);
            assert(pos.* <= data.len);
            return .{
                .mode = mode,
                .sql = sql,
                .params = data[params_start..pos.*],
                .param_count = param_count,
            };
        }

        /// Whether a two-trip prefetch's declarations, the part of its
        /// route result after the body, are ones the server runs:
        ///   [query_count:1][declarations...][key_count:1][keys...]
        /// at most `protocol.declarations_max` bytes, at most
        /// `protocol.queries_max` queries, each declaration whole with
        /// SQL of 1 to `protocol.sql_max` bytes, a key for each query
        /// (`declarations_keys_check`), and nothing after the keys.
        /// Logs what is wrong, naming the operation, the limit and the
        /// number, and answers false: the RESULT is refused whole.
        /// What passes is trusted when it runs
        /// (`commit_execute_route_prefetch`).
        fn declarations_check(op: App.Operation, data: []const u8) bool {
            const proto = @import("protocol.zig");
            if (data.len > proto.declarations_max) {
                log.mark.warn("route_prefetch: declarations of .{s} are {d} bytes, limit {d}", .{
                    @tagName(op), data.len, proto.declarations_max,
                });
                return false;
            }
            if (data.len == 0) {
                log.mark.warn("route_prefetch: .{s} has no query count", .{@tagName(op)});
                return false;
            }
            const query_count = data[0];
            if (query_count > proto.queries_max) {
                log.mark.warn("route_prefetch: .{s} declares {d} queries, limit {d}", .{
                    @tagName(op), query_count, proto.queries_max,
                });
                return false;
            }
            var modes: [proto.queries_max]proto.QueryMode = undefined;
            var pos: usize = 1;
            for (modes[0..query_count], 0..) |*mode, index| {
                const at = pos;
                const declaration = parse_prefetch_declaration(data, &pos) catch |err| {
                    switch (err) {
                        error.Malformed => log.mark.warn("route_prefetch: .{s} query {d}: " ++
                            "declaration malformed at byte {d} of {d}", .{
                            @tagName(op), index + 1, at, data.len,
                        }),
                        error.SqlEmpty => log.mark.warn("route_prefetch: .{s} query {d}: " ++
                            "has no SQL", .{ @tagName(op), index + 1 }),
                        // A declaration's SQL length is after its mode.
                        error.SqlTooLong => log.mark.warn("route_prefetch: .{s} query {d}: " ++
                            "SQL of {d} bytes, limit {d}", .{
                            @tagName(op),
                            index + 1,
                            std.mem.readInt(u16, data[at + 1 ..][0..2], .big),
                            proto.sql_max,
                        }),
                    }
                    return false;
                };
                mode.* = declaration.mode;
            }
            assert(pos <= data.len);
            return declarations_keys_check(op, data, pos, modes[0..query_count]);
        }

        /// The keys of a two-trip prefetch's declarations, from `start`:
        ///   [key_count:1] then per key [key_len:1][key][mode:1]
        /// The name `prefetch` returned each query under, in the order
        /// of the queries. The server does not read the names (the
        /// sidecar names the row sets by the build's list), but a key
        /// count that is not the query count, a key cut short, a mode
        /// that is not its query's, or bytes after the keys are a
        /// route result no correct sidecar sends: refused, as the
        /// handle answer is, not read around.
        fn declarations_keys_check(
            op: App.Operation,
            data: []const u8,
            start: usize,
            modes: []const @import("protocol.zig").QueryMode,
        ) bool {
            assert(start <= data.len);
            assert(modes.len <= @import("protocol.zig").queries_max);
            if (start == data.len or data[start] != modes.len) {
                log.mark.warn("route_prefetch: .{s} names {d} keys for {d} queries", .{
                    @tagName(op), if (start == data.len) 0 else data[start], modes.len,
                });
                return false;
            }
            var pos = start + 1;
            for (modes, 0..) |mode, index| {
                const key_len: usize = if (pos < data.len) data[pos] else 0;
                if (pos + 1 + key_len + 1 > data.len) {
                    log.mark.warn("route_prefetch: .{s} key {d}: keys cut short at byte " ++
                        "{d} of {d}", .{ @tagName(op), index + 1, pos, data.len });
                    return false;
                }
                pos += 1 + key_len;
                if (data[pos] != @intFromEnum(mode)) {
                    log.mark.warn("route_prefetch: .{s} key {d}: mode {d}, its query's {d}", .{
                        @tagName(op), index + 1, data[pos], @intFromEnum(mode),
                    });
                    return false;
                }
                pos += 1;
            }
            assert(pos <= data.len);
            if (pos != data.len) {
                log.mark.warn("route_prefetch: .{s}: {d} bytes after the keys", .{
                    @tagName(op), data.len - pos,
                });
                return false;
            }
            return true;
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
            const declaration = parse_prefetch_declaration(data, pos) catch unreachable;
            const result = server.state_machine.storage.query_raw(
                declaration.sql,
                declaration.params,
                declaration.param_count,
                declaration.mode,
                rows_buf[rows_pos.*..],
            );
            const rows = result orelse {
                log.mark.warn("prefetch query failed: .{s}: \"{s}\" (params={d}), its rows " ++
                    "given {d} of the CALL's {d} bytes. The request fails; the warning " ++
                    "before this one says why.", .{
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

        /// Minimal JSON string field extractor. Finds "field":"value" in body.
        /// No full parser — bounded scan, no allocations.
        fn json_extract_string(body: []const u8, field: []const u8) ?[]const u8 {
            assert(field.len > 0);
            // Search for "field":" pattern.
            var pos: usize = 0;
            while (pos + field.len + 4 < body.len) : (pos += 1) {
                if (body[pos] == '"' and
                    pos + 1 + field.len + 2 < body.len and
                    std.mem.eql(u8, body[pos + 1 ..][0..field.len], field) and
                    body[pos + 1 + field.len] == '"')
                {
                    // Found "field" — skip to value.
                    var vpos = pos + 1 + field.len + 1; // after closing "
                    // Skip : and whitespace.
                    while (vpos < body.len and (body[vpos] == ':' or body[vpos] == ' ')) vpos += 1;
                    if (vpos >= body.len or body[vpos] != '"') return null;
                    vpos += 1; // skip opening "
                    const val_start = vpos;
                    while (vpos < body.len and body[vpos] != '"') : (vpos += 1) {
                        if (body[vpos] == '\\') vpos += 1;
                    }
                    return body[val_start..vpos];
                }
            }
            return null;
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
        ) bool {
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
                    log.mark.warn("handler write failed: \"{s}\" (params={d}). The request " ++
                        "is rolled back. Check table names, column types and " ++
                        "constraints.", .{ sql, param_count });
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
            server.worker_dispatch.poll_completions(server.state_machine.storage);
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

            switch (result.flag) {
                .success => server.shm_on_success(slot, result.data),
                .failure => {
                    shm_failure_log(slot, result.data);
                    // A sidecar that sends this is alive, read the CALL,
                    // ran it and refused: a handler threw, the SDK
                    // refused a limit at the call, or the CALL made no
                    // sense to it. The same request fails the same way.
                    // The failures asking again can mend (no sidecar,
                    // one that died, no answer in time) never come as
                    // a flag: the server sees them itself.
                    server.cancel_slot(slot, .out_of_dispatch, .failed);
                },
                .route_declined => server.shm_on_route_declined(slot),
                .rerouted => server.shm_on_rerouted(slot, result.data),
            }
        }

        /// Why a sidecar could not answer, as it said. The client is
        /// told only that it failed (`failure_page.zig`); the reason is
        /// for whoever runs the server, and this log is where the reasons
        /// of every process are read together. A sidecar's own output
        /// may go nowhere.
        fn shm_failure_log(slot: *const PipelineSlot, data: []const u8) void {
            const protocol = @import("protocol.zig");
            const text = data[0..@min(data.len, protocol.failure_text_max)];
            // In a route_prefetch CALL the sidecar names the operation,
            // and it has not: the slot's is still the root.
            log.mark.warn("sidecar failed: .{s} ({s}): {}", .{
                @tagName(slot.sidecar.operation),
                @tagName(slot.stage),
                std.zig.fmtEscapes(if (text.len > 0) text else "no reason given"),
            });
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
                        server.cancel_slot(slot, .out_of_dispatch, refused);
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
        /// declared. Run them and send the handle_render CALL.
        fn shm_route_result(server: *Server, slot: *PipelineSlot, data: []const u8) void {
            assert(slot.stage == .route_prefetch_pending);
            assert(!slot.sidecar.is_mutation);
            assert(!slot.sidecar.route_requested);
            if (server.parse_route_prefetch_result_into_slot(slot, data)) |refused| {
                server.cancel_slot(slot, .out_of_dispatch, refused);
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
                    "sidecar: rerouted a CALL that carried no route, slot={d} stage={s}",
                    .{ server.slot_index(slot), @tagName(slot.stage) },
                );
                // An answer the CALL did not allow: the SDK sends one
                // only for a CALL that carried a route.
                server.cancel_slot(slot, .out_of_dispatch, .violation);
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
                .route_prefetch_pending => true,
                .handle_pending => slot.sidecar.route_requested,
                else => unreachable, // find_slot_by_request_id only returns those two
            };
            if (!route_requested) {
                log.warn(
                    "sidecar: declined a route it was not given, .{s}",
                    .{@tagName(slot.sidecar.operation)},
                );
                server.cancel_slot(slot, .out_of_dispatch, .violation);
                return;
            }
            // A worker completion is never routed.
            assert(slot.connection != null);
            log.mark.warn(
                "sidecar: route declined, slot={d} stage={s}",
                .{ server.slot_index(slot), @tagName(slot.stage) },
            );
            server.cancel_slot(slot, .out_of_dispatch, .unmapped);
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
        /// a worker completion, then a slot that already has its
        /// route result (it reached the sidecar before any connection
        /// still queued), then the queue, in order.
        ///
        /// A completion is only looked for on a poll, and here the
        /// turn passes from one waiter to the next without ever being
        /// seen free on a poll, so completions go first or they would
        /// wait for as long as requests keep coming. They cannot hold
        /// requests up for long in turn: each completes a dispatch
        /// that an earlier committed request made.
        fn resume_mutation_waiter(server: *Server) void {
            assert(!server.commit_dispatch_entered);
            assert((server.mutation_waiting_head == null) ==
                (server.mutation_waiting_tail == null));
            if (server.mutation_turn != null) return;

            if (server.sidecar_bus_wired) {
                server.process_worker_completions();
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
                    server.pipeline_reset(slot);
                    break;
                }
            }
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
        /// 2. Update wall-clock time
        /// 3. Resume suspended connections (no-slot retry)
        /// 4. Sidecar response timeout (scans pipeline_slots_max only)
        /// 5. What `poll` does
        /// 6. Worker deadlines
        /// 7. Metrics emission
        pub fn tick(server: *Server) void {
            assert(server.listen_fd > 0);
            server.tick_count +%= 1;
            server.time.tick();
            defer if (constants.verify) server.invariants();

            if (server.sidecar_bus_wired) {
                server.sidecar_bus.tick_connections();
                server.sidecar_bus.tick_accept();
            }
            server.maybe_accept();
            server.update_time();
            // Resume suspended connections when slots are free. Busy faults
            // suspend connections after pipeline_reset, so they need a tick-
            // driven retry. Cost is O(pipeline_slots_max) per tick, not O(N
            // connections) — bounded by the slot array scan in try_dispatch.
            // A slot reset outside a dispatch (its connection closed)
            // gives the mutation turn back with no drain following.
            server.resume_mutation_waiter();
            if (server.suspended_head != null) server.resume_suspended();
            if (server.sidecar_bus_wired) {
                server.timeout_sidecar_response();
            }
            server.poll_sidecar();
            if (server.sidecar_bus_wired) {
                server.check_worker_deadlines();
            }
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
                server.dispatch_pending_workers();
                server.process_worker_completions();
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

        /// Update wall-clock time when no pipeline is in-flight.
        fn update_time(server: *Server) void {
            // Only advance wall-clock when the pipeline is idle: mid-
            // request commits must use the same `now` the request started
            // with, otherwise ordering-dependent logic (auth, expiry)
            // could see clock skew within one request.
            if (!server.any_slot_active()) {
                const now_s = @divTrunc(server.time.realtime(), std.time.ns_per_s);
                assert(now_s >= 0); // wall clock cannot be negative
                server.state_machine.set_time(now_s);
            }
        }

        /// Find a free pipeline slot. Round-robin across slots that have
        /// a ready sidecar connection. Native handlers always use slot[0].
        /// Returns null if no slot is free or no connections are ready.
        /// Acquire an idle pipeline slot. First-fit (TB pattern from
        /// `iops.zig`'s `acquire`). Returns null when every slot is
        /// non-idle. Caller transitions the slot out of `.idle` by
        /// setting `slot.stage` before releasing the dispatch lock.
        fn acquire_idle_slot(server: *Server) ?*PipelineSlot {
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
        fn ready_channel(server: *Server) ?*SidecarChannel {
            comptime assert(App.sidecar_count > 0);
            var best: ?*SidecarChannel = null;
            var best_count: u32 = std.math.maxInt(u32);
            for (&server.sidecar_channels) |*channel| {
                if (!channel.ready) continue;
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
            assert(idx < App.sidecar_count);
            return @intCast(idx);
        }

        /// Derive slot index from pointer. Slot index = position in
        /// pipeline_slots array = the slot's index in the shared
        /// memory region (`shm_bus`), not a sidecar connection's.
        /// No mapping table. Direct pairing by array position.
        /// Do NOT add a routing table — the index IS the route.
        fn slot_index(server: *const Server, slot: *const PipelineSlot) u8 {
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
            const conn = server.suspended_head orelse return;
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

            var msg = handler.handler_route(parsed.method, parsed.path, parsed.body) orelse {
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
            msg.set_credential(parsed.identity_cookie);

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

        /// Prefetch: resolve the credential → identity, then run the
        /// handler's prefetch. Returns to `.handle` on success. On busy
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

            if (slot.identity == null) {
                slot.identity = sm.resolve_credential(msg);
            }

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
                .now = sm.now,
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
            var refused = server.native_handle_refused(msg.operation, &write_view, &dispatches);
            if (refused == null and is_mutation) {
                if (!server.append_writes_to_wal(msg.operation, sm.now, &write_view, &dispatches)) {
                    refused = .failed;
                }
            }
            if (refused) |outcome| {
                if (is_mutation) {
                    if (server.wal) |wal| assert(wal.op == wal_op_before);
                    if (server.wal) |wal| wal.transaction_rolled_back();
                    sm.rollback_batch();
                    server.handle_lock = null;
                }
                server.cancel_slot(slot, .in_dispatch, outcome);
                return false;
            }
            if (is_mutation) {
                sm.commit_batch();
                if (server.wal) |wal| wal.transaction_committed();
                assert(!slot.native_applied);
                slot.native_applied = write_view.record_count > 0 or dispatches.count > 0;
                // After the commit, as for a sidecar's handle: derived
                // state does not run ahead of the transaction.
                if (dispatches.count > 0 and wal_op_before > 0) {
                    server.add_dispatches_to_pending(
                        dispatches.bytes(),
                        dispatches.count,
                        wal_op_before,
                    );
                }
            }

            slot.pipeline_resp = .{
                .status = handle_result.status,
                .session_action = handle_result.session_action,
                .user_id = identity.user_id,
                .is_authenticated = identity.is_authenticated != 0 or
                    handle_result.session_action == .set_authenticated,
                .is_new_visitor = identity.is_new != 0,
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
            operation: App.Operation,
            write_view: *const Storage.WriteView,
            dispatches: *const fw_worker.DispatchScope,
        ) ?CancelOutcome {
            const wal_body_max = @import("wal.zig").body_max;
            assert(write_view.record_count <= proto_limits.writes_max);
            assert(write_view.record_pos <= Storage.WriteView.writes_size_max);
            if (write_view.refused) |refusal| {
                native_write_refused_log(operation, write_view, refusal);
                return .failed;
            }
            // A refused dispatch is told as itself: the length below
            // lacks the calls that were not kept.
            const body_size = write_view.record_pos + dispatches.len;
            if (dispatches.refused == null and body_size > wal_body_max) {
                log.mark.warn("handle refused: .{s}: its {d} writes ({d} bytes) and {d} " ++
                    "dispatches ({d} bytes) come to {d} bytes, the limit is {d}", .{
                    @tagName(operation),
                    write_view.record_count,
                    write_view.record_pos,
                    dispatches.count,
                    dispatches.len,
                    body_size,
                    wal_body_max,
                });
                return .failed;
            }
            return server.native_dispatches_refused(operation, dispatches);
        }

        fn native_write_refused_log(
            operation: App.Operation,
            write_view: *const Storage.WriteView,
            refusal: Storage.WriteView.Refusal,
        ) void {
            assert(write_view.refused_write >= 1);
            assert(write_view.refused_size > 0);
            switch (refusal) {
                .writes_too_many => log.mark.warn("handle refused: .{s}: write {d}: " ++
                    "a handle makes at most {d} writes", .{
                    @tagName(operation),
                    write_view.refused_write,
                    proto_limits.writes_max,
                }),
                .value_too_large => log.mark.warn("handle refused: .{s}: write {d}: " ++
                    "a text or blob parameter of {d} bytes, the limit is {d}", .{
                    @tagName(operation),
                    write_view.refused_write,
                    write_view.refused_size,
                    proto_limits.cell_value_max,
                }),
                .writes_too_large => log.mark.warn("handle refused: .{s}: write {d}: " ++
                    "the writes come to {d} bytes, the limit is {d}", .{
                    @tagName(operation),
                    write_view.refused_write,
                    write_view.refused_size,
                    Storage.WriteView.writes_size_max,
                }),
            }
        }

        /// Null when what a native handle dispatched can be committed;
        /// otherwise what its client is told, with a warning. The calls
        /// were within the limits, the operation is one that writes
        /// (else the request failed: the handler has to change), and
        /// the pending index has room (else nothing was applied, and
        /// asking again can work). Pair:
        /// a sidecar's handle is held to the same three, with the same
        /// answers: the first where its `worker` call throws, the others
        /// when its RESULT is parsed (`dispatches_have_room`).
        fn native_dispatches_refused(
            server: *const Server,
            operation: App.Operation,
            dispatches: *const fw_worker.DispatchScope,
        ) ?CancelOutcome {
            assert(dispatches.count <= constants.dispatches_per_handle_max);
            if (dispatches.refused) |refusal| {
                assert(dispatches.refused_name.len > 0);
                switch (refusal) {
                    .too_many => log.mark.warn("handle refused: .{s}: worker.{s}: " ++
                        "a handle dispatches at most {d} workers", .{
                        @tagName(operation),
                        dispatches.refused_name,
                        constants.dispatches_per_handle_max,
                    }),
                    .body_too_large => log.mark.warn("handle refused: .{s}: worker.{s}: " ++
                        "the body is more than {d} bytes of JSON", .{
                        @tagName(operation),
                        dispatches.refused_name,
                        fw_worker.body_max,
                    }),
                }
                return .failed;
            }
            if (dispatches.count == 0) return null;
            if (!operation.is_mutation()) {
                // The build marks a handle that dispatches as one that
                // writes; this one it did not see dispatch.
                log.mark.warn("handle refused: .{s} dispatches {d} workers and is not " ++
                    "marked as a mutation", .{ @tagName(operation), dispatches.count });
                return .failed;
            }
            if (server.pending_has_room(dispatches.count, 0)) return null;
            log.mark.warn("handle refused: no room: .{s} dispatches {d} workers " ++
                "and {d} are waiting already. The limit is {d}", .{
                @tagName(operation),
                dispatches.count,
                server.pending_index.len,
                server.pending_index.entries.len,
            });
            return .nothing_applied;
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
        ) bool {
            assert(operation.is_mutation());
            assert(now >= 0);
            assert(dispatches.refused == null);
            // Pair: `native_handle_refused` refused a handle over the
            // limits, so the entry's body fits (`entry_prepare`).
            assert(write_view.refused == null);
            assert(write_view.record_pos + dispatches.len <= @import("wal.zig").body_max);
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
                .now = sm.now,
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
            // event's framing is added: a page between the two is made
            // and cannot be sent. (A full page is rendered into the send
            // buffer behind the room for its headers, and fits.) This is
            // after the commit: when it kept a write or a dispatch, they
            // stand, and the client is told so. When it kept nothing (a
            // read, or a mutation whose handle wrote nothing), nothing
            // was changed, and the same request makes the same page.
            const page_max = App.response_body_max(.connection, conn.is_datastar_request);
            if (html.len > page_max) {
                log.mark.warn("render: the page of .{s} is {d} bytes, the limit is {d}{s}", .{
                    @tagName(msg.operation),
                    html.len,
                    page_max,
                    if (conn.is_datastar_request) " for a Datastar request" else "",
                });
                if (slot.native_applied) assert(msg.operation.is_mutation());
                const outcome: CancelOutcome =
                    if (slot.native_applied) .saved_not_shown else .failed;
                server.cancel_slot(slot, .in_dispatch, outcome);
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
                pipeline_resp.session_action,
                pipeline_resp.user_id,
                pipeline_resp.is_authenticated,
                pipeline_resp.is_new_visitor,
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

        // =============================================================
        // Slot-based sidecar parsers (substep 2.3b-1)
        //
        // These translate the Entry-based parsers in sidecar_dispatch.zig
        // (parse_combined_result, parse_route_prefetch_result) onto
        // *PipelineSlot, using the offset+length pattern in SidecarSlot
        // (handle_writes_offset/_len, handle_dispatches_offset/_len,
        // html_offset/_len) per A/A/A audit Q1's revised design.
        //
        // Stage transitions are NOT performed here — the caller
        // (shm_on_frame, post-flip) decides. A RESULT that is refused
        // is answered with the failure page (`cancel_slot`): nothing of
        // it is applied and no page is made up for it.
        //
        // Self-refs at the bottom of this section satisfy tidy's dead-
        // code detector during the 2.3b-1 → 2.3b-3 migration window.
        // Removed when the dispatch flip lands.
        // =============================================================

        /// Null when the handle answer is accepted; otherwise what its
        /// client is told, with a warning. Nothing of a refused answer
        /// is applied. An answer that does not parse or is over a limit
        /// fails (the same answer would come again); one refused for
        /// room the server lacks now (the pending index, the large
        /// response buffers) applied nothing, and asking again can work.
        fn parse_combined_result_into_slot(
            server: *Server,
            slot: *PipelineSlot,
            data: []const u8,
        ) ?CancelOutcome {
            assert(slot.stage == .handle_pending);
            // Pair: a bus delivers at most `frame_max` bytes of RESULT
            // (`handle_answer_max` asserts it at comptime).
            assert(data.len <= handle_answer_max);

            // Copied whole, once, then read only from the copy: the
            // shared memory it came from is the sidecar's to write.
            const sidecar = &slot.sidecar;
            stdx.copy_disjoint(.exact, u8, sidecar.handle_buf[0..data.len], data);
            sidecar.handle_len = @intCast(data.len);
            const answer = sidecar.handle_buf[0..data.len];

            const header_end = parse_combined_header_into_slot(slot, answer) orelse {
                log.mark.warn("sidecar: handle RESULT refused: {d} bytes do not hold " ++
                    "a status, session action and write count", .{data.len});
                return .violation;
            };
            const writes_end = parse_writes_section_into_slot(slot, answer, header_end) orelse
                return .violation;
            const dispatches = parse_dispatches_section_into_slot(slot, answer, writes_end);
            const dispatches_end = dispatches catch |err| return switch (err) {
                error.Violation => .violation,
                error.NoSuchWorker => .failed,
            };
            assert(dispatches_end <= answer.len);
            sidecar.html_offset = dispatches_end;
            sidecar.html_len = @intCast(answer.len - dispatches_end);

            // A read operation took no write lock, opened no transaction
            // and gets no WAL entry. Writes or dispatches from one would
            // be applied outside all three, so the RESULT is refused.
            // Not a violation: the SDK does not know which operations
            // write, and does not refuse it at the call.
            if (!sidecar.is_mutation) {
                const write_count = sidecar.handle_write_count;
                const dispatch_count = sidecar.handle_dispatch_count;
                if (write_count > 0 or dispatch_count > 0) {
                    log.mark.warn("sidecar: read operation .{s} returned {d} writes and " ++
                        "{d} dispatches. Refused: the operation is not marked as a " ++
                        "write. Rebuild the project.", .{
                        @tagName(sidecar.operation),
                        write_count,
                        dispatch_count,
                    });
                    return .failed;
                }
            }
            if (page_refused(slot)) |refused| return refused;
            if (!server.dispatches_have_room(slot)) return .nothing_applied;
            // Last: every check that can refuse the answer has passed,
            // so a buffer taken here is used by the render.
            if (!server.page_buffer_reserve(slot)) return .nothing_applied;
            return null;
        }

        /// Null when the page of a parsed answer fits the response it
        /// is for, in a large buffer if not in the connection's own
        /// (`App.response_body_max(.large, ...)`); otherwise, with a
        /// warning, a violation when the SDK refuses the same page
        /// (`answer.ts`, `handleAnswerEncode`). It checks a full page's
        /// budget, not knowing whether a request is Datastar's: a
        /// Datastar page between the two budgets just fails. Checked
        /// here, before `.execute_writes`, so a page that cannot be
        /// sent fails the request with none of its writes applied. A
        /// worker completion's page is not sent: no limit.
        fn page_refused(slot: *const PipelineSlot) ?CancelOutcome {
            assert(slot.stage == .handle_pending);
            const html_len = slot.sidecar.html_len;
            assert(slot.sidecar.html_offset + html_len == slot.sidecar.handle_len);
            const conn = slot.connection orelse {
                assert(slot.sidecar.worker_completes_op != 0);
                return null;
            };
            const page_max = App.response_body_max(.large, conn.is_datastar_request);
            if (html_len <= page_max) return null;
            log.mark.warn("sidecar: handle RESULT refused: the page of .{s} is {d} bytes, " ++
                "the limit is {d}{s}", .{
                @tagName(slot.sidecar.operation),
                html_len,
                page_max,
                if (conn.is_datastar_request) " for a Datastar request" else "",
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
            const html_len = slot.sidecar.html_len;
            // Pair: `page_refused` refused a page over this.
            assert(html_len <= App.response_body_max(.large, conn.is_datastar_request));
            if (html_len <= App.response_body_max(.connection, conn.is_datastar_request)) {
                return true;
            }
            slot.response_large = server.response_pool.acquire() orelse {
                log.mark.warn("sidecar: handle RESULT refused: the page of .{s} is {d} bytes, " ++
                    "over a connection's {d}, and all {d} large response buffers are in use", .{
                    @tagName(slot.sidecar.operation),
                    html_len,
                    App.response_body_max(.connection, conn.is_datastar_request),
                    ResponsePool.count,
                });
                return false;
            };
            return true;
        }

        /// Whether the pending index can take every dispatch this
        /// slot's handler returned (with a warning when it cannot). A
        /// dispatch is logged with the request's writes, so one the
        /// index has no place for must be refused here: logged and then
        /// dropped, it would be lost until the next start and come back
        /// then. Nothing adds to the index between this check and the
        /// commit: adding is a mutation's, and this slot has the turn.
        fn dispatches_have_room(server: *const Server, slot: *const PipelineSlot) bool {
            assert(slot.stage == .handle_pending);
            const count = slot.sidecar.handle_dispatch_count;
            assert(count <= constants.dispatches_per_handle_max);
            if (count == 0) return true;
            assert(slot.sidecar.is_mutation);
            // A completion frees the place of the dispatch it ends
            // before its own are added, as recovery does.
            const completes: u8 = @intFromBool(slot.sidecar.worker_completes_op != 0);
            if (server.pending_has_room(count, completes)) return true;
            log.mark.warn("sidecar: handle RESULT refused: .{s} dispatches {d} workers " ++
                "and {d} are waiting already. The limit is {d}", .{
                @tagName(slot.sidecar.operation),
                count,
                server.pending_index.len - completes,
                server.pending_index.entries.len,
            });
            return false;
        }

        /// Whether the pending index has room for `count` more, once
        /// `completes` of those waiting have ended. For a handle of
        /// either runtime.
        fn pending_has_room(server: *const Server, count: u8, completes: u8) bool {
            assert(count > 0);
            assert(count <= constants.dispatches_per_handle_max);
            assert(completes <= 1);
            assert(server.pending_index.len >= completes);
            const waiting = server.pending_index.len - completes;
            return waiting + count <= server.pending_index.entries.len;
        }

        /// Parse the fixed-prefix header of a combined RESULT into the
        /// slot: status, session_action, write_count. Returns the byte
        /// offset past the header, or null if the frame is malformed.
        fn parse_combined_header_into_slot(slot: *PipelineSlot, data: []const u8) ?u32 {
            const protocol = @import("protocol.zig");
            if (data.len < protocol.handle_result_min_size) return null;

            var pos: u32 = 0;
            const status_len = std.mem.readInt(u16, data[pos..][0..2], .big);
            pos += 2;
            // +3 for session_action, write_count, dispatch_count.
            if (pos + status_len + 3 > data.len) return null;
            assert(pos + status_len <= data.len);

            const status_slice = data[pos..][0..status_len];
            slot.sidecar.handle_status = App.Status.from_string(status_slice) orelse blk: {
                log.warn(
                    "sidecar: unknown status '{s}' — treating as storage_error",
                    .{status_slice},
                );
                break :blk .storage_error;
            };
            pos += status_len;

            slot.sidecar.handle_session_action = switch (data[pos]) {
                0 => .none,
                1 => .set_authenticated,
                2 => .clear,
                else => .none,
            };
            pos += 1;

            slot.sidecar.handle_write_count = data[pos];
            pos += 1;
            assert(pos <= data.len);
            return pos;
        }

        /// Check the writes section of an answer, from `start`, and
        /// record where it is. Returns the offset past it, or null
        /// (with a warning) when the answer is refused: more writes
        /// than `protocol.writes_max`, or a write that is cut short or
        /// whose SQL is empty or over `protocol.sql_max`. A refused
        /// write is never partly applied: nothing of the answer is.
        fn parse_writes_section_into_slot(
            slot: *PipelineSlot,
            answer: []const u8,
            start: u32,
        ) ?u32 {
            const protocol = @import("protocol.zig");
            assert(start <= answer.len);
            const count = slot.sidecar.handle_write_count;
            const operation = slot.sidecar.operation;
            if (count > protocol.writes_max) {
                log.mark.warn("sidecar: handle RESULT refused: .{s} returned {d} writes, " ++
                    "the limit is {d}", .{ @tagName(operation), count, protocol.writes_max });
                return null;
            }

            var pos: u32 = start;
            for (0..count) |index| {
                pos = write_end(answer, pos) catch |err| {
                    switch (err) {
                        error.CutShort => log.mark.warn("sidecar: handle RESULT refused: " ++
                            "write {d} of {d} from .{s} is cut short", .{
                            index + 1, count, @tagName(operation),
                        }),
                        error.SqlEmpty => log.mark.warn("sidecar: handle RESULT refused: " ++
                            "write {d} of {d} from .{s} has no SQL", .{
                            index + 1, count, @tagName(operation),
                        }),
                        error.SqlTooLong => log.mark.warn("sidecar: handle RESULT refused: " ++
                            "write {d} of {d} from .{s} has SQL of {d} bytes, the limit is {d}", .{
                            index + 1,
                            count,
                            @tagName(operation),
                            std.mem.readInt(u16, answer[pos..][0..2], .big),
                            protocol.sql_max,
                        }),
                    }
                    return null;
                };
            }
            assert(pos <= answer.len);
            slot.sidecar.handle_writes_offset = start;
            slot.sidecar.handle_writes_len = pos - start;
            return pos;
        }

        /// The offset past the write at `start`:
        /// `[sql_len: u16 BE][sql][param_count: u8][params]`. Every
        /// error but `CutShort` leaves the SQL length readable at
        /// `start`, for the warning.
        fn write_end(answer: []const u8, start: u32) error{ CutShort, SqlEmpty, SqlTooLong }!u32 {
            const protocol = @import("protocol.zig");
            assert(start <= answer.len);
            var pos: usize = start;
            if (pos + 2 > answer.len) return error.CutShort;
            const sql_len = std.mem.readInt(u16, answer[pos..][0..2], .big);
            pos += 2;
            if (sql_len == 0) return error.SqlEmpty;
            if (sql_len > protocol.sql_max) return error.SqlTooLong;
            if (pos + sql_len + 1 > answer.len) return error.CutShort;
            pos += sql_len;
            const param_count = answer[pos];
            pos += 1;
            pos = protocol.skip_params(answer, pos, param_count) orelse return error.CutShort;
            assert(pos > start);
            assert(pos <= answer.len);
            return @intCast(pos);
        }

        /// Check the dispatch section of an answer, from `start`, and
        /// record where it is. Returns the offset past it, or an error
        /// (with a warning) when the section is refused: a dispatch is
        /// logged with the request's writes and replayed at every start
        /// until it completes, so one that cannot be read in full or
        /// names no worker must not get that far. The count byte is
        /// required: the protocol always has it, and an answer that
        /// ends after its writes is cut short. A name that is no
        /// worker's is not a violation: the SDK takes any name at the
        /// call (`worker.ts`), and only the build checks the names it
        /// can read.
        fn parse_dispatches_section_into_slot(
            slot: *PipelineSlot,
            answer: []const u8,
            start: u32,
        ) error{ Violation, NoSuchWorker }!u32 {
            assert(start <= answer.len);
            const operation = slot.sidecar.operation;
            if (start == answer.len) {
                log.mark.warn("sidecar: handle RESULT refused: the answer of .{s} ends " ++
                    "before its dispatch count", .{@tagName(operation)});
                return error.Violation;
            }
            const count = answer[start];
            slot.sidecar.handle_dispatch_count = count;
            slot.sidecar.handle_dispatches_offset = start + 1;
            slot.sidecar.handle_dispatches_len = 0;
            if (count == 0) return start + 1;

            if (count > constants.dispatches_per_handle_max) {
                log.mark.warn("sidecar: handle RESULT refused: .{s} dispatches {d} workers, " ++
                    "the limit is {d}", .{
                    @tagName(operation),
                    count,
                    constants.dispatches_per_handle_max,
                });
                return error.Violation;
            }

            const pd = @import("pending_dispatch.zig");
            const body = answer[start + 1 ..];
            var dpos: usize = 0;
            for (0..count) |index| {
                const parsed = pd.parse_one_dispatch(body, &dpos) orelse {
                    log.mark.warn("sidecar: handle RESULT refused: dispatch {d} of {d} " ++
                        "from .{s} is cut short or over the size limits", .{
                        index + 1,
                        count,
                        @tagName(operation),
                    });
                    return error.Violation;
                };
                if (pd.completion_operation(App.Operation, parsed.name) == null) {
                    log.mark.warn("sidecar: handle RESULT refused: .{s} dispatches '{s}', " ++
                        "which names no worker of this project", .{
                        @tagName(operation),
                        parsed.name,
                    });
                    return error.NoSuchWorker;
                }
            }
            assert(dpos <= body.len);
            slot.sidecar.handle_dispatches_len = @intCast(dpos);
            return start + 1 + @as(u32, @intCast(dpos));
        }

        /// Parse 2-RT route+prefetch RESULT into slot. Format:
        ///   [operation:2 BE][id:16 LE][body_len:2 BE][body]
        ///   [query_count:1][queries...][key_count:1][keys...]
        /// On success populates slot.msg, slot.sidecar.{operation,
        /// body_len, sequence, is_mutation, declarations_buf,
        /// declarations_len},
        /// and updates server mutation watermarks for mutations.
        /// Null when it is taken; otherwise what the client is told,
        /// with the slot left for the caller to cancel: a violation
        /// but for a body over `body_max` (below).
        fn parse_route_prefetch_result_into_slot(
            server: *Server,
            slot: *PipelineSlot,
            data: []const u8,
        ) ?CancelOutcome {
            assert(slot.stage == .route_prefetch_pending);

            const protocol = @import("protocol.zig");
            // Operation, id, body length, query count.
            if (data.len < 2 + 16 + 2 + 1) return .violation;

            var pos: usize = 0;
            const operation_value = std.mem.readInt(protocol.OperationValue, data[0..2], .big);
            const op = std.meta.intToEnum(App.Operation, operation_value) catch {
                return .violation;
            };
            pos += 2;
            if (op == .root) return .violation;

            slot.sidecar.operation = op;
            var msg = std.mem.zeroes(App.Message);
            msg.operation = op;
            msg.id = std.mem.readInt(u128, data[pos..][0..16], .little);
            pos += 16;
            assert(pos == 18);

            const body_len = std.mem.readInt(u16, data[pos..][0..2], .big);
            pos += 2;
            if (pos + body_len > data.len) return .violation;
            assert(pos + body_len <= data.len);

            // A body `route` built that does not fit cannot be handed
            // to `handle`; an empty one in its place would be a lie. The
            // SDK refuses the same at the `route` that returned it, but
            // against the limit its build gave it, which READY does not
            // check is this one: not a violation.
            if (body_len > App.body_max) {
                log.mark.warn(
                    "route_prefetch: .{s} route body is {d} bytes, the most is {d} " ++
                        "(body_max)",
                    .{ @tagName(op), body_len, App.body_max },
                );
                return .failed;
            }
            if (body_len > 0) {
                stdx.copy_disjoint(
                    .exact,
                    u8,
                    msg.body[0..body_len],
                    data[pos..][0..body_len],
                );
                slot.sidecar.body_len = @intCast(body_len);
            }
            pos += body_len;
            slot.msg = msg;

            // The declarations (queries and keys), checked whole before
            // the request waits for the mutation turn or runs a query:
            // refused, not cut, when they are over a limit or are not
            // declarations.
            const declarations = data[pos..];
            if (!declarations_check(op, declarations)) return .violation;
            const declarations_buf = &slot.sidecar.declarations_buf;
            assert(declarations.len <= declarations_buf.len);
            stdx.copy_disjoint(
                .exact,
                u8,
                declarations_buf[0..declarations.len],
                declarations,
            );
            slot.sidecar.declarations_len = @intCast(declarations.len);

            slot.sidecar.sequence = server.sidecar_next_sequence;
            server.sidecar_next_sequence +%= 1;
            slot.sidecar.is_mutation = op.is_mutation();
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
            if (!slot_execute_sql_and_wal(server, slot)) {
                // Nothing of the request may remain, and the page the
                // handler rendered describes writes that did not happen.
                assert(slot.sidecar.is_mutation);
                if (server.wal) |wal| assert(wal.op == wal_op_before);
                if (server.wal) |wal| wal.transaction_rolled_back();
                sm.rollback_batch();
                server.handle_lock = null;
                // A completion's write that fails would fail again with
                // the same result: the dispatch ends here.
                if (slot.sidecar.worker_entry) |index| {
                    slot.sidecar.worker_entry = null;
                    server.worker_resolve_dead(
                        &server.worker_dispatch.entries[index],
                        "a write of its completion handler failed",
                    );
                }
                server.cancel_slot(slot, .in_dispatch, .failed);
                return false;
            }

            if (slot.sidecar.is_mutation) {
                sm.commit_batch();
                if (server.wal) |wal| wal.transaction_committed();
            }

            // Update pending index AFTER commit — derived state must
            // not advance before the transaction is durable. In the
            // order recovery reads the entry: the dispatch it completes
            // is resolved, then the ones it carries are added.
            if (slot.sidecar.worker_completes_op != 0) {
                const completes = worker_completes(slot);
                server.log_off_count_completion(completes);
                server.pending_index.resolve(completes, .completed);
                // The result has been used: its completion is in the
                // database and the log.
                const entry = &server.worker_dispatch.entries[slot.sidecar.worker_entry.?];
                assert(entry.state == .delivering);
                assert(entry.dispatch_id().eql(completes));
                server.worker_dispatch.release(entry);
                slot.sidecar.worker_entry = null;
            }
            if (slot.sidecar.handle_dispatch_count > 0 and wal_op_before > 0) {
                server.add_dispatches_to_pending(
                    slot.sidecar.handle_dispatches(),
                    slot.sidecar.handle_dispatch_count,
                    wal_op_before,
                );
            }
            server.handle_lock = null;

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
        /// False when a write failed, the handler's or the marker's
        /// (`Wal.commit_prepared`): no WAL entry was appended and the
        /// caller must roll the transaction back.
        fn slot_execute_sql_and_wal(server: *Server, slot: *PipelineSlot) bool {
            assert(server.handle_lock != null);
            // Pair: writes from a read operation were refused when its
            // RESULT was parsed, so these run inside a transaction.
            if (slot.sidecar.handle_write_count > 0) assert(slot.sidecar.is_mutation);
            const sm = server.state_machine;
            const use_recording = slot.sidecar.is_mutation and server.wal != null;

            if (slot.sidecar.handle_write_count > 0) {
                var write_view = if (use_recording)
                    Storage.WriteView.init_recording(sm.storage, &server.wal_record_scratch)
                else
                    Storage.WriteView.init(sm.storage);
                if (!execute_parsed_writes(
                    &write_view,
                    slot.sidecar.handle_writes(),
                    slot.sidecar.handle_write_count,
                )) return false;

                if (use_recording) {
                    const recorded = if (write_view.record_buf) |buf|
                        buf[0..write_view.record_pos]
                    else
                        "";
                    return slot_append_wal(server, slot, recorded, write_view.record_count);
                }
            } else if (slot.sidecar.worker_completes_op != 0 and slot.sidecar.is_mutation) {
                return slot_append_wal(server, slot, "", 0);
            } else if (slot.sidecar.handle_dispatch_count > 0 and slot.sidecar.is_mutation) {
                return slot_append_wal(server, slot, "", 0);
            }
            return true;
        }

        /// Append a WAL entry for a slot. Handles normal writes vs
        /// worker completions. Mirrors shm_append_wal but reads
        /// slot.sidecar.* instead of entry.*.
        ///
        /// False when the entry dispatches or completes a worker and
        /// the marker could not be moved to it: nothing was appended.
        fn slot_append_wal(
            server: *Server,
            slot: *PipelineSlot,
            recorded_writes: []const u8,
            record_count: u8,
        ) bool {
            assert(slot.sidecar.is_mutation);
            const wal = server.wal orelse return true;
            const sm = server.state_machine;
            // Pair: every write the parser let through was recorded,
            // none skipped for room, and the entry's body fits.
            assert(record_count == slot.sidecar.handle_write_count);
            assert(recorded_writes.len == slot.sidecar.handle_writes_len);
            assert(recorded_writes.len + slot.sidecar.handle_dispatches_len <=
                @import("wal.zig").body_max);

            if (slot.sidecar.worker_completes_op != 0) {
                // A completion handler's own dispatches are logged with
                // it: they are as durable as any handler's.
                wal.prepare_completion(
                    slot.sidecar.operation,
                    sm.now,
                    recorded_writes,
                    record_count,
                    slot.sidecar.handle_dispatches(),
                    slot.sidecar.handle_dispatch_count,
                    worker_completes(slot),
                    &server.wal_scratch,
                );
            } else {
                wal.prepare_writes(
                    slot.sidecar.operation,
                    sm.now,
                    recorded_writes,
                    record_count,
                    slot.sidecar.handle_dispatches(),
                    slot.sidecar.handle_dispatch_count,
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

        /// The dispatch a worker-completion slot ends.
        fn worker_completes(slot: *const PipelineSlot) @import("pending_dispatch.zig").DispatchId {
            assert(slot.sidecar.worker_completes_op != 0);
            return .{
                .op = slot.sidecar.worker_completes_op,
                .index = slot.sidecar.worker_completes_index,
            };
        }

        /// Add the dispatches of the entry just committed (`wal_op`) to
        /// the pending index. For a handle of either runtime:
        /// `dispatches` is the section the entry holds.
        fn add_dispatches_to_pending(
            server: *Server,
            dispatches: []const u8,
            count: u8,
            wal_op: u64,
        ) void {
            assert(wal_op > 0);
            assert(count > 0);
            assert(count <= constants.dispatches_per_handle_max);
            const pd = @import("pending_dispatch.zig");
            var dpos: usize = 0;
            for (0..count) |index| {
                // Pair: a sidecar's dispatches were parsed and their
                // names checked when the RESULT arrived
                // (`parse_dispatches_section_into_slot`); a native
                // handle's were written by `worker.zig`, whose names
                // are the worker operations.
                const parsed = pd.parse_one_dispatch(dispatches, &dpos).?;
                // The same identity recovery gives it: this entry's op
                // and the dispatch's place in it.
                const id: pd.DispatchId = .{ .op = wal_op, .index = @intCast(index) };
                const dispatch = pd.PendingDispatch.init(
                    App.Operation,
                    id,
                    parsed,
                    server.state_machine.now,
                ).?;
                // There is room (`pending_has_room`), and no other
                // dispatch has this identity: every entry has a place
                // of its own in the log, also one the log could not
                // write (`Wal.disabled`).
                const added = server.pending_index.add(dispatch);
                assert(added);
            }
            assert(dpos == dispatches.len);
            if (server.wal.?.disabled) server.log_off_dispatches += count;
        }

        /// A dispatch ended (completed or dead) while the log takes no
        /// writes. If the dispatch itself is in the log, the log now
        /// says it is unfinished, and a restart runs its worker again:
        /// counted, to be reported (`log_off_report`).
        fn log_off_count_completion(
            server: *Server,
            completes: @import("pending_dispatch.zig").DispatchId,
        ) void {
            assert(completes.valid());
            const wal = server.wal orelse return;
            if (!wal.disabled) return;
            assert(wal.op_unwritten_first > 0);
            if (completes.op < wal.op_unwritten_first) server.log_off_completions += 1;
        }

        /// While the log takes no writes, say so at every metrics
        /// interval, with what it has cost so far. A server in this
        /// state looks healthy from outside; its log line is the only
        /// place it shows.
        fn log_off_report(server: *const Server) void {
            const wal = server.wal orelse return;
            if (!wal.disabled) return;
            log.mark.warn("running without the log since op {d}: {d} entries not written. " ++
                "{d} worker dispatches are not recorded (lost if the server stops before " ++
                "they finish); {d} workers dispatched earlier finished unrecorded (they " ++
                "run again after a restart)", .{
                wal.op_unwritten_first,
                wal.entries_unwritten,
                server.log_off_dispatches,
                server.log_off_completions,
            });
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
            for (0..query_count) |_| {
                if (!server.execute_prefetch_query(operation, data, &pos, &rows_buf, &rows_pos)) {
                    // The handler is not called with rows that
                    // are not its queries' answers.
                    server.cancel_slot(slot, .in_dispatch, .failed);
                    return false;
                }
            }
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
            const pos = HandleRender.build_args(
                &args_buf,
                @intFromEnum(msg.operation),
                msg.id,
                null,
                body,
                rows_data,
                row_set_count,
            );

            const request_id = server.sidecar_next_request_id;
            server.sidecar_next_request_id +%= 1;
            const slot_idx = server.slot_index(slot);

            if (!server.shm_bus.ready) {
                server.cancel_slot(slot, .in_dispatch, .nothing_applied);
                return false;
            }
            const bus = &server.shm_bus;
            if (!sd.send_call(
                @TypeOf(bus.*),
                bus,
                slot_idx,
                slot.channel.?.process,
                "handle_render",
                args_buf[0..pos],
                request_id,
            )) {
                server.cancel_slot(slot, .in_dispatch, .nothing_applied);
                return false;
            }
            slot.sidecar.request_id = request_id;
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

        /// What is known about a request whose slot is cancelled, and
        /// so what its client is told. Every answer is 200; the page
        /// says what happened.
        const CancelOutcome = enum {
            /// The app does not accept this request. Same response as a
            /// request no route pattern matches.
            unmapped,
            /// The failure page: nothing was applied, and asking again
            /// can work (`failure_page.Outcome.nothing_applied`).
            nothing_applied,
            /// The failure page: nothing was applied, and the request
            /// as it is cannot succeed (`failure_page.Outcome.failed`).
            failed,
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
                log.mark.warn("sidecar: protocol violation by .{s}: closing the connection of " ++
                    "its process", .{@tagName(slot.sidecar.operation)});
            }
            // A completion's answer refused is refused again: its
            // dispatch ends here, before the reset would deliver it again.
            if (slot.sidecar.worker_entry) |index| switch (outcome) {
                .failed, .violation => {
                    slot.sidecar.worker_entry = null;
                    server.worker_resolve_dead(
                        &server.worker_dispatch.entries[index],
                        "its completion's answer was refused, not delivered again",
                    );
                },
                .unmapped, .nothing_applied, .saved_not_shown => {},
            };
            if (slot.connection) |conn| {
                if (conn.state == .ready) {
                    switch (outcome) {
                        .unmapped => {
                            conn.keep_alive = false;
                            const resp = unmapped_response(conn);
                            conn.set_response(resp.offset, resp.len);
                        },
                        .nothing_applied => failure_respond(conn, .nothing_applied),
                        .failed, .violation => failure_respond(conn, .failed),
                        .saved_not_shown => failure_respond(conn, .saved_not_shown),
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
                // A completion's page is not sent: nothing was reserved.
                assert(slot.response_large == null);
                // Worker completion — no HTTP response to deliver.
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
            const sm = server.state_machine;
            const msg = slot.msg.?;
            const html = slot.sidecar.html();
            // Pair: `page_buffer_reserve` took a large buffer for a page
            // over the connection's own, and refused one over that.
            const buffer = slot.response_large;
            const buffer_kind: App.ResponseBuffer = if (buffer == null) .connection else .large;
            assert(html.len <= App.response_body_max(buffer_kind, conn.is_datastar_request));
            const send_buf: []u8 = if (buffer) |large| large else &conn.send_buf;

            const commit_result = App.encode_response(
                slot.sidecar.handle_status,
                html,
                send_buf,
                conn.is_datastar_request,
                slot.sidecar.handle_session_action,
                msg.user_id,
                false, // sidecar doesn't materialize is_authenticated
                false, // sidecar doesn't materialize is_new_visitor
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
        fn pipeline_reset(server: *Server, slot: *PipelineSlot) void {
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
            // A CALL still out for this request is withdrawn: nobody
            // waits for its RESULT, and the next sidecar process must
            // not find it and run it.
            if (server.sidecar_bus_wired) server.shm_bus.release(idx);
            // A completion that ends here did not commit (one that
            // does lets go of its entry first): its worker's result is
            // still the only copy.
            if (slot.sidecar.worker_entry) |index| {
                assert(slot.sidecar.worker_completes_op != 0);
                server.worker_completion_abandoned(&server.worker_dispatch.entries[index]);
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
            // slot.reset() clears slot.channel, which ends the slot's
            // binding to its sidecar — see `ready_channel` and
            // `SidecarChannel`'s design-journey doc.
            slot.reset();
            // Post: the slot is idle and available to acquire_idle_slot.
            assert(slot.stage == .idle);
            assert(slot.channel == null);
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
            assert(connection_index < App.sidecar_count);
            assert(frame.len > 0);
            const server: *Server = @ptrCast(@alignCast(ctx));
            // Reachability: bus callback. Bus was init_pool'd by
            // wire_sidecar, which sets the flag.
            assert(server.sidecar_bus_wired);

            if (!server.sidecar_channels[connection_index].ready) {
                server.sidecar_on_ready_frame(connection_index, frame);
                return;
            }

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
            assert(connection_index < App.sidecar_count);
            assert(!server.sidecar_channels[connection_index].ready);
            const protocol = @import("protocol.zig");
            // Derived from the compiled-in enum: there is no second list
            // of operations that could disagree with the one dispatched on.
            const registry_checksum_expected = comptime protocol.registry_checksum(App.Operation);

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
                server.sidecar_bus.terminate_connection(connection_index);
                return;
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
                server.sidecar_bus.terminate_connection(connection_index);
                return;
            }
            server.sidecar_channels[connection_index] = .{
                .ready = true,
                .process = ready.process,
            };
            log.info(
                "sidecar: slot {d} ready (version={d}, registry=0x{x:0>8}, process=0x{x})",
                .{ connection_index, ready.version, ready.registry_checksum, ready.process },
            );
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
            assert(connection_index < App.sidecar_count);
            log.info(
                "sidecar: connection {d} disconnected (reason={s})",
                .{ connection_index, @tagName(reason) },
            );

            const process_ended = server.sidecar_channels[connection_index].process;
            server.sidecar_channels[connection_index] = .{};
            // A connection that closed before READY had no work.
            if (process_ended != 0) server.workers_of_ended_process(process_ended);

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
                server.cancel_slot(slot, .out_of_dispatch_caller_drains, .nothing_applied);
                cancelled += 1;
            }
            // As many drains as slots freed, as when each cancel
            // drained for itself.
            for (0..cancelled) |_| server.drain_suspended_after_dispatch();
        }

        /// The sidecar process `process` is gone. Each worker that was
        /// running in it was cut off somewhere the server cannot see:
        /// before its call to another service, after it, or in the
        /// middle. The decision is made here, for each, and written to
        /// the log: run it again on another process (a worker has to
        /// be safe to run twice), or, once it has been run
        /// `worker_runs_max` times, end it as dead and tell its
        /// completion handler.
        ///
        /// A worker that had answered is not touched: the server holds
        /// its result, and it is not run again.
        fn workers_of_ended_process(server: *Server, process: u64) void {
            assert(server.sidecar_bus_wired);
            assert(process != 0);
            while (server.worker_dispatch.in_flight_owned_by(process)) |entry| {
                const dispatch_id = entry.dispatch_id();
                // Pair: a worker is sent out from its pending entry,
                // which stays until its completion commits.
                const pending = server.pending_index.find_mut(dispatch_id).?;
                assert(pending.state == .in_flight);
                assert(pending.runs >= 1);
                assert(pending.runs <= constants.worker_runs_max);

                if (pending.runs < constants.worker_runs_max) {
                    log.mark.warn("worker op={d} index={d}: its sidecar process ended while " ++
                        "it ran (run {d} of {d}). It is run again", .{
                        dispatch_id.op,
                        dispatch_id.index,
                        pending.runs,
                        constants.worker_runs_max,
                    });
                    server.worker_dispatch.run_again(entry);
                    pending.state = .pending;
                } else {
                    log.mark.warn("worker op={d} index={d}: its sidecar process ended while " ++
                        "it ran, {d} times. It is not run again: its completion handler " ++
                        "is told", .{ dispatch_id.op, dispatch_id.index, pending.runs });
                    server.worker_dispatch.end_dead(entry);
                }
            }
        }

        /// The sidecar process to give the next worker to: the ready
        /// one with the fewest workers running. Null when none is
        /// ready. How many processes there are decides how much runs at
        /// once, and nothing else: a worker is given to exactly one.
        fn worker_channel(server: *const Server) ?*const SidecarChannel {
            var best: ?*const SidecarChannel = null;
            var best_count: u8 = std.math.maxInt(u8);
            for (&server.sidecar_channels) |*channel| {
                if (!channel.ready) continue;
                assert(channel.process != 0);
                const count = server.worker_dispatch.in_flight_count(channel.process);
                if (count < best_count) {
                    best = channel;
                    best_count = count;
                }
            }
            return best;
        }

        /// Terminate a specific sidecar bus connection. Not ready from
        /// now on, so no new work is given to a process that is going;
        /// on_close fires (at once or later) and recovers any slots
        /// holding the channel. The sidecar exits when its control
        /// socket closes, and its supervisor starts another.
        fn terminate_sidecar_connection(server: *Server, connection_idx: u8) void {
            assert(server.sidecar_bus_wired);
            assert(connection_idx < App.sidecar_count);
            server.sidecar_channels[connection_idx].ready = false;
            server.sidecar_bus.terminate_connection(connection_idx);
        }

        /// Sidecar response timeout — terminate the connection if the SHM
        /// dispatch has been pending for too long. A stuck handler (infinite
        /// loop, deadlocked await, long GC) blocks the pipeline.
        /// Uses existing recovery: kill → on_close → the failure page,
        /// nothing applied.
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
                    const fmt = "sidecar: response timeout " ++
                        "({d} ticks, stage={s}, op={s}), terminating";
                    log.warn(fmt, .{
                        elapsed,
                        @tagName(slot.stage),
                        @tagName(slot.sidecar.operation),
                    });
                    server.terminate_sidecar_connection(server.channel_index(slot.channel.?));
                    return;
                }
            }
        }

        // =============================================================
        // Worker dispatch — tick-loop operations
        // =============================================================

        /// Scan pending index for unresolved dispatches and send CALLs.
        /// Stops when no more pending entries or all SHM slots are full (backpressure).
        /// Each CALL is for one sidecar process; with none ready the
        /// dispatches wait, pending, for one.
        fn dispatch_pending_workers(server: *Server) void {
            // Reachability: gated by `sidecar_bus_wired` in tick.
            assert(server.sidecar_bus_wired);
            const idx = &server.pending_index;
            assert(idx.len <= idx.entries.len);
            for (idx.entries[0..idx.len]) |*pd_entry| {
                if (pd_entry.state != .pending) continue;
                assert(pd_entry.id.valid());

                const channel = server.worker_channel() orelse return;
                const slot = server.worker_dispatch.acquire_slot() orelse return; // backpressure
                assert(pd_entry.runs < constants.worker_runs_max);
                server.worker_dispatch.dispatch(
                    slot,
                    pd_entry.name[0..pd_entry.name_len],
                    pd_entry.args[0..pd_entry.args_len],
                    pd_entry.id,
                    channel.process,
                    server.tick_count,
                );
                pd_entry.state = .in_flight;
                pd_entry.runs += 1;
            }
        }

        /// Drain completed worker results: route through sidecar pipeline.
        ///
        /// Two-phase completion:
        ///   Phase 1 (here): inject into sidecar pipeline. Set worker_completes_op
        ///     on the ShmDispatch entry. Release the WorkerDispatch slot. Do NOT
        ///     resolve the pending index or record the WAL entry yet.
        ///   Phase 2 (execute_shm_writes): when the sidecar RESULT comes back,
        ///     record a WAL completion entry (entry_flags=.completion, completes_op
        ///     set) and resolve the pending index. This ensures the WAL completion
        ///     is atomic with the completion handler's SQL writes.
        fn process_worker_completions(server: *Server) void {
            assert(server.sidecar_bus_wired);
            while (server.worker_dispatch.take_completed()) |w_entry| {
                const dispatch_id = w_entry.dispatch_id();
                assert(dispatch_id.valid());
                const outcome: WorkerOutcome = w_entry.outcome;

                // Look up the completion operation from the pending index.
                const pd_entry = server.pending_index.find(dispatch_id) orelse {
                    server.worker_dispatch.release(w_entry);
                    continue;
                };
                const completion_op: App.Operation = @enumFromInt(pd_entry.operation);

                log.debug("worker completed: op={d} index={d} outcome={s} → routing .{s}", .{
                    dispatch_id.op,
                    dispatch_id.index,
                    @tagName(outcome),
                    @tagName(completion_op),
                });

                // The completion handler runs in the sidecar, so this
                // is a sidecar dispatch like any other: it holds a slot,
                // bound to a sidecar, until the RESULT is committed. Both
                // lookups are read-only scans, so on either miss the
                // worker entry is left completed and retried on the
                // next poll. No log on either: every slot busy is
                // ordinary load, a sidecar that is down misses every
                // time, and this runs on each pass of the event loop.
                const slot = server.acquire_idle_slot() orelse return;
                const channel = server.ready_channel() orelse return;
                assert(slot.stage == .idle);
                assert(slot.channel == null);
                // A completion writes, so it takes the mutation turn
                // like any mutation, and is likewise retried.
                if (completion_op.is_mutation() and server.mutation_turn != null) return;

                // The completion handler is given the id its dispatch
                // named, whatever the worker returned: a worker that
                // failed returned nothing, and that is the path that
                // most needs the id.
                var msg = std.mem.zeroes(App.Message);
                msg.operation = completion_op;
                msg.id = pd_entry.entity_id();
                // The worker's result goes to the handler from the
                // entry, which keeps it until this completion commits.
                // A failed worker's data is its error text: for the
                // log, never for the handler to read as a result.
                const result = w_entry.result_data[0..w_entry.result_len];
                if (outcome == .dead) assert(result.len == 0);
                if (outcome == .failure and w_entry.deliveries == 0) {
                    log.mark.warn("worker failed: .{s} (dispatch op={d} index={d}): {s}", .{
                        @tagName(completion_op),
                        dispatch_id.op,
                        dispatch_id.index,
                        result,
                    });
                }
                const body = if (outcome == .success) result else "";
                server.worker_dispatch.deliver(w_entry);

                // Worker completion: no HTTP connection. Tag the slot
                // so commit_execute_writes records a WAL completion
                // entry (not a normal mutation) and resolves the
                // pending index.
                slot.connection = null;
                slot.channel = channel;
                slot.pending_since = server.tick_count;
                slot.sidecar.worker_completes_op = dispatch_id.op;
                slot.sidecar.worker_completes_index = dispatch_id.index;
                slot.sidecar.worker_entry = server.worker_dispatch.entry_index(w_entry);

                if (!server.send_worker_completion_for_slot(slot, msg, outcome, body)) {
                    log.warn(
                        "worker completion: send failed for op={d}, slot reset",
                        .{dispatch_id.op},
                    );
                    server.pipeline_reset(slot);
                }
            }
        }

        /// A worker that has not answered by its deadline will not be
        /// waited for: its completion handler runs, told the outcome
        /// is `dead`, as it would for a worker that answered. The
        /// dispatch is resolved when that handler commits.
        fn check_worker_deadlines(server: *Server) void {
            assert(server.sidecar_bus_wired);
            const deadline = @import("constants.zig").worker_deadline_ticks;
            comptime assert(deadline > 0);
            while (server.worker_dispatch.expire_past_deadline(
                server.tick_count,
                deadline,
            )) |entry| {
                assert(entry.state == .completed);
                assert(entry.outcome == .dead);
                log.mark.warn("worker missed its deadline: op={d} index={d}. " ++
                    "Its completion handler is told", .{
                    entry.dispatch_op,
                    entry.dispatch_index,
                });
            }
        }

        /// A completion handler was given this worker's result and did
        /// not commit, for a cause asking again can mend: its sidecar
        /// died, or its answer never came (a refused answer is dead at
        /// once, `cancel_slot`). Delivered again, a bounded number of
        /// times.
        fn worker_completion_abandoned(server: *Server, entry: *WorkerDispatch.Entry) void {
            assert(entry.state == .delivering);
            assert(entry.dispatch_op > 0);
            if (entry.deliveries < constants.worker_completion_deliveries_max) {
                log.mark.warn("worker completion: op={d} did not commit, delivery {d} of {d}. " ++
                    "Delivering the result again", .{
                    entry.dispatch_op,
                    entry.deliveries,
                    constants.worker_completion_deliveries_max,
                });
                server.worker_dispatch.redeliver(entry);
            } else {
                server.worker_resolve_dead(entry, "its completion handler never committed");
            }
        }

        /// The end of a dispatch that will not complete: recorded in the
        /// log, so that a restart does not run the worker again, and
        /// forgotten.
        fn worker_resolve_dead(
            server: *Server,
            entry: *WorkerDispatch.Entry,
            comptime reason: []const u8,
        ) void {
            assert(entry.state != .free);
            const dispatch_id = entry.dispatch_id();
            assert(dispatch_id.valid());

            var completion: ?App.Operation = null;
            if (server.pending_index.find(dispatch_id)) |pd_entry| {
                completion = @enumFromInt(pd_entry.operation);
                if (server.wal) |wal| {
                    wal.append_dead_dispatch(
                        completion.?,
                        server.state_machine.now,
                        dispatch_id,
                        &server.wal_scratch,
                    );
                    server.log_off_count_completion(dispatch_id);
                }
            }

            server.pending_index.resolve(dispatch_id, .dead);
            server.worker_dispatch.release(entry);
            // The reason is in the format, where a mark can find it.
            log.mark.warn("worker dispatch dead: .{s} op={d} index={d}: " ++ reason, .{
                if (completion) |operation| @tagName(operation) else "(not pending)",
                dispatch_id.op,
                dispatch_id.index,
            });
        }

        fn log_metrics(server: *Server) void {
            comptime assert(metrics_interval_ticks > 0);
            if (server.tick_count % metrics_interval_ticks != 0) return;
            server.log_off_report();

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
                    .closing, .free => {},
                }
            }
            // Pair: the sum of by-state counters equals the total active count.
            const non_idle = connections_receiving + connections_ready + connections_sending;
            assert(non_idle <= connections_active);
            server.tracer.gauge(.connections_active, connections_active);
            server.tracer.gauge(.connections_receiving, connections_receiving);
            server.tracer.gauge(.connections_ready, connections_ready);
            server.tracer.gauge(.connections_sending, connections_sending);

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
        fn failure_respond(conn: *Connection, outcome: failure_page.Outcome) void {
            assert(conn.state == .ready);
            comptime assert(failure_page.response_size_max <= http.send_buf_max);
            const len = failure_page.write(&conn.send_buf, outcome, conn.is_datastar_request);
            assert(len > 0);
            // Before set_response, which may send at once and reads it.
            conn.keep_alive = false;
            conn.set_response(0, len);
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
            for (server.pipeline_slots) |*slot| {
                if (slot.stage != .idle) {
                    active_slots += 1;
                    // Per A/A/A audit Q-C: worker-completion slots are
                    // framework-internal; no HTTP connection ever
                    // existed. They are marked by a non-zero
                    // worker_completes_op on the sidecar SlotState.
                    if (slot.sidecar.worker_completes_op != 0) {
                        // No connection expected — synthesized by
                        // process_worker_completions.
                    } else {
                        assert(slot.connection != null);
                    }
                } else {
                    assert(slot.connection == null);
                    assert(slot.msg == null);
                    assert(slot.pipeline_resp == null);
                    assert(slot.cache == null);
                    assert(slot.identity == null);
                    assert(slot.pending_since == 0);
                }
            }
            // Concurrent pipeline: active_slots can be up to pipeline_slots_max.
            assert(active_slots <= pipeline_slots_max);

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
